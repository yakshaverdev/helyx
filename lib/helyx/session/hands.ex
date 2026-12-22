defmodule Helyx.Session.Hands do
  @moduledoc """
  Runs tool calls for one session in one working directory, as Tasks linked
  to the hands (ADR 0003, ADR 0004).

  A result goes to the session as `{:tool_result, turn_id, call_id,
  {status, text}}`, or `{status, text, ui_blocks}` with the UI blocks of the
  tool (docs/features/ui-blocks.md); an unknown tool gives an error result
  and starts no Task. The hands call the tool's `release/3` with the handles
  of a Task when the call ends, however it ended
  (docs/features/tool-resource-release.md).

  A provider start answers as `{:provider_start, ref, {:ok, pid} | {:error,
  text}}` and its process end as `{:provider_down, pid, reason}` (ADR 0007).
  """

  use GenServer

  alias Helyx.Message.ToolCall
  alias Helyx.Session.Ask
  alias Helyx.Session.Background

  alias Helyx.Session.Hands.{
    Approval,
    Chain,
    End,
    Entry,
    Hooks,
    Outcome,
    Release,
    Settle,
    Sources,
    State
  }

  @doc """
  Starts the hands for a session, with `core:`, `cwd:`, `background_dir:`,
  `session:`, `tools:`, and `hooks:`, the hook modules and their limits of each
  point (`Helyx.Core.hooks/1`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, struct!(State, opts))

  @doc """
  Starts a tool call with the map of `Helyx.Tool.context/0`; the hands add the
  Core, the tool names, the called tool, its source, and the call id. A cast.
  """
  @spec run(pid(), String.t(), ToolCall.t(), map()) :: :ok
  def run(hands, turn_id, %ToolCall{} = call, context),
    do: GenServer.cast(hands, {:run, turn_id, call, context})

  @doc """
  Starts the provider process: `fun` gets the ref of the armed connect kill and
  runs in a Task of the hands. The answer comes as
  `{:provider_start, ref, {:ok, pid}}`, or with an error text once a handle is
  unconfirmed.
  """
  @spec start_provider(pid(), module(), (:timer.tref() -> term())) :: reference()
  def start_provider(hands, provider, fun) when is_function(fun, 1) do
    ref = make_ref()
    GenServer.cast(hands, {:start_provider, ref, provider, fun})
    ref
  end

  @doc """
  Asks the hands to cancel the turn's call Tasks and release their handles; a
  background run of the turn stays (docs/features/background-bash.md). Read the
  answer with `:gen_server.check_response/2` or
  `:gen_server.receive_response/2`: `:ok`, or an error with a fixed text when
  a handle stays unconfirmed.
  """
  @spec request_cancel(pid(), String.t()) :: :gen_server.request_id()
  def request_cancel(hands, turn_id), do: :gen_server.send_request(hands, {:cancel, turn_id})

  @doc """
  Asks the hands to revoke the turn: cancel its call Tasks and its background
  runs, and release their handles. The answer is `{:revoked, ids, error}`
  (ADR 0014, invariant 4).
  """
  @spec request_revoke(pid(), String.t()) :: :gen_server.request_id()
  def request_revoke(hands, turn_id), do: :gen_server.send_request(hands, {:revoke, turn_id})

  @doc """
  Stops the hands with `:shutdown`: every Task ends, and its handles get a
  release with `:cancel` by `deadline` (monotonic ms). The answer is every
  handle that a release left unconfirmed
  (docs/features/tool-resource-release.md).
  """
  @spec stop(pid(), integer(), timeout()) :: [term()]
  def stop(hands, deadline, timeout), do: GenServer.call(hands, {:stop, deadline}, timeout)

  @doc """
  The number of live background runs of the session: each Task place from its
  call to the end of its run. A call, because only the hands know them; the
  caller bounds it (docs/features/idle-unload.md).
  """
  @spec live_runs(pid(), timeout()) :: non_neg_integer()
  def live_runs(hands, timeout), do: GenServer.call(hands, :live_runs, timeout)

  @doc """
  Frees the place of the background run `id`, whose end a turn took. An id with
  no place changes nothing. A cast, as `run/4`
  (docs/features/background-bash.md).
  """
  @spec taken(pid(), String.t()) :: :ok
  def taken(hands, id), do: GenServer.cast(hands, {:taken, id})

  @doc "Cancels running background tasks matching `ids`, returning any ids already finished in flight."
  @spec revoke_runs(pid(), [String.t()]) :: {:ok, [String.t()]}
  def revoke_runs(_hands, []), do: {:ok, []}
  def revoke_runs(hands, ids), do: GenServer.call(hands, {:revoke_runs, ids}, :infinity)

  @doc """
  Removes `disabled` plugin modules from the hands' tool and hook tables and
  cancels any running tasks (tool calls, hooks, sources, background runs) that
  belong to them, releasing their handles before replying with cancelled call
  ids.
  """
  @spec disable_plugins(pid(), MapSet.t(module())) :: [String.t()]
  def disable_plugins(hands, disabled),
    do: GenServer.call(hands, {:disable_plugins, disabled}, :infinity)

  @doc "Replaces the hands' cached tool and hook maps with the current active tables."
  @spec sync_plugins(
          pid(),
          %{String.t() => module()},
          %{Helyx.Hook.point() => [{module(), pos_integer()}]}
        ) :: :ok
  def sync_plugins(hands, tools, hooks),
    do: GenServer.call(hands, {:sync_plugins, tools, hooks}, :infinity)

  @doc """
  Atomically cancels any running tasks belonging to `disabled` and installs
  replacement `tools` and `hooks` tables in one call so live sessions never
  observe an intermediate state without active hooks.
  """
  @spec swap_plugins(
          pid(),
          MapSet.t(module()),
          %{String.t() => module()},
          %{Helyx.Hook.point() => [{module(), pos_integer()}]}
        ) :: [String.t()]
  def swap_plugins(hands, disabled, tools, hooks),
    do: GenServer.call(hands, {:swap_plugins, disabled, tools, hooks}, :infinity)

  @impl true
  def init(%State{} = state) do
    Process.flag(:trap_exit, true)
    {:ok, state}
  end

  @impl true
  def handle_call(request, from, state), do: call(request, from, state)

  @impl true
  def handle_cast(request, state), do: cast(request, state)

  @impl true
  def handle_info(message, state), do: info(message, state)

  # Drop holds from already-killed Tasks; plugins clean up on Task exit.
  defp call({:hold, handle}, {pid, _tag}, state) do
    case State.holding(state, pid) do
      nil ->
        {:reply, :ok, state}

      {ref, entry} ->
        if function_exported?(entry.tool, :release, 3) do
          {:reply, :ok, State.put(state, ref, %{entry | handles: [handle | entry.handles]})}
        else
          {:reply, :no_release, state}
        end
    end
  end

  defp call({:unhold, handles}, {pid, _tag}, state) do
    case State.task(state, pid) do
      nil ->
        {:reply, :ok, state}

      {ref, entry} ->
        {:reply, :ok, State.put(state, ref, %{entry | handles: entry.handles -- handles})}
    end
  end

  # Exclude this Task's ref so repeated background/0 calls reuse its slot.
  defp call(:background, {pid, _tag}, state) do
    with {ref, %Entry{kind: kind} = entry} <- State.tool_call(state, pid),
         {:ok, id} <-
           Background.reserve(state.background, State.live_runs(state, ref), state.background_dir) do
      {:reply, {:ok, %{id: id, dir: state.background_dir}},
       State.put(state, ref, %{entry | kind: placed(kind, id)})}
    else
      nil -> {:reply, {:error, "only a tool call can run in the background"}, state}
      error -> {:reply, error, state}
    end
  end

  defp call(:live_runs, _from, state), do: {:reply, State.live_runs(state), state}

  defp call({:started, {status, text}}, {pid, _tag}, state) do
    case State.tool_call(state, pid) do
      {ref, %Entry{kind: {:placed, _call_id, id}} = entry} ->
        result = {:started, {status, Background.start(id, text)}, pid}
        send(state.session, Outcome.of(entry, result))
        {:reply, :ok, State.put(state, ref, %{entry | kind: {:run, id}})}

      _no_place ->
        {:reply, :no_place, state}
    end
  end

  defp call({:hook, request}, {pid, _tag} = from, state),
    do: {:noreply, Hooks.start(state, from, pid, request)}

  # Keep background runs alive across normal turn cancel; only :revoke kills them.
  defp call({:cancel, turn_id}, _from, state) do
    refs =
      for {ref, %Entry{turn_id: ^turn_id, kind: kind}} <- state.tasks,
          not match?({:run, _id}, kind),
          do: ref

    {left, state} = End.finish(state, refs, :cancel, state.release_ms, true)
    {:reply, Release.error(left) || :ok, state}
  end

  defp call({:revoke, turn_id}, _from, state) do
    refs = for {ref, %Entry{turn_id: ^turn_id}} <- state.tasks, do: ref
    ids = for {_ref, %Entry{turn_id: ^turn_id, kind: {:run, id}}} <- state.tasks, do: id
    {left, state} = End.finish(state, refs, :cancel, state.release_ms, true)
    {:reply, {:revoked, ids, Release.error(left)}, state}
  end

  defp call({:revoke_runs, ids}, _from, state) do
    id_set = MapSet.new(ids)

    {refs, killed} =
      for {ref, %Entry{kind: {:run, id}}} <- state.tasks,
          MapSet.member?(id_set, id),
          reduce: {[], MapSet.new()} do
        {rs, ks} -> {[ref | rs], MapSet.put(ks, id)}
      end

    {left, state} = End.finish(state, refs, :cancel, state.release_ms, true)
    Release.error(left)
    bg = Enum.reduce(ids, state.background, &Background.taken(&2, &1))
    in_flight = Enum.reject(ids, &MapSet.member?(killed, &1))
    {:reply, {:ok, in_flight}, %{state | background: bg}}
  end

  defp call({:stop, deadline}, _from, state) do
    ms = max(deadline - System.monotonic_time(:millisecond), 0)
    {left, state} = End.finish(state, Map.keys(state.tasks), :cancel, ms, true)
    Release.error(left)
    {:stop, :shutdown, state.unconfirmed, state}
  end

  defp call({:disable_plugins, disabled}, _from, state) do
    tools = Map.reject(state.tools, fn {_name, tool} -> MapSet.member?(disabled, tool) end)

    hooks =
      for {point, list} <- state.hooks,
          kept = Enum.reject(list, fn {mod, _ms} -> MapSet.member?(disabled, mod) end),
          kept != [],
          into: %{},
          do: {point, kept}

    {call_ids, state} = cancel_and_replace_plugins(state, disabled, tools, hooks)
    {:reply, call_ids, state}
  end

  defp call({:swap_plugins, disabled, tools, hooks}, _from, state) do
    {call_ids, state} = cancel_and_replace_plugins(state, disabled, tools, hooks)
    {:reply, call_ids, state}
  end

  defp call({:sync_plugins, tools, hooks}, _from, state) do
    {:reply, :ok, %{state | tools: tools, hooks: hooks}}
  end

  defp cancel_and_replace_plugins(state, disabled, tools, hooks) do
    direct_refs =
      for {ref, %Entry{tool: tool}} <- state.tasks,
          tool != nil and MapSet.member?(disabled, tool),
          do: ref

    cancelled_calls =
      for ref <- direct_refs,
          %Entry{turn_id: turn_id, kind: kind} <- [Map.fetch!(state.tasks, ref)],
          call_id = call_id_of(kind),
          call_id != nil,
          into: MapSet.new(),
          do: {turn_id, call_id}

    orphan_hook_refs =
      for {ref, %Entry{turn_id: turn_id, kind: {:hook, call_id, _run}}} <- state.tasks,
          MapSet.member?(cancelled_calls, {turn_id, call_id}),
          do: ref

    refs = Enum.uniq(direct_refs ++ orphan_hook_refs)
    cancelled = for ref <- refs, do: Map.fetch!(state.tasks, ref)

    {_left, state} = End.finish(state, refs, :cancel, state.release_ms, true)

    state =
      Enum.reduce(cancelled, %{state | tools: tools, hooks: hooks}, fn entry, acc ->
        notify_disabled(entry, cancelled_calls, acc)
      end)

    call_ids = for {_turn_id, call_id} <- cancelled_calls, do: call_id
    {call_ids, state}
  end

  defp call_id_of({:call, call_id}), do: call_id
  defp call_id_of({:placed, call_id, _place}), do: call_id
  defp call_id_of(_kind), do: nil

  defp notify_disabled(%Entry{kind: {:call, call_id}} = entry, _calls, state),
    do: answer(state, entry.turn_id, call_id, "tool disabled: plugin is disabled")

  defp notify_disabled(%Entry{kind: {:placed, call_id, _place}} = entry, _calls, state),
    do: answer(state, entry.turn_id, call_id, "tool disabled: plugin is disabled")

  defp notify_disabled(%Entry{kind: {:hook, call_id, run}} = entry, calls, state) do
    if not MapSet.member?(calls, {entry.turn_id, call_id}) do
      GenServer.reply(run.from, {:failed, "the hook plugin is disabled"})
    end

    state
  end

  defp notify_disabled(%Entry{kind: {:source, _plugin}, task: task}, _calls, state) do
    send(state.session, {:source_down, task.pid})
    state
  end

  defp notify_disabled(%Entry{kind: :provider} = entry, _calls, state) do
    send(state.session, Outcome.of(entry, {:error, "the provider plugin is disabled"}))
    state
  end

  defp notify_disabled(%Entry{kind: {:run, id}} = entry, _calls, state) do
    send(state.session, Outcome.of(entry, {:error, "tool disabled: plugin is disabled"}))
    %{state | background: Background.ended(state.background, {:background, id})}
  end

  defp notify_disabled(_entry, _calls, state), do: state

  defp placed({:call, call_id}, id), do: {:placed, call_id, id}
  defp placed({:placed, call_id, _place}, id), do: {:placed, call_id, id}

  defp cast({:run, turn_id, call, context}, state) do
    state =
      if state.unconfirmed != [],
        do: answer(state, turn_id, call.id, Outcome.refusal()),
        else: start(state, turn_id, call, context)

    {:noreply, state}
  end

  defp cast({:start_provider, ref, provider, fun}, state) do
    {result, state} =
      cond do
        state.unconfirmed != [] ->
          {{:error, Outcome.refusal()}, state}

        Helyx.Core.plugin_disabled?(state.core, provider) ->
          {{:error, "the provider plugin is disabled"}, state}

        true ->
          # Arm connect kill inside the Task before running any plugin code.
          ms = state.connect_ms

          body = fn ->
            {:ok, tref} = :timer.kill_after(ms)
            fun.(tref)
          end

          {task, state} =
            spawn_task(state, :provider, nil, provider, fn ->
              Helyx.Reason.task("provider process crashed", body)
            end)

          {{:ok, task.pid}, state}
      end

    send(state.session, {:provider_start, ref, result})
    {:noreply, state}
  end

  defp cast({:settle, _ref, _turn_id, _input, _context} = request, state),
    do: {:noreply, Settle.start(state, request)}

  defp cast({:approve, _turn_id, _call, _context, _provider} = request, state),
    do: {:noreply, Approval.start(state, request)}

  defp cast({:source, request}, state), do: {:noreply, Sources.handle(request, state)}

  defp cast({:taken, id}, state),
    do: {:noreply, %{state | background: Background.taken(state.background, id)}}

  defp info({ref, result}, %State{tasks: tasks} = state) when is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, End.deliver(ref, result, state)}
  end

  defp info({:DOWN, ref, :process, _pid, reason}, %State{tasks: tasks} = state)
       when is_map_key(tasks, ref) do
    {:noreply, End.deliver(ref, {:exit, reason}, state)}
  end

  # Ignore Task EXIT signals (handled via reply/:DOWN); trapped parent exits stop GenServer before handle_info.
  defp info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {_ref, %Entry{task: task}} <- state.tasks, do: Task.shutdown(task, :brutal_kill)
    :ok
  end

  defp start(state, turn_id, %ToolCall{} = call, context) do
    case Sources.lookup(state, call.name) do
      :error ->
        answer(state, turn_id, call.id, "unknown tool: #{call.name}")

      {:ok, tool} ->
        start_tool(state, turn_id, call, tool, context)
    end
  end

  defp start_tool(state, turn_id, call, tool, context) do
    if Helyx.Core.plugin_disabled?(state.core, tool) do
      answer(state, turn_id, call.id, "tool disabled: plugin is disabled")
    else
      cwd = state.cwd
      hooks = state.hooks

      context =
        context
        |> Map.merge(%{
          core: state.core,
          tools: filter_tools(Sources.names(state), context),
          source: Sources.pid(state, tool),
          tool: call.name,
          call_id: call.id
        })
        |> Map.delete(:turn_tools)

      {_task, state} =
        spawn_task(state, {:call, call.id}, turn_id, tool, fn ->
          Process.put(:helyx_call, context)
          Ask.await_go()
          Chain.run(tool, call, cwd, turn_id, hooks)
        end)

      state
    end
  end

  @doc false
  def filter_tools(names, %{turn_tools: allowed}) when is_list(allowed),
    do: Enum.filter(names, &(&1 in allowed))

  def filter_tools(names, _context), do: names

  @doc false
  def spawn_task(state, kind, turn_id, tool, fun) do
    hands = self()
    session = state.session
    background_dir = state.background_dir

    task =
      Task.Supervisor.async(Helyx.Core.task_supervisor(state.core), fn ->
        Process.put(:helyx_hands, hands)
        Process.put(:helyx_session, session)
        Process.put(:helyx_background_dir, background_dir)
        fun.()
      end)

    if asker = Ask.asker(kind), do: send(session, {:asker, turn_id, task.pid, asker})

    entry = %Entry{task: task, kind: kind, turn_id: turn_id, tool: tool}
    {task, State.put(state, task.ref, entry)}
  end

  defp answer(state, turn_id, id, text) do
    send(state.session, Outcome.tool_result(turn_id, id, {:error, text}))
    state
  end
end
