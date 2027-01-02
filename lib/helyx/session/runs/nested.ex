defmodule Helyx.Session.Runs.Nested do
  @moduledoc false
  # Owns depth-1 nested tool call queues, source/group pinning, sibling denial
  # cancellation, and result validation inside `Helyx.Session.Runs`.

  alias Helyx.Message.ToolCall
  alias Helyx.Session.{Id, Input, Progress, Runs, ToolQueue, ToolRegistry, Turn}
  alias Helyx.Session.Runs.{Chain, Entry}
  alias Helyx.Session.Server.{Calls, Executions, Flow, Records, State, TurnInactivity}

  @max_args_bytes 1_048_576

  @type origin :: {:any | nil | module(), :any | nil | String.t()}

  @type state :: %{
          turn_id: String.t(),
          parent_pid: pid(),
          queue: ToolQueue.t(),
          refs: %{String.t() => reference()},
          sources: %{String.t() => origin()},
          halted?: boolean()
        }

  @spec running?(Runs.t(), String.t(), String.t()) :: boolean()
  def running?(%Runs{nested: nested}, root_id, nested_id) do
    case nested do
      %{^root_id => %{queue: %ToolQueue{running: running}}} -> is_map_key(running, nested_id)
      _other -> false
    end
  end

  @spec active?(Runs.t(), Entry.kind()) :: boolean()
  def active?(runs, {:call, call_id}), do: has_work?(runs, call_id)
  def active?(runs, {:placed, call_id, _id}), do: has_work?(runs, call_id)
  def active?(_runs, _kind), do: false

  defp has_work?(runs, call_id) do
    case runs.nested do
      %{^call_id => %{refs: refs}} when map_size(refs) > 0 ->
        true

      _other ->
        Enum.any?(runs.tasks, &match?({_ref, %Entry{kind: {:nested, _, ^call_id, _}}}, &1))
    end
  end

  @spec orphans(map(), Entry.t(), String.t() | nil, term()) :: {[reference()], [String.t()]}
  def orphans(tasks, %Entry{kind: kind}, turn_id, chain_id)
      when is_tuple(kind) and elem(kind, 0) in [:call, :placed] do
    pairs =
      for {ref, %Entry{turn_id: ^turn_id, kind: {:nested, nested_id, ^chain_id, _ref}}} <- tasks,
          do: {ref, nested_id}

    Enum.unzip(pairs)
  end

  def orphans(_tasks, _entry, _turn_id, _chain_id), do: {[], []}

  @spec start(State.t(), reference(), pid(), String.t(), map(), origin()) :: State.t()
  def start(
        %State{runs: runs} = state,
        ref,
        parent_pid,
        name,
        arguments,
        expected_source
      ) do
    case Runs.find_task(runs, &(&1.task.pid == parent_pid)) do
      {_task_ref, %Entry{kind: {:nested, _, _, _}}} ->
        send(parent_pid, {ref, {:error, "nested tool calls cannot start another nested call"}})
        state

      {_task_ref, %Entry{kind: {:call, root_id}, turn_id: turn_id, execution: parent_exec}} ->
        enqueue(state, %{
          root_id: root_id,
          parent_exec: parent_exec,
          turn_id: turn_id,
          parent_pid: parent_pid,
          ref: ref,
          name: name,
          arguments: arguments,
          expected_source: expected_source
        })

      _other ->
        send(parent_pid, {ref, {:error, "only a running tool call can start nested calls"}})
        state
    end
  end

  @spec finish(State.t(), String.t(), String.t(), term()) :: State.t()
  def finish(state, root_id, nested_id, raw_result) do
    do_finish(state, root_id, nested_id, checked(raw_result))
  end

  @spec cancel_siblings(State.t(), String.t(), String.t()) :: State.t()
  def cancel_siblings(%State{runs: runs} = state, turn_id, root_id) do
    pairs =
      for {ref, %Entry{turn_id: ^turn_id, kind: {:nested, nested_id, ^root_id, _ref}}} <-
            runs.tasks,
          do: {ref, nested_id}

    {nested_refs, nested_ids} = Enum.unzip(pairs)

    hook_refs =
      for {ref, %Entry{turn_id: ^turn_id, kind: {:hook, hook_chain_id, _run}}} <- runs.tasks,
          hook_chain_id in nested_ids,
          do: ref

    refs = nested_refs ++ hook_refs

    if refs == [] do
      state
    else
      entries = for ref <- refs, entry = Map.get(runs.tasks, ref), entry != nil, do: entry
      state = Runs.end_orphan_asks(state, entries)
      Runs.kill_and_release(state, refs, turn_id)
    end
  end

  @spec drop(State.t(), String.t()) :: State.t()
  def drop(%State{runs: runs} = state, root_id),
    do: %{state | runs: %{runs | nested: Map.delete(runs.nested, root_id)}}

  @spec drop_for_turn(State.t(), String.t()) :: State.t()
  def drop_for_turn(%State{runs: runs} = state, turn_id) do
    kept = Map.reject(runs.nested, fn {_root_id, entry} -> entry.turn_id == turn_id end)
    %{state | runs: %{runs | nested: kept}}
  end

  # Internal state machine

  defp enqueue(
         %State{phase: %{turn: %Turn{id: turn_id} = turn}, runs: runs} = state,
         %{
           root_id: root_id,
           turn_id: turn_id,
           parent_pid: parent_pid,
           ref: ref,
           name: name,
           arguments: arguments
         } = req
       ) do
    cond do
      provider_dying?(state) ->
        send(parent_pid, {ref, {:error, "the provider is stopping"}})
        state

      not match?(%{^root_id => {_bytes, false}}, turn.tool_queue.running) ->
        send(
          parent_pid,
          {ref, {:error, "only a non-concurrent tool call can start nested calls"}}
        )

        state

      runs.unconfirmed != [] ->
        send(parent_pid, {ref, {:error, Runs.refusal()}})
        state

      match?(%{^root_id => %{halted?: true}}, runs.nested) ->
        send(parent_pid, {ref, {:error, "nested calls halted after denial"}})
        state

      not Helyx.Tool.name?(name) ->
        send(parent_pid, {ref, {:error, "invalid tool name"}})
        state

      Input.json_object(arguments, @max_args_bytes) != :ok ->
        send(parent_pid, {ref, {:error, "invalid tool arguments"}})
        state

      true ->
        {state, snapshot} = Calls.sync_plugins(state)
        enqueue_lookup(state, snapshot, req)
    end
  end

  defp enqueue(state, %{parent_pid: parent_pid, ref: ref}) do
    send(parent_pid, {ref, {:error, "the parent turn is no longer running"}})
    state
  end

  defp enqueue_lookup(state, snapshot, %{parent_pid: parent_pid, ref: ref, name: name} = req) do
    case Runs.lookup_tool(state, name) do
      :error ->
        send(parent_pid, {ref, {:error, "unknown tool: #{name}"}})
        state

      {:ok, _tool} ->
        if source_matches?(state.registry, name, req.expected_source) do
          queue_call(state, snapshot, req)
        else
          send(parent_pid, {ref, {:error, "tool source changed before call started: #{name}"}})
          state
        end
    end
  end

  defp queue_call(
         state,
         snapshot,
         %{
           root_id: root_id,
           parent_exec: parent_exec,
           turn_id: turn_id,
           parent_pid: parent_pid,
           ref: ref,
           name: name,
           arguments: arguments,
           expected_source: expected_source
         }
       ) do
    {:ok, bytes} = Helyx.Message.encoded_size(arguments)
    nested_id = Id.new()
    call = %ToolCall{id: nested_id, name: name, arguments: arguments}
    concurrent_fn = fn tool_name -> match?({_t, true}, state.registry.tools[tool_name]) end

    nested_entry =
      Map.get(state.runs.nested, root_id, %{
        turn_id: turn_id,
        parent_pid: parent_pid,
        parent_exec: parent_exec,
        queue: %ToolQueue{},
        refs: %{},
        sources: %{},
        halted?: false
      })

    nested_entry = %{
      nested_entry
      | refs: Map.put(nested_entry.refs, nested_id, ref),
        sources: Map.put(nested_entry.sources, nested_id, expected_source)
    }

    {:ok, step} =
      ToolQueue.request(
        nested_entry.queue,
        call,
        bytes,
        concurrent_fn.(name),
        concurrent_fn
      )

    state
    |> put(root_id, nested_entry)
    |> apply_step(root_id, step, snapshot)
  end

  defp apply_step(state, root_id, {queue, effects}, snapshot) do
    case state.runs.nested do
      %{^root_id => entry} ->
        state = put(state, root_id, %{entry | queue: queue})
        Enum.reduce(effects, state, &handle_effect(&2, root_id, &1, snapshot))

      _other ->
        state
    end
  end

  defp handle_effect(
         %State{phase: %{turn: %Turn{id: turn_id} = turn}} = state,
         root_id,
         {:run, %ToolCall{id: call_id} = call},
         snapshot
       ) do
    if provider_dying?(state) do
      state
    else
      case state.runs.nested do
        %{^root_id => %{turn_id: ^turn_id, refs: %{^call_id => ref}, sources: sources}} ->
          expected_source = Map.get(sources, call_id, {:any, :any})
          spawn_call(state, turn, root_id, ref, call, expected_source, snapshot)

        _other ->
          state
      end
    end
  end

  defp handle_effect(state, _root_id, {:run, _call}, _snapshot), do: state

  defp handle_effect(state, root_id, {:result, nested_id, result}, _snapshot) do
    case state.runs.nested do
      %{^root_id => %{parent_pid: parent_pid, refs: refs, sources: sources} = entry} ->
        {ref, refs} = Map.pop(refs, nested_id)
        sources = Map.delete(sources, nested_id)
        if ref, do: send(parent_pid, {ref, result})
        put(state, root_id, %{entry | refs: refs, sources: sources})

      _other ->
        state
    end
  end

  defp spawn_call(
         %State{runs: %Runs{unconfirmed: [_ | _]}} = state,
         _turn,
         root_id,
         _ref,
         call,
         _expected_source,
         _snapshot
       ),
       do: do_finish(state, root_id, call.id, {:error, Runs.refusal()})

  defp spawn_call(
         state,
         %Turn{id: turn_id} = turn,
         root_id,
         ref,
         call,
         expected_source,
         snapshot
       ) do
    cond do
      not source_matches?(state.registry, call.name, expected_source) ->
        do_finish(
          state,
          root_id,
          call.id,
          {:error, "tool source changed before call started: #{call.name}"}
        )

      match?(:error, Runs.lookup_tool(state, call.name)) ->
        do_finish(state, root_id, call.id, {:error, "unknown tool: #{call.name}"})

      true ->
        {:ok, tool} = Runs.lookup_tool(state, call.name)
        parent_exec = get_in(state.runs.nested, [root_id, :parent_exec]) || %{}
        parent_exec_id = Map.get(parent_exec, :execution_id)

        exec_id =
          if is_binary(parent_exec_id),
            do: parent_exec_id <> "/" <> call.id,
            else: "x:" <> call.id

        execution = %{
          execution_id: exec_id,
          message_id: Map.get(parent_exec, :message_id),
          position: Map.get(parent_exec, :position),
          parent_execution_id: parent_exec_id,
          persist?: true
        }

        case Runs.persist_and_require_durable(
               state,
               turn_id,
               call,
               execution,
               parent_exec_id,
               root_id
             ) do
          {:error, state} ->
            do_finish(state, root_id, call.id, {:error, Runs.persistence_refusal()})

          {:ok, state} ->
            do_spawn_call(state, turn, root_id, ref, call, tool, snapshot, execution)
        end
    end
  end

  defp do_spawn_call(
         state,
         %Turn{id: turn_id} = turn,
         root_id,
         ref,
         call,
         tool,
         snapshot,
         %{execution_id: exec_id, parent_execution_id: parent_exec_id} = execution
       ) do
    cwd = state.cwd
    hooks = snapshot.hooks

    context =
      state
      |> State.tool_context(turn)
      |> Map.merge(%{
        core: state.core,
        plugin_generation: snapshot.generation,
        tool_md5: Runs.tool_md5(tool),
        tools: Runs.live_tool_names(state),
        source: Runs.source_pid(state.runs, tool),
        tool: call.name,
        call_id: call.id,
        execution_id: exec_id,
        turn_id: turn_id,
        message_id: execution.message_id,
        parent_call_id: root_id,
        parent_execution_id: parent_exec_id
      })

    {progress_token, progress_ctx, state} =
      Progress.register(state, turn_id, call.id, root_id, call.name,
        execution_id: exec_id,
        parent_execution_id: parent_exec_id
      )

    {_task, state} =
      Runs.spawn_task(
        state,
        {:nested, call.id, root_id, ref},
        turn_id,
        tool,
        fn ->
          Process.put(:helyx_call, context)
          Process.put(:helyx_progress, progress_ctx)
          Chain.run_nested(tool, call, cwd, turn_id, hooks, root_id)
        end,
        progress_token,
        execution
      )

    state
  end

  defp do_finish(state, root_id, nested_id, {:denied, _reason} = result) do
    case state.runs.nested do
      %{^root_id => %{turn_id: turn_id, parent_pid: parent_pid, refs: refs} = entry} ->
        state = persist_nested_completion(state, entry, root_id, nested_id, result)
        {denied_ref, other_refs} = Map.pop(refs, nested_id)
        if denied_ref, do: send(parent_pid, {denied_ref, result})

        for {_other_id, other_ref} <- other_refs do
          send(parent_pid, {other_ref, {:error, "cancelled after nested tool denial"}})
        end

        state =
          state
          |> TurnInactivity.touch()
          |> put(root_id, %{
            entry
            | queue: %ToolQueue{},
              refs: %{},
              sources: %{},
              halted?: true
          })

        cancel_siblings(state, turn_id, root_id)

      _other ->
        state
    end
  end

  defp do_finish(state, root_id, nested_id, result) do
    case state.runs.nested do
      %{^root_id => %{queue: queue} = entry} when is_map_key(queue.running, nested_id) ->
        state = persist_nested_completion(state, entry, root_id, nested_id, result)
        {state, snapshot} = Calls.sync_plugins(state)
        concurrent_fn = fn name -> match?({_tool, true}, state.registry.tools[name]) end
        step = ToolQueue.result(queue, nested_id, result, concurrent_fn)
        state |> TurnInactivity.touch() |> apply_step(root_id, step, snapshot)

      _other ->
        state
    end
  end

  defp put(%State{runs: runs} = state, root_id, entry),
    do: %{state | runs: %{runs | nested: Map.put(runs.nested, root_id, entry)}}

  defp provider_dying?(%State{phase: %{provider: %Flow.Provider{status: :dying}}}), do: true
  defp provider_dying?(_state), do: false

  defp source_matches?(_registry, _name, {:any, :any}), do: true

  defp source_matches?(%ToolRegistry{} = registry, name, {expected_source, expected_group}) do
    source_ok?(registry, name, expected_source) and
      group_ok?(registry, name, expected_source, expected_group)
  end

  defp source_ok?(_registry, _name, :any), do: true
  defp source_ok?(%ToolRegistry{} = registry, name, nil), do: is_map_key(registry.fixed, name)

  defp source_ok?(%ToolRegistry{} = registry, name, expected_source)
       when is_atom(expected_source) do
    not is_map_key(registry.fixed, name) and
      match?({^expected_source, _concurrent?}, registry.tools[name])
  end

  defp group_ok?(_registry, _name, _source, :any), do: true

  defp group_ok?(%ToolRegistry{} = registry, name, _source, nil),
    do: is_map_key(registry.fixed, name)

  defp group_ok?(%ToolRegistry{} = registry, name, expected_source, expected_group)
       when is_binary(expected_group) do
    not is_map_key(registry.fixed, name) and
      Enum.any?(registry.groups, fn {{src, grp}, %{entries: entries}} ->
        grp == expected_group and (expected_source == :any or src == expected_source) and
          Enum.any?(entries, &(&1.name == name))
      end)
  end

  defp persist_nested_completion(state, entry, root_id, nested_id, result) do
    parent_exec = Map.get(entry, :parent_exec) || %{}
    parent_exec_id = Map.get(parent_exec, :execution_id)

    exec_id =
      if is_binary(parent_exec_id),
        do: parent_exec_id <> "/" <> nested_id,
        else: "x:" <> nested_id

    Records.tool_execution(state, %{
      "type" => "tool_execution",
      "execution_id" => exec_id,
      "turn_id" => entry.turn_id,
      "call_id" => nested_id,
      "tool" => "",
      "parent_execution_id" => parent_exec_id,
      "parent_call_id" => root_id,
      "status" => Executions.result_status(result)
    })
  end

  defp checked({:exit, reason}) do
    Helyx.Reason.log("nested tool crashed", reason)
    {:error, "tool crashed: " <> Helyx.Reason.text(reason)}
  end

  defp checked({status, content, _blocks}), do: checked({status, content})

  defp checked({status, blocks}) when status in [:ok, :error] and is_list(blocks) do
    checked({status, Helyx.Message.Content.nested_text(blocks)})
  end

  defp checked({:denied, text}) when is_binary(text) do
    text = if String.valid?(text), do: text, else: String.replace_invalid(text)
    max = Helyx.Tool.max_nested_result_bytes()

    if byte_size(text) > max,
      do: {:denied, Helyx.Message.cut_result(text)},
      else: {:denied, text}
  end

  defp checked({status, text}) when status in [:ok, :error] and is_binary(text) do
    text = if String.valid?(text), do: text, else: String.replace_invalid(text)
    max = Helyx.Tool.max_nested_result_bytes()

    if byte_size(text) > max,
      do: {:error, "nested tool result exceeded #{max} bytes"},
      else: {status, text}
  end
end
