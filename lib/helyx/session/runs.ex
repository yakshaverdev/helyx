defmodule Helyx.Session.Runs do
  @moduledoc false
  # Owns the session's supervised Tasks (tools, hooks, approval/settle chains,
  # providers, tool sources, source server Tasks), their held OS resource
  # handles, background run slots, and asynchronous release batches inside
  # `Helyx.Session.Server`.

  alias Helyx.Message.ToolCall
  alias Helyx.Session.{ApprovalChains, Background, Progress, Suspension, ToolRegistry, Turn}
  alias Helyx.Session.Runs.{Chain, Nested}
  alias Helyx.Session.Server.{Approvals, Asks, Flow, IdleStop, Records, Settle, Sources}
  alias Helyx.Session.Server.{State, Steering, Summary, Suspended, ToolRuns, TurnInactivity}
  alias Helyx.Session.Server.{TurnLoop, Wait}

  @release_ms 20_000
  @stop_yield_slack_ms 2_000
  @max_server_tasks 16

  def release_ms, do: @release_ms

  defmodule Entry do
    @moduledoc false
    @enforce_keys [:task, :kind]
    defstruct [:task, :kind, :turn_id, :tool, :progress_token, :execution, handles: []]

    @type kind ::
            {:call, String.t()}
            | {:placed, String.t(), String.t()}
            | {:nested, String.t(), String.t(), reference()}
            | {:run, String.t()}
            | {:hook, term(), map()}
            | {:settle, reference()}
            | {:approval, String.t()}
            | :provider
            | {:source, module()}
            | {:server, pid(), reference()}

    @type t :: %__MODULE__{
            task: Task.t(),
            kind: kind(),
            turn_id: String.t() | nil,
            tool: module() | nil,
            progress_token: reference() | nil,
            execution: map() | nil,
            handles: [term()]
          }
  end

  defmodule Job do
    @moduledoc false
    @enforce_keys [:primary, :mode, :orphan, :handles, :on_done]
    defstruct [
      :task,
      :primary,
      :mode,
      :orphan,
      :handles,
      :on_done,
      :turn_id,
      :run_id,
      revoked?: false
    ]

    @type t :: %__MODULE__{
            task: Task.t() | nil,
            primary: map(),
            mode: :deliver | :cancel,
            orphan: map(),
            handles: [term()],
            on_done: (State.t(), map(), map() -> State.t()),
            turn_id: String.t() | nil,
            run_id: String.t() | nil,
            revoked?: boolean()
          }
  end

  # release_ms, connect_ms, and progress_ms are test seams.
  defstruct tasks: %{},
            nested: %{},
            progress_table: nil,
            progress: %{},
            progress_ms: Progress.coalesce_ms(),
            releases: %{},
            release_queue: [],
            exiting: MapSet.new(),
            background: %Background{},
            unconfirmed: [],
            release_ms: @release_ms,
            connect_ms: 30_000

  @type t :: %__MODULE__{
          tasks: %{reference() => Entry.t()},
          nested: %{String.t() => Nested.state()},
          progress_table: :ets.tid() | nil,
          progress: %{reference() => Progress.entry()},
          progress_ms: pos_integer(),
          releases: %{reference() => Job.t()},
          release_queue: [Job.t()],
          exiting: MapSet.t(pid()),
          background: Background.t(),
          unconfirmed: [term()],
          release_ms: pos_integer(),
          connect_ms: pos_integer()
        }

  @spec has_releases?(t()) :: boolean()
  def has_releases?(%__MODULE__{releases: releases, release_queue: queue}),
    do: map_size(releases) > 0 or queue != []

  defp all_jobs(%__MODULE__{releases: releases, release_queue: queue}),
    do: Map.values(releases) ++ queue

  @spec task_exit?(t() | nil, pid()) :: boolean()
  def task_exit?(%__MODULE__{exiting: exiting}, pid), do: MapSet.member?(exiting, pid)
  def task_exit?(_runs, _pid), do: false

  @spec drop_exit(State.t(), pid()) :: State.t()
  def drop_exit(%State{runs: %__MODULE__{exiting: exiting} = runs} = state, pid),
    do: %{state | runs: %{runs | exiting: MapSet.delete(exiting, pid)}}

  @spec live_runs(t(), reference() | nil) :: non_neg_integer()
  def live_runs(%__MODULE__{tasks: tasks} = runs, skip \\ nil) do
    task_runs =
      Enum.count(tasks, fn
        {^skip, _entry} -> false
        {_ref, %Entry{kind: {:placed, _call_id, _place}}} -> true
        {_ref, %Entry{kind: {:run, _id}}} -> true
        {_ref, %Entry{}} -> false
      end)

    release_runs =
      Enum.count(all_jobs(runs), fn
        %Job{run_id: id, revoked?: false} when id != nil -> true
        _other -> false
      end)

    task_runs + release_runs
  end

  @spec nested_running?(t(), String.t(), String.t()) :: boolean()
  def nested_running?(%__MODULE__{} = runs, root_id, nested_id),
    do: Nested.running?(runs, root_id, nested_id)

  @spec asker?(t(), String.t(), pid(), {:tool | :hook, String.t()}) :: boolean()
  def asker?(%__MODULE__{tasks: tasks}, turn_id, pid, {:tool, call_id}) do
    Enum.any?(tasks, fn
      {_ref, %Entry{turn_id: ^turn_id, task: %{pid: ^pid}, kind: {:call, ^call_id}}} ->
        true

      {_ref, %Entry{turn_id: ^turn_id, task: %{pid: ^pid}, kind: {:placed, ^call_id, _}}} ->
        true

      {_ref, %Entry{turn_id: ^turn_id, task: %{pid: ^pid}, kind: {:nested, ^call_id, _, _}}} ->
        true

      _other ->
        false
    end)
  end

  def asker?(%__MODULE__{tasks: tasks}, turn_id, pid, {:hook, call_id}) do
    Enum.any?(tasks, fn
      {_ref, %Entry{turn_id: ^turn_id, task: %{pid: ^pid}, kind: {:hook, ^call_id, _}}} -> true
      _other -> false
    end)
  end

  @spec execution_ids_for_task(t(), String.t(), pid()) :: {String.t() | nil, String.t() | nil}
  def execution_ids_for_task(%__MODULE__{tasks: tasks}, turn_id, pid) do
    Enum.find_value(tasks, {nil, nil}, fn
      {_ref,
       %Entry{
         turn_id: ^turn_id,
         task: %{pid: ^pid},
         execution: %{execution_id: id} = execution
       }} ->
        {id, Map.get(execution, :parent_execution_id)}

      {_ref,
       %Entry{
         turn_id: ^turn_id,
         task: %{pid: ^pid},
         kind: {:hook, _chain_id, %{context: %{execution_id: id} = ctx}}
       }} ->
        {id, Map.get(ctx, :parent_execution_id)}

      _other ->
        nil
    end)
  end

  @spec turn_task?(t(), String.t(), pid()) :: boolean()
  def turn_task?(%__MODULE__{tasks: tasks}, turn_id, pid) do
    Enum.any?(tasks, fn
      {_ref, %Entry{turn_id: ^turn_id, task: %{pid: ^pid}, kind: kind}} ->
        match?({:call, _}, kind) or match?({:placed, _, _}, kind) or
          match?({:nested, _, _, _}, kind) or match?({:hook, _, _}, kind)

      _other ->
        false
    end)
  end

  @spec has_turn_tasks?(t(), String.t()) :: boolean()
  def has_turn_tasks?(%__MODULE__{tasks: tasks}, turn_id) do
    Enum.any?(tasks, fn
      {_ref, %Entry{turn_id: ^turn_id, kind: kind}} -> not match?({:run, _}, kind)
      _other -> false
    end)
  end

  @spec releasing_turn?(t(), String.t(), :foreground | :all) :: boolean()
  def releasing_turn?(%__MODULE__{} = runs, turn_id, :all) do
    Enum.any?(all_jobs(runs), fn %Job{turn_id: id} -> id == turn_id end)
  end

  def releasing_turn?(%__MODULE__{} = runs, turn_id, :foreground) do
    Enum.any?(all_jobs(runs), fn %Job{turn_id: id, run_id: run_id} ->
      id == turn_id and run_id == nil
    end)
  end

  @spec active_modules(t()) :: MapSet.t(module())
  def active_modules(%__MODULE__{tasks: tasks, releases: releases, release_queue: queue}) do
    task_mods =
      for {_ref, %Entry{tool: mod}} <- tasks, is_atom(mod) and not is_nil(mod), do: mod

    job_mods =
      for %Job{primary: primary, orphan: orphan} <- Map.values(releases) ++ queue,
          mod <- Map.keys(primary) ++ Map.keys(orphan),
          is_atom(mod),
          do: mod

    MapSet.new(task_mods ++ job_mods)
  end

  @spec run_tool(State.t(), String.t(), ToolCall.t(), map(), map() | nil, map() | nil) ::
          State.t()
  def run_tool(state, turn_id, call, context, snapshot \\ nil, execution \\ nil)

  def run_tool(
        %State{runs: %__MODULE__{unconfirmed: [_ | _]}} = state,
        turn_id,
        call,
        _context,
        _snapshot,
        _execution
      ),
      do: deliver_tool_result(state, turn_id, call.id, checked({:error, refusal()}))

  def run_tool(%State{} = state, turn_id, %ToolCall{} = call, context, nil, execution) do
    {state, snapshot} = Helyx.Session.Server.Calls.sync_plugins(state)
    run_tool(state, turn_id, call, context, snapshot, execution)
  end

  def run_tool(%State{} = state, turn_id, %ToolCall{} = call, context, snapshot, execution) do
    case lookup_tool(state, call.name) do
      :error ->
        deliver_tool_result(
          state,
          turn_id,
          call.id,
          checked({:error, "unknown tool: #{call.name}"})
        )

      {:ok, tool} ->
        run_resolved_tool(state, turn_id, call, tool, context, snapshot, execution)
    end
  end

  defp run_resolved_tool(state, turn_id, call, tool, context, snapshot, execution) do
    with {:ok, execution, state} <- resolve_tool_execution(state, call, execution),
         {:ok, state} <- persist_and_require_durable(state, turn_id, call, execution, nil, nil) do
      spawn_tool_call(state, turn_id, call, tool, context, snapshot, execution)
    else
      {:error, :too_many_unmapped} ->
        deliver_tool_result(
          state,
          turn_id,
          call.id,
          checked({:error, "too many unbound tool executions in one turn"})
        )

      {:error, state} ->
        deliver_tool_result(state, turn_id, call.id, checked({:error, persistence_refusal()}))
    end
  end

  defp resolve_tool_execution(state, _call, execution) when is_map(execution),
    do: {:ok, execution, state}

  defp resolve_tool_execution(state, call, nil),
    do: Helyx.Session.Server.Executions.resolve_for_tool_request(state, call)

  defp spawn_tool_call(state, turn_id, call, tool, context, snapshot, execution) do
    cwd = state.cwd
    hooks = snapshot.hooks

    context =
      Map.merge(context, %{
        core: state.core,
        plugin_generation: snapshot.generation,
        tool_md5: tool_md5(tool),
        tools: live_tool_names(state),
        source: source_pid(state.runs, tool),
        tool: call.name,
        call_id: call.id,
        execution_id: execution.execution_id,
        turn_id: turn_id,
        message_id: execution.message_id
      })

    {progress_token, progress_ctx, state} =
      Progress.register(state, turn_id, call.id, nil, call.name,
        execution_id: execution.execution_id
      )

    {_task, state} =
      spawn_task(
        state,
        {:call, call.id},
        turn_id,
        tool,
        fn ->
          Process.put(:helyx_call, context)
          Process.put(:helyx_progress, progress_ctx)
          Chain.run(tool, call, cwd, turn_id, hooks)
        end,
        progress_token,
        execution
      )

    state
  end

  @doc false
  def persistence_refusal,
    do:
      "session store persistence failed; refusing to execute tool without a durable execution ID"

  @doc false
  def persist_and_require_durable(state, turn_id, call, execution, parent_exec_id, parent_call_id) do
    state =
      maybe_persist_execution(state, turn_id, call, execution, parent_exec_id, parent_call_id)

    if state.save == :stopped do
      {:error, state}
    else
      state =
        if is_nil(parent_exec_id),
          do:
            Helyx.Session.Server.Executions.mark_persisted(
              state,
              call.id,
              Map.get(execution, :origin_call_id)
            ),
          else: state

      {:ok, state}
    end
  end

  @doc false
  def maybe_persist_execution(state, _turn_id, _call, %{persist?: false}, _p_exec, _p_call),
    do: state

  def maybe_persist_execution(state, turn_id, call, execution, parent_exec_id, parent_call_id) do
    entry = %{
      "type" => "tool_execution",
      "execution_id" => execution.execution_id,
      "turn_id" => turn_id,
      "call_id" => Map.get(execution, :origin_call_id) || call.id,
      "tool" => call.name,
      "message_id" => execution.message_id,
      "position" => execution.position,
      "parent_execution_id" => parent_exec_id,
      "parent_call_id" => parent_call_id,
      "status" => if(Map.get(execution, :joined?), do: "joined", else: "started")
    }

    Records.tool_execution(state, entry)
  end

  @doc false
  def run_resumed_tool(
        %State{phase: %Flow.Suspended{turn: %Turn{} = turn}} = state,
        %Suspension{} = susp,
        %Suspension.Item{} = item,
        delivery,
        snapshot
      ) do
    if state.runs.unconfirmed != [] do
      deliver_tool_result(state, susp.turn_id, item.call_id, checked({:error, refusal()}))
    else
      spawn_resumed_tool(state, turn, susp, item, delivery, snapshot)
    end
  end

  defp spawn_resumed_tool(state, turn, susp, item, delivery, snapshot) do
    tool =
      case lookup_tool(state, item.tool) do
        {:ok, mod} -> mod
        :error -> nil
      end

    call = %ToolCall{id: item.call_id, name: item.tool, arguments: item.arguments}

    context =
      Map.merge(State.tool_context(state, turn), %{
        core: state.core,
        plugin_generation: snapshot.generation,
        tool_md5: tool && tool_md5(tool),
        tools: live_tool_names(state),
        source: tool && source_pid(state.runs, tool),
        tool: item.tool,
        call_id: item.call_id,
        execution_id: item.execution_id,
        turn_id: susp.turn_id,
        message_id: item.message_id
      })

    execution = %{
      execution_id: item.execution_id,
      message_id: item.message_id,
      position: item.position,
      persist?: false,
      unmapped?: false
    }

    {progress_token, progress_ctx, state} =
      Progress.register(state, susp.turn_id, item.call_id, nil, item.tool,
        execution_id: item.execution_id
      )

    fun =
      resume_suspended_fun(item, delivery, tool, call, state.cwd, susp.turn_id, snapshot.hooks)

    {_task, state} =
      spawn_task(
        state,
        {:call, item.call_id},
        susp.turn_id,
        tool,
        fn ->
          Process.put(:helyx_call, context)
          Process.put(:helyx_progress, progress_ctx)
          fun.()
        end,
        progress_token,
        execution
      )

    state
  end

  defp resume_suspended_fun(
         %Suspension.Item{kind: :tool, token: token, approved_hooks: approved},
         delivery,
         tool,
         call,
         cwd,
         turn_id,
         hooks
       ) do
    fn -> Chain.resume_tool(tool, call, token, delivery, cwd, turn_id, hooks, approved) end
  end

  defp resume_suspended_fun(
         %Suspension.Item{kind: :approval_ask, hook: hook_name, approved_hooks: approved},
         {:answer, answer},
         tool,
         call,
         cwd,
         turn_id,
         hooks
       ) do
    before_hooks = Map.get(hooks, :before_tool, [])

    case split_around_hook(before_hooks, hook_name, []) do
      {:ok, split} ->
        build_approval_resume_fun(split, tool, call, cwd, turn_id, hooks, answer, approved)

      :error ->
        fn -> {:error, "approval hook #{hook_name} is no longer available"} end
    end
  end

  defp build_approval_resume_fun(
         {_prefix, {hook_mod, _ms}, _suffix} = split,
         tool,
         call,
         cwd,
         turn_id,
         hooks,
         answer,
         approved
       ) do
    if function_exported?(hook_mod, :resume_before_tool, 2) do
      fn -> Chain.resume_approval(split, tool, call, cwd, turn_id, hooks, answer, approved) end
    else
      fn -> {:error, "approval hook #{hook_mod} does not support durable resume"} end
    end
  end

  defp split_around_hook([{mod, _ms} = head | rest], hook_name, prefix) do
    if Atom.to_string(mod) == hook_name,
      do: {:ok, {Enum.reverse(prefix), head, rest}},
      else: split_around_hook(rest, hook_name, [head | prefix])
  end

  defp split_around_hook([], _hook_name, _prefix), do: :error

  @spec start_nested(
          State.t(),
          reference(),
          pid(),
          String.t(),
          map(),
          Nested.origin()
        ) :: State.t()
  def start_nested(state, ref, parent_pid, name, arguments, expected_source \\ {:any, :any}),
    do: Nested.start(state, ref, parent_pid, name, arguments, expected_source)

  @spec start_provider(State.t(), module(), (:timer.tref() -> term())) ::
          {:ok, pid(), State.t()} | {:error, String.t(), State.t()}
  def start_provider(%State{runs: %__MODULE__{unconfirmed: [_ | _]}} = state, _provider, _fun),
    do: {:error, refusal(), state}

  def start_provider(%State{runs: runs} = state, provider, fun) when is_function(fun, 1) do
    ms = runs.connect_ms

    body = fn ->
      {:ok, tref} = :timer.kill_after(ms)
      fun.(tref)
    end

    {task, state} =
      spawn_task(state, :provider, nil, provider, fn ->
        Helyx.Reason.task("provider process crashed", body)
      end)

    {:ok, task.pid, state}
  end

  @spec start_approval(State.t(), String.t(), ToolCall.t(), map(), String.t()) :: State.t()
  def start_approval(%State{} = state, turn_id, %ToolCall{} = call, context, provider) do
    {state, snapshot} = Helyx.Session.Server.Calls.sync_plugins(state)

    case Map.get(snapshot.hooks, :before_tool, []) do
      [] ->
        deliver_approval(state, turn_id, call.id, {:deny, "no approval hook is active"})

      hooks ->
        run_approval_hooks(state, turn_id, call, context, snapshot, hooks, provider)
    end
  end

  defp run_approval_hooks(state, turn_id, call, context, snapshot, hooks, provider) do
    with {:ok, execution, state} <-
           Helyx.Session.Server.Executions.claim_for_approval(state, call),
         {:ok, state} <- persist_and_require_durable(state, turn_id, call, execution, nil, nil) do
      spawn_approval_call(state, turn_id, call, context, snapshot, hooks, provider, execution)
    else
      {:error, :too_many_unmapped} ->
        deliver_approval(
          state,
          turn_id,
          call.id,
          {:deny, "too many unbound tool executions in one turn"}
        )

      {:error, state} ->
        deliver_approval(state, turn_id, call.id, {:deny, persistence_refusal()})
    end
  end

  defp spawn_approval_call(state, turn_id, call, context, snapshot, hooks, provider, execution) do
    cwd = state.cwd

    extra = %{
      core: state.core,
      plugin_generation: snapshot.generation,
      tools: Map.keys(ToolRegistry.modules(state.registry)),
      tool: call.name,
      call_id: call.id,
      execution_id: execution.execution_id,
      turn_id: turn_id,
      message_id: execution.message_id
    }

    context = Map.merge(context, extra)

    {_task, state} =
      spawn_task(
        state,
        {:approval, call.id},
        turn_id,
        nil,
        fn ->
          Process.put(:helyx_call, context)
          Chain.approve(call, cwd, turn_id, hooks, provider)
        end,
        nil,
        execution
      )

    state
  end

  @spec start_settle(State.t(), reference(), String.t(), Helyx.Hook.settle(), map()) :: State.t()
  def start_settle(%State{} = state, ref, turn_id, input, context) do
    {state, snapshot} = Helyx.Session.Server.Calls.sync_plugins(state)
    hooks = Map.get(snapshot.hooks, :before_settle, [])

    extra = %{
      core: state.core,
      plugin_generation: snapshot.generation,
      tools: live_tool_names(state),
      tool: nil,
      call_id: nil,
      execution_id: nil,
      turn_id: turn_id,
      message_id: nil,
      source: nil
    }

    context = Map.merge(context, extra)

    {_task, state} =
      spawn_task(state, {:settle, ref}, turn_id, nil, fn ->
        Process.put(:helyx_call, context)
        Chain.settle(hooks, input)
      end)

    state
  end

  @spec start_source(State.t(), module(), map()) :: {pid(), State.t()}
  def start_source(%State{} = state, plugin, info) do
    session = self()

    {task, state} =
      spawn_task(state, {:source, plugin}, nil, plugin, source_body(plugin, info, session))

    {task.pid, state}
  end

  @spec launch_server(State.t(), reference(), pid(), (-> term())) :: State.t()
  def launch_server(%State{runs: runs} = state, ref, source, fun) do
    case source_plugin(runs, source) do
      nil -> state
      plugin -> do_launch_server(state, ref, source, plugin, fun)
    end
  end

  defp do_launch_server(%State{runs: runs} = state, ref, source, plugin, fun) do
    live =
      Enum.count(runs.tasks, fn {_ref, entry} ->
        match?({:server, ^source, _launch}, entry.kind)
      end)

    cond do
      runs.unconfirmed != [] ->
        send(source, {ref, {:error, :unconfirmed}})
        state

      live >= @max_server_tasks ->
        send(source, {ref, {:error, :too_many_tasks}})
        state

      true ->
        {task, state} =
          spawn_task(state, {:server, source, ref}, nil, plugin, fn ->
            serve_source_task(source, fun)
          end)

        send(source, {ref, {:ok, task.pid}})
        state
    end
  end

  defp serve_source_task(source, fun) do
    Helyx.Reason.task("tool source server crashed", fn ->
      Process.link(source)
      fun.()
    end)
  end

  @spec taken(State.t(), String.t()) :: State.t()
  def taken(%State{runs: runs} = state, id),
    do: %{state | runs: %{runs | background: Background.taken(runs.background, id)}}

  # Drop holds from already-killed Tasks; plugins clean up on Task exit.
  @spec hold(State.t(), pid(), term()) :: {:ok | :no_release, State.t()}
  def hold(%State{runs: runs} = state, pid, handle) do
    case holding_task(runs, pid) do
      nil ->
        {:ok, state}

      {ref, entry} ->
        if function_exported?(entry.tool, :release, 3) do
          {:ok, put_entry(state, ref, %{entry | handles: [handle | entry.handles]})}
        else
          {:no_release, state}
        end
    end
  end

  @spec unhold(State.t(), pid(), [term()]) :: State.t()
  def unhold(%State{runs: runs} = state, pid, handles) do
    case find_task(runs, &(&1.task.pid == pid)) do
      nil -> state
      {ref, entry} -> put_entry(state, ref, %{entry | handles: entry.handles -- handles})
    end
  end

  # Exclude this Task's ref so repeated background/0 calls reuse its slot.
  @spec background(State.t(), pid()) ::
          {{:ok, %{id: String.t(), dir: String.t()}} | {:error, String.t()}, State.t()}
  def background(%State{runs: runs} = state, pid) do
    with {ref, %Entry{kind: kind} = entry} <- tool_call_task(runs, pid),
         false <- Nested.active?(runs, kind),
         {:ok, id} <-
           Background.reserve(runs.background, live_runs(runs, ref), state.background_dir) do
      {{:ok, %{id: id, dir: state.background_dir}},
       put_entry(state, ref, %{entry | kind: placed(kind, id)})}
    else
      nil -> {{:error, "only a tool call can run in the background"}, state}
      true -> {{:error, "cannot move to background while nested tool calls are active"}, state}
      error -> {error, state}
    end
  end

  @spec started(State.t(), pid(), {:ok | :error, String.t()}) :: {:ok | :no_place, State.t()}
  def started(%State{runs: runs} = state, pid, {status, text}) do
    case tool_call_task(runs, pid) do
      {ref, %Entry{kind: {:placed, call_id, id}, turn_id: turn_id} = entry} ->
        state =
          state
          |> Progress.clear_token(entry.progress_token)
          |> Progress.clear_call(call_id)
          |> Nested.cancel_siblings(turn_id, call_id)
          |> Nested.drop(call_id)
          |> put_entry(ref, %{entry | kind: {:run, id}, progress_token: nil})

        result = checked({status, Background.start(id, text)})
        state = state |> Steering.started() |> deliver_tool_result(turn_id, call_id, result)
        {:ok, state}

      _no_place ->
        {:no_place, state}
    end
  end

  @spec start_hook(State.t(), GenServer.from(), pid(), map()) :: State.t()
  def start_hook(%State{runs: runs} = state, from, pid, request) do
    case chain_call(runs, pid) do
      nil -> state
      {turn_id, call_id} -> do_start_hook(state, from, request, turn_id, call_id)
    end
  end

  defp do_start_hook(%State{runs: runs} = state, from, request, turn_id, call_id) do
    run = Map.merge(request, %{from: from, turn_id: turn_id, call_id: call_id})

    cond do
      runs.unconfirmed != [] ->
        answer_hook(state, run, {:failed, unreleased()})

      stale_product_hook?(state.core, request) ->
        answer_hook(state, run, {:failed, "plugins reloaded before hook ran"})

      true ->
        {task, state} =
          spawn_task(state, {:hook, call_id, run}, turn_id, request.module, fn ->
            {:ok, _tref} = :timer.kill_after(request.ms)
            Process.put(:helyx_call, request.context)

            Chain.run_hook(
              request.module,
              request.point,
              request.input,
              Map.get(request, :resume_answer, :none)
            )
          end)

        run = Map.put(run, :started_ms, System.monotonic_time(:millisecond))
        entry = Map.fetch!(state.runs.tasks, task.ref)
        put_entry(state, task.ref, %{entry | kind: {:hook, call_id, run}})
    end
  end

  defp stale_product_hook?(core, %{module: mod, context: %{plugin_generation: gen}})
       when is_integer(gen) do
    snap = Helyx.Core.PluginState.snapshot!(core)
    snap.generation != gen and mod not in snap.base_plugins
  end

  defp stale_product_hook?(_core, _request), do: false

  # Keep background runs alive across normal turn cancel; only revoke kills them.
  @spec cancel(State.t(), String.t()) :: {boolean(), State.t()}
  def cancel(%State{runs: runs} = state, turn_id) do
    refs =
      for {ref, %Entry{turn_id: ^turn_id, kind: kind}} <- runs.tasks,
          not match?({:run, _id}, kind),
          do: ref

    state =
      state
      |> Nested.drop_for_turn(turn_id)
      |> kill_and_release(refs, turn_id)
      |> Progress.clear_turn(turn_id)

    {releasing_turn?(state.runs, turn_id, :foreground), state}
  end

  @spec revoke(State.t(), String.t()) :: {[String.t()], boolean(), State.t()}
  def revoke(%State{runs: runs} = state, turn_id) do
    refs = for {ref, %Entry{turn_id: ^turn_id}} <- runs.tasks, do: ref
    task_ids = for {_ref, %Entry{turn_id: ^turn_id, kind: {:run, id}}} <- runs.tasks, do: id

    release_ids =
      for %Job{turn_id: ^turn_id, run_id: id, revoked?: false} <- all_jobs(runs),
          id != nil,
          do: id

    mark_revoked = fn
      %Job{turn_id: ^turn_id, run_id: id} = job when id != nil -> %{job | revoked?: true}
      job -> job
    end

    releases = Map.new(runs.releases, fn {ref, job} -> {ref, mark_revoked.(job)} end)
    release_queue = Enum.map(runs.release_queue, mark_revoked)

    state =
      %{state | runs: %{runs | releases: releases, release_queue: release_queue}}
      |> Nested.drop_for_turn(turn_id)
      |> kill_and_release(refs, turn_id)
      |> Progress.clear_turn(turn_id)

    {task_ids ++ release_ids, releasing_turn?(state.runs, turn_id, :all), state}
  end

  @spec task_done(State.t(), reference(), term()) :: State.t()
  def task_done(%State{runs: runs} = state, ref, result) do
    %Entry{kind: kind} = entry = Map.fetch!(runs.tasks, ref)

    case kind do
      {:hook, _chain_id, run} -> deliver_hook(state, ref, entry, run, result)
      {:source, _plugin} -> deliver_source(state, ref, entry)
      {:server, source, launch_ref} -> deliver_server(state, ref, entry, source, launch_ref)
      :provider -> deliver_provider(state, ref, entry, result)
      _other -> deliver_answered(state, ref, entry, result)
    end
  end

  @spec release_done(State.t(), reference(), {map(), map()}) :: State.t()
  def release_done(%State{runs: runs} = state, ref, {primary_left, orphan_left}) do
    {job, releases} = Map.pop!(runs.releases, ref)
    all_left = merge_left(primary_left, orphan_left)

    if map_size(all_left) > 0,
      do: Helyx.Reason.log_term("a resource could not be released", all_left)

    held =
      runs.unconfirmed ++
        Enum.concat(Map.values(orphan_left)) ++ Enum.concat(Map.values(primary_left))

    state =
      %{state | runs: %{runs | releases: releases, unconfirmed: held}} |> pump_release_queue()

    state = if job.revoked?, do: state, else: job.on_done.(state, primary_left, orphan_left)
    state = maybe_finish_wait_cleanup(state, job.turn_id, all_left)
    if has_releases?(state.runs), do: state, else: IdleStop.arm(state)
  end

  @spec release_crashed(State.t(), reference()) :: State.t()
  def release_crashed(%State{runs: runs} = state, ref) do
    {job, releases} = Map.pop!(runs.releases, ref)
    held = runs.unconfirmed ++ job.handles
    primary_left = if job.handles == [], do: %{}, else: %{crashed: job.handles}

    if map_size(primary_left) > 0,
      do: Helyx.Reason.log_term("a resource could not be released", primary_left)

    state =
      %{state | runs: %{runs | releases: releases, unconfirmed: held}} |> pump_release_queue()

    state = if job.revoked?, do: state, else: job.on_done.(state, primary_left, %{})
    state = maybe_finish_wait_cleanup(state, job.turn_id, primary_left)
    if has_releases?(state.runs), do: state, else: IdleStop.arm(state)
  end

  # Synchronous bounded cleanup for Session.Server.terminate/2: finishes any
  # already-active release batch first (so no two batches ever signal a shared
  # handle concurrently), then kills remaining Tasks and releases queued +
  # remaining handles in one final batch bounded by `deadline`.
  @spec stop(t(), Helyx.Core.name(), integer(), [pid()]) :: [term()]
  def stop(
        %__MODULE__{
          tasks: tasks,
          releases: releases,
          release_queue: queue,
          unconfirmed: unconfirmed
        },
        core,
        deadline,
        closed \\ []
      ) do
    {clean, killed} =
      tasks
      |> Map.values()
      |> Enum.split_with(&(&1.task.pid in closed))

    for %Entry{task: task} <- killed, do: Task.shutdown(task, :brutal_kill)

    active_unconfirmed = yield_jobs(Map.values(releases), deadline)

    queued_handles =
      Enum.reduce(queue, %{}, fn %Job{primary: p, orphan: o}, acc ->
        acc |> merge_left(p) |> merge_left(o)
      end)

    clean_handles = collect_handles(clean)
    killed_handles = merge_left(collect_handles(killed), queued_handles)

    final_unconfirmed =
      if map_size(clean_handles) == 0 and map_size(killed_handles) == 0 do
        []
      else
        ms = max(deadline - System.monotonic_time(:millisecond), 0)
        task = spawn_release_task(core, clean_handles, :deliver, killed_handles, ms)

        handles =
          Enum.concat(Map.values(killed_handles)) ++ Enum.concat(Map.values(clean_handles))

        job = %Job{
          task: task,
          primary: clean_handles,
          mode: :deliver,
          orphan: killed_handles,
          handles: handles,
          on_done: &nop/3
        }

        yield_jobs([job], deadline)
      end

    unconfirmed ++ active_unconfirmed ++ final_unconfirmed
  end

  defp yield_jobs([], _deadline), do: []

  defp yield_jobs(jobs, deadline) do
    # Give the inner coordinator slack past `deadline` to return partial results
    # instead of killing the coordinator and marking healthy sibling releases unconfirmed.
    timeout = max(deadline - System.monotonic_time(:millisecond), 0) + @stop_yield_slack_ms

    results =
      Task.yield_many(Enum.map(jobs, & &1.task), timeout: timeout, on_timeout: :kill_task)

    for {job, {_task, result}} <- Enum.zip(jobs, results),
        handle <- job_unconfirmed(result, job.handles),
        do: handle
  end

  defp job_unconfirmed({:ok, {primary_left, orphan_left}}, _handles) do
    left = merge_left(primary_left, orphan_left)
    if map_size(left) > 0, do: Helyx.Reason.log_term("a resource could not be released", left)
    Enum.concat(Map.values(orphan_left)) ++ Enum.concat(Map.values(primary_left))
  end

  defp job_unconfirmed(_failed, handles) do
    if handles != [],
      do: Helyx.Reason.log_term("a resource could not be released", %{timeout: handles})

    handles
  end

  defp deliver_hook(state, ref, entry, run, result) do
    state = state |> pop_tasks([ref]) |> Asks.ended(entry.task.pid)
    result = hook_limit(result, run)
    mode = if result == :limit, do: :cancel, else: :deliver
    run = Map.put(run, :pid, entry.task.pid)

    start_release(state, collect_handles([entry]), mode, %{}, entry.turn_id, nil, fn s, left, _ ->
      outcome =
        if release_error(left),
          do: {:failed, "a resource of the hook could not be released"},
          else: hook_outcome(result, run)

      answer_hook(s, run, outcome)
    end)
  end

  defp deliver_source(state, ref, entry) do
    state = pop_tasks(state, [ref])

    start_release(state, collect_handles([entry]), :deliver, %{}, nil, nil, fn s, left, _ ->
      _ = release_error(left)
      Sources.down(s, entry.task.pid)
    end)
  end

  defp deliver_server(state, ref, entry, source, launch_ref) do
    state = pop_tasks(state, [ref])

    start_release(state, collect_handles([entry]), :deliver, %{}, nil, nil, fn s, left, _ ->
      _ = release_error(left)
      send(source, {launch_ref, :released, if(left == %{}, do: :ok, else: :unconfirmed)})
      s
    end)
  end

  defp deliver_provider(state, ref, entry, result) do
    state = pop_tasks(state, [ref])
    by_tool = collect_handles([entry])

    state =
      if by_tool != %{},
        do: TurnLoop.provider_dying(state, entry.task.pid),
        else: state

    start_release(state, by_tool, :deliver, %{}, nil, nil, fn s, left, _ ->
      reason = down_reason(release_error(left) || result)
      deliver_provider_down(s, entry.task.pid, reason)
    end)
  end

  defp deliver_answered(state, ref, entry, result) do
    {orphans, state} = pop_orphans(state, entry)

    for orphan <- orphans, do: shutdown_task(orphan.task)

    state =
      state
      |> Progress.clear_tokens(Enum.map(orphans, & &1.progress_token))
      |> pop_tasks([ref])
      |> drop_exits(Enum.map(orphans, & &1.task.pid))
      |> Asks.ended(entry.task.pid)
      |> end_orphan_asks(orphans)

    primary = collect_handles([entry])
    orphan_handles = collect_handles(orphans)

    run_id =
      case entry.kind,
        do: (
          {:run, id} -> id
          _ -> nil
        )

    start_release(state, primary, :deliver, orphan_handles, entry.turn_id, run_id, fn s,
                                                                                      left,
                                                                                      oleft ->
      _ = release_error(oleft)
      s = mark_ended(s, entry.kind)
      deliver_entry_outcome(s, entry, release_error(left) || result)
    end)
  end

  @doc false
  def end_orphan_asks(state, orphans),
    do: Enum.reduce(orphans, state, &Asks.ended(&2, &1.task.pid))

  defp pop_orphans(%State{runs: runs} = state, %Entry{} = entry) do
    case chain(entry) do
      nil ->
        {[], state}

      chain_id ->
        turn_id = entry.turn_id
        {nested_refs, nested_ids} = Nested.orphans(runs.tasks, entry, turn_id, chain_id)

        hook_refs =
          for {ref, %Entry{turn_id: ^turn_id, kind: {:hook, hook_chain_id, _run}}} <- runs.tasks,
              hook_chain_id in [chain_id | nested_ids],
              do: ref

        {gone, tasks} = Map.split(runs.tasks, nested_refs ++ hook_refs)
        orphans = Map.values(gone)
        state = %{state | runs: %{runs | tasks: tasks}}
        state = if call_kind?(entry.kind), do: Nested.drop(state, chain_id), else: state
        {orphans, state}
    end
  end

  @doc false
  def kill_and_release(%State{runs: runs} = state, refs, turn_id) do
    {gone, tasks} = Map.split(runs.tasks, refs)
    entries = Map.values(gone)
    for entry <- entries, do: shutdown_task(entry.task)

    state =
      %{state | runs: %{runs | tasks: tasks}}
      |> Progress.clear_tokens(Enum.map(entries, & &1.progress_token))
      |> drop_exits(Enum.map(entries, & &1.task.pid))

    by_tool = collect_handles(entries)

    start_release(state, by_tool, :cancel, %{}, turn_id, nil, fn s, _left, _oleft -> s end)
  end

  # Task.shutdown unlinks before killing and waits for :DOWN, so flush any
  # already-queued :EXIT and drop the pid from `exiting` to avoid leaking it.
  defp shutdown_task(%Task{pid: pid} = task) do
    _ = Task.shutdown(task, :brutal_kill)

    receive do
      {:EXIT, ^pid, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp drop_exits(%State{runs: %__MODULE__{exiting: exiting} = runs} = state, pids),
    do: %{state | runs: %{runs | exiting: Enum.reduce(pids, exiting, &MapSet.delete(&2, &1))}}

  defp start_release(state, primary, _mode, orphan, _turn_id, _run_id, on_done)
       when map_size(primary) == 0 and map_size(orphan) == 0,
       do: on_done.(state, %{}, %{})

  # Serialize release batches per session (one active batch at a time; tools within
  # a batch still release in parallel) so two batches never signal a shared PGID handle
  # concurrently before `:atomics` marks it gone.
  defp start_release(%State{runs: runs} = state, primary, mode, orphan, turn_id, run_id, on_done) do
    handles = Enum.concat(Map.values(orphan)) ++ Enum.concat(Map.values(primary))

    job = %Job{
      primary: primary,
      mode: mode,
      orphan: orphan,
      handles: handles,
      on_done: on_done,
      turn_id: turn_id,
      run_id: run_id
    }

    if map_size(runs.releases) == 0 do
      launch_release_job(state, job)
    else
      %{state | runs: %{runs | release_queue: runs.release_queue ++ [job]}}
    end
  end

  defp pump_release_queue(
         %State{runs: %__MODULE__{releases: releases, release_queue: [next | rest]} = runs} =
           state
       )
       when map_size(releases) == 0 do
    launch_release_job(%{state | runs: %{runs | release_queue: rest}}, next)
  end

  defp pump_release_queue(state), do: state

  defp launch_release_job(%State{runs: runs} = state, %Job{} = job) do
    task = spawn_release_task(state.core, job.primary, job.mode, job.orphan, runs.release_ms)
    job = %{job | task: task}
    %{state | runs: %{runs | releases: Map.put(runs.releases, task.ref, job)}}
  end

  defp spawn_release_task(core, primary, mode, orphan, ms) do
    supervisor = Helyx.Core.task_supervisor(core)

    Task.Supervisor.async_nolink(supervisor, fn ->
      Process.flag(:trap_exit, true)
      deadline = System.monotonic_time(:millisecond) + ms
      run_release_groups(primary, mode, orphan, deadline, supervisor)
    end)
  end

  defp run_release_groups(primary, mode, orphan, deadline, supervisor) do
    specs =
      for({tool, handles} <- primary, handles != [], do: {:primary, tool, handles, mode}) ++
        for({tool, handles} <- orphan, handles != [], do: {:orphan, tool, handles, :cancel})

    tasks =
      for {bucket, tool, handles, rel_mode} <- specs do
        release = fn -> tool.release(handles, rel_mode, deadline) end

        {bucket, tool, handles,
         Task.Supervisor.async(supervisor, Helyx.Reason, :task, ["tool release crashed", release])}
      end

    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    results =
      Task.yield_many(Enum.map(tasks, &elem(&1, 3)), timeout: timeout, on_timeout: :kill_task)

    Enum.reduce(Enum.zip(tasks, results), {%{}, %{}}, fn
      {{bucket, tool, handles, _task}, {_t2, result}}, {p_acc, o_acc} ->
        case still_held(result, handles) do
          [] ->
            {p_acc, o_acc}

          left when bucket == :primary ->
            {Map.update(p_acc, tool, left, &(&1 ++ left)), o_acc}

          left when bucket == :orphan ->
            {p_acc, Map.update(o_acc, tool, left, &(&1 ++ left))}
        end
    end)
  end

  defp still_held({:ok, left}, handles) when is_list(left) do
    if left -- handles != [], do: handles, else: left
  end

  defp still_held(_failed, handles), do: handles

  defp maybe_finish_wait_cleanup(
         %State{
           phase:
             %Flow.Waiting{wait: %Wait{cleanup: %{turn_id: turn_id} = cleanup} = wait} = phase
         } = state,
         turn_id,
         left
       ) do
    error = cleanup.error || release_error(left)
    state = %{state | phase: %{phase | wait: %{wait | cleanup: %{cleanup | error: error}}}}

    if releasing_turn?(state.runs, turn_id, cleanup.scope),
      do: state,
      else: TurnLoop.progress(Wait.cleanup_done(state))
  end

  defp maybe_finish_wait_cleanup(state, _turn_id, _left), do: state

  defp deliver_provider_down(%State{summary_call: %Summary{pid: pid}} = state, pid, reason),
    do: Summary.handle({:provider_down, pid, reason}, state)

  defp deliver_provider_down(state, pid, reason),
    do: TurnLoop.handle({:provider_down, pid, reason}, state)

  defp deliver_entry_outcome(
         state,
         %Entry{kind: {:nested, nested_id, root_id, _ref}},
         result
       ),
       do: Nested.finish(state, root_id, nested_id, result)

  defp deliver_entry_outcome(state, %Entry{kind: {:call, call_id}, turn_id: turn_id}, result),
    do: deliver_tool_result(state, turn_id, call_id, checked(result))

  defp deliver_entry_outcome(
         state,
         %Entry{kind: {:placed, call_id, _place}, turn_id: turn_id},
         result
       ),
       do: deliver_tool_result(state, turn_id, call_id, checked(result))

  defp deliver_entry_outcome(state, %Entry{kind: {:run, id}}, result) do
    normalized =
      case checked(result) do
        {kind, _spec} when kind in [:suspend_tool, :suspend_hook] ->
          {:error, "durable suspension is not supported in background tool runs"}

        other ->
          other
      end

    message = Background.end_message(id, normalized)
    state |> Steering.push_end(message) |> TurnLoop.settle()
  end

  defp deliver_entry_outcome(state, %Entry{kind: {:settle, ref}}, answer),
    do: Settle.answer(state, ref, answer)

  defp deliver_entry_outcome(state, %Entry{kind: {:approval, call_id}, turn_id: turn_id}, result),
    do: deliver_approval(state, turn_id, call_id, decision(result))

  defp deliver_tool_result(
         %State{
           phase: %Flow.Suspended{
             turn: %Turn{id: turn_id, tool_queue: %{running: running}}
           }
         } = state,
         turn_id,
         call_id,
         result
       )
       when is_map_key(running, call_id),
       do: Suspended.call_done(state, call_id, result)

  defp deliver_tool_result(
         %State{phase: %{turn: %Turn{id: turn_id, tool_queue: %{running: running}}}} = state,
         turn_id,
         call_id,
         {kind, _spec} = suspended
       )
       when is_map_key(running, call_id) and kind in [:suspend_tool, :suspend_hook],
       do: state |> TurnInactivity.touch() |> Suspended.park_call(call_id, suspended)

  defp deliver_tool_result(
         %State{phase: %{turn: %Turn{id: turn_id, tool_queue: %{running: running}}}} = state,
         turn_id,
         call_id,
         result
       )
       when is_map_key(running, call_id),
       do: state |> TurnInactivity.touch() |> ToolRuns.result(call_id, result)

  defp deliver_tool_result(state, _turn_id, _call_id, _result), do: state

  defp deliver_approval(
         %State{phase: %{turn: %Turn{id: turn_id, approval_chains: chains}}} = state,
         turn_id,
         call_id,
         decision
       ) do
    if ApprovalChains.running?(chains, call_id),
      do: state |> TurnInactivity.touch() |> Approvals.result(call_id, decision),
      else: state
  end

  defp deliver_approval(state, _turn_id, _call_id, _decision), do: state

  defp mark_ended(%State{runs: runs} = state, {:run, id}),
    do: %{
      state
      | runs: %{runs | background: Background.ended(runs.background, {:background, id})}
    }

  defp mark_ended(state, _kind), do: state

  defp answer_hook(state, run, outcome) do
    state =
      if hook_recorded?(run.point, outcome) do
        record = %{
          point: run.point,
          call_id: hook_call_id(run.call_id),
          execution_id: Map.get(run.input, :execution_id),
          message_id: Map.get(run.input, :message_id),
          parent_call_id: Map.get(run.input, :parent_call_id),
          parent_execution_id: Map.get(run.input, :parent_execution_id),
          hook: run.module,
          outcome: outcome,
          call: run.record,
          pid: Map.get(run, :pid)
        }

        Records.hook(state, run.turn_id, record)
      else
        state
      end
      |> Asks.ended(Map.get(run, :pid))

    GenServer.reply(run.from, outcome)
    state
  end

  defp hook_call_id({:settle, _ref}), do: nil
  defp hook_call_id(call_id), do: call_id

  defp hook_recorded?(:before_tool, {:answer, :pass}), do: false
  defp hook_recorded?(:after_tool, {:answer, :keep}), do: false
  defp hook_recorded?(:before_settle, {:answer, :settle}), do: false
  defp hook_recorded?(_point, _outcome), do: true

  defp hook_limit({:exit, :killed} = result, run) do
    if System.monotonic_time(:millisecond) - run.started_ms >= run.ms, do: :limit, else: result
  end

  defp hook_limit(result, _run), do: result

  defp hook_outcome({:exit, reason}, _run) do
    Helyx.Reason.log("hook crashed", reason)
    {:failed, "it crashed: " <> Helyx.Reason.text(reason)}
  end

  defp hook_outcome(:limit, run), do: {:failed, "it ran past its limit of #{run.ms} ms"}
  defp hook_outcome(answer, _run), do: answer

  @doc false
  def spawn_task(
        %State{} = state,
        kind,
        turn_id,
        tool,
        fun,
        progress_token \\ nil,
        execution \\ nil
      ) do
    session = self()
    background_dir = state.background_dir

    task =
      Task.Supervisor.async(Helyx.Core.task_supervisor(state.core), fn ->
        Process.put(:helyx_session, session)
        Process.put(:helyx_background_dir, background_dir)
        fun.()
      end)

    entry = %Entry{
      task: task,
      kind: kind,
      turn_id: turn_id,
      tool: tool,
      progress_token: progress_token,
      execution: execution
    }

    state = put_entry(state, task.ref, entry)
    {task, %{state | runs: %{state.runs | exiting: MapSet.put(state.runs.exiting, task.pid)}}}
  end

  @spec source_body(module(), map(), pid()) :: (-> no_return())
  @dialyzer {:nowarn_function, source_body: 3}
  defp source_body(plugin, info, session) do
    fn ->
      Process.put(:helyx_source, plugin)
      Helyx.Reason.task("tool source crashed", fn -> run_source(plugin, info, session) end)
    end
  end

  defp run_source(plugin, info, session) do
    source = self()
    spawn(fn -> guard(source, session) end)
    Process.flag(:trap_exit, true)

    try do
      plugin.source(info)
    catch
      :exit, :normal -> :ok
    end

    exit(:shutdown)
  end

  # Trap exits in the source means a brutal kill of Session.Server would leave it
  # alive unless this unlinked guard kills it on :DOWN.
  defp guard(source, session) do
    source_ref = Process.monitor(source)
    session_ref = Process.monitor(session)

    receive do
      {:DOWN, ^session_ref, :process, _pid, _reason} -> Process.exit(source, :kill)
      {:DOWN, ^source_ref, :process, _pid, _reason} -> :ok
    end
  end

  @doc false
  def lookup_tool(%State{registry: registry, runs: runs}, name) do
    case Map.fetch(ToolRegistry.modules(registry), name) do
      {:ok, tool} -> if source_live?(runs, tool), do: {:ok, tool}, else: :error
      :error -> :error
    end
  end

  @doc false
  def live_tool_names(%State{registry: registry, runs: runs}) do
    for {name, tool} <- ToolRegistry.modules(registry), source_live?(runs, tool), do: name
  end

  defp source_live?(runs, tool), do: not Helyx.Tool.source?(tool) or source_pid(runs, tool) != nil

  @doc false
  def tool_md5(tool) when is_atom(tool) do
    tool.module_info(:md5)
  rescue
    _ -> nil
  end

  @doc false
  def source_pid(%__MODULE__{tasks: tasks}, plugin) do
    Enum.find_value(tasks, fn
      {_ref, %Entry{kind: {:source, ^plugin}, task: %{pid: pid}}} -> pid
      _other -> nil
    end)
  end

  defp source_plugin(%__MODULE__{tasks: tasks}, pid) do
    Enum.find_value(tasks, fn
      {_ref, %Entry{kind: {:source, plugin}, task: %{pid: ^pid}}} -> plugin
      _other -> nil
    end)
  end

  defp holding_task(runs, pid),
    do: find_task(runs, &(&1.task.pid == pid and &1.tool != nil))

  defp tool_call_task(runs, pid),
    do: find_task(runs, &(&1.task.pid == pid and call_kind?(&1.kind)))

  defp chain_call(runs, pid) do
    with {_ref, entry} <- find_task(runs, &(&1.task.pid == pid)),
         chain_id when chain_id != nil <- chain(entry),
         do: {entry.turn_id, chain_id}
  end

  defp chain(%Entry{kind: {:call, call_id}}), do: call_id
  defp chain(%Entry{kind: {:placed, call_id, _place}}), do: call_id
  defp chain(%Entry{kind: {:nested, nested_id, _root_id, _ref}}), do: nested_id
  defp chain(%Entry{kind: {:approval, call_id}}), do: call_id
  defp chain(%Entry{kind: {:settle, ref}}), do: {:settle, ref}
  defp chain(%Entry{}), do: nil

  defp call_kind?({:call, _call_id}), do: true
  defp call_kind?({:placed, _call_id, _place}), do: true
  defp call_kind?(_kind), do: false

  defp placed({:call, call_id}, id), do: {:placed, call_id, id}
  defp placed({:placed, call_id, _place}, id), do: {:placed, call_id, id}

  @doc false
  def find_task(%__MODULE__{tasks: tasks}, match?) do
    Enum.find(tasks, fn {_ref, entry} -> match?.(entry) end)
  end

  defp put_entry(%State{runs: runs} = state, ref, entry),
    do: %{state | runs: %{runs | tasks: Map.put(runs.tasks, ref, entry)}}

  defp pop_tasks(%State{runs: runs} = state, refs) do
    {gone, tasks} = Map.split(runs.tasks, refs)
    tokens = for {_ref, entry} <- gone, do: entry.progress_token
    Progress.clear_tokens(%{state | runs: %{runs | tasks: tasks}}, tokens)
  end

  defp collect_handles(entries) do
    Enum.reduce(entries, %{}, fn
      %Entry{tool: tool, handles: [_ | _] = handles}, acc when tool != nil ->
        Map.update(acc, tool, handles, &(&1 ++ handles))

      _entry, acc ->
        acc
    end)
  end

  defp merge_left(a, b), do: Map.merge(a, b, fn _tool, x, y -> x ++ y end)

  defp release_error(left) when map_size(left) == 0, do: nil
  defp release_error(_left), do: {:error, "a resource of the call could not be released"}

  @doc false
  def refusal, do: unreleased() <> "; the call was not run"
  defp unreleased, do: "a resource from an earlier call could not be released"

  defp down_reason({:exit, :killed}), do: :provider_timeout
  defp down_reason({:exit, {:shutdown, reason}}), do: reason
  defp down_reason({:exit, reason}), do: {:task_exit, reason}
  defp down_reason({:error, _text} = error), do: error

  defp decision(:allow), do: :allow
  defp decision({:deny, text}), do: {:deny, Helyx.Message.cut_result(text)}

  defp decision({:exit, reason}) do
    Helyx.Reason.log("approval chain crashed", reason)
    decision({:deny, "the approval chain crashed: " <> Helyx.Reason.text(reason)})
  end

  defp checked({:suspend_tool, _} = s), do: s
  defp checked({:suspend_hook, _} = s), do: s

  defp checked({:exit, reason}) do
    Helyx.Reason.log("tool crashed", reason)
    checked({:error, "tool crashed: " <> Helyx.Reason.text(reason)})
  end

  defp checked({status, text}) when is_binary(text), do: {status, Helyx.Message.cut_result(text)}

  defp checked({status, text, blocks}) when is_binary(text),
    do: {status, Helyx.Message.cut_result(text), blocks}

  defp checked({status, content}) when is_list(content), do: {status, content}

  defp checked({status, content, blocks}) when is_list(content), do: {status, content, blocks}

  defp nop(state, _a, _b), do: state
end
