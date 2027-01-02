defmodule Helyx.Session.Server.Open do
  @moduledoc false

  alias Helyx.Session.{
    Background,
    Id,
    Input,
    Queue,
    Runs,
    Suspension,
    ToolRegistry,
    Transcript
  }

  alias Helyx.Session.Server.{Flow, IdleStop, Sources, State, Suspended}

  @bg_prefix "helyx-bg-"

  defp background_dir(instance_id) do
    Path.join(System.tmp_dir() || "/tmp", @bg_prefix <> System.pid() <> "-" <> instance_id)
  end

  def start(%State{} = state, tools, open, requested_tools \\ nil, runs \\ 2) do
    start = {state, tools, open, requested_tools, runs}

    case launch(state, tools, open) do
      {:error, {:already_started, pid}} ->
        origin(attach(pid, session(state), start), :attached)

      {:error, :max_children} ->
        origin(attach(Helyx.Session.pid(session(state)), session(state), start), :attached)

      {:started, result} ->
        origin(result, :started)

      error ->
        error
    end
  end

  defp origin({:ok, session}, origin), do: {:ok, session, origin}
  defp origin(error, _origin), do: error

  def load(state, store, {tools, concurrent, sources}, requested_tools) do
    with {:ok, resumed} <- Helyx.Store.load_session(store, state.id, state.cwd) do
      finish_resumed(state, resumed, {tools, concurrent, sources}, requested_tools)
    end
  end

  def fork(state, store, source_id, fork_opts, {tools, concurrent, sources}, effective_only) do
    deadline = System.monotonic_time(:millisecond) + state.deadline_ms.open

    validate_model = fn model ->
      Input.model(state.core, model,
        max_output_tokens: state.init.max_output_tokens,
        tools_restricted?: effective_only != nil
      )
    end

    case Helyx.Store.fork_session_checked(
           store,
           source_id,
           state.id,
           Keyword.put(fork_opts, :deadline, deadline),
           validate_model
         ) do
      {:ok, resumed, {ref, provider}} ->
        {:ok,
         apply_resumed(
           state,
           resumed,
           ref,
           provider,
           {tools, concurrent, sources},
           effective_only
         )}

      {:error, :timeout} ->
        {:error, :open_timeout}

      {:error, _} = error ->
        error
    end
  end

  defp finish_resumed(state, resumed, {tools, concurrent, sources}, requested_tools) do
    effective_only = Input.narrow_tools(resumed.tools, requested_tools)

    with {:ok, {ref, provider}} <-
           Input.model(state.core, resumed.model,
             max_output_tokens: state.init.max_output_tokens,
             tools_restricted?: effective_only != nil
           ) do
      {:ok,
       apply_resumed(state, resumed, ref, provider, {tools, concurrent, sources}, effective_only)}
    end
  end

  defp apply_resumed(state, resumed, ref, provider, {tools, concurrent, sources}, effective_only) do
    {effective_tools, effective_sources} = filter_tools(tools, sources, effective_only)
    registry = ToolRegistry.new(effective_tools, concurrent, effective_sources, effective_only)

    registry =
      if effective_only == nil,
        do: ToolRegistry.restore(registry, resumed.activated, resumed.activated_order),
        else: registry

    suspended_slots = Suspension.suspended_slots(resumed.suspension)

    phase =
      if resumed.suspension do
        %Flow.Suspended{
          suspension: resumed.suspension,
          turn: Suspended.build_turn(state, resumed.suspension)
        }
      else
        state.phase
      end

    %{
      state
      | model: ref,
        provider: provider,
        cwd: resumed.cwd,
        parent: resumed.parent,
        save: {:saving, resumed.handle},
        phase: phase,
        transcript: Transcript.repair(resumed.messages, resumed.tool_executions, suspended_slots),
        summary: resumed.summary,
        resume_ids: resumed.resume_ids,
        compacted: resumed.compacted,
        registry: registry
    }
  end

  defp filter_tools(tools, sources, nil), do: {tools, sources}

  defp filter_tools(tools, _sources, only),
    do: {Enum.filter(tools, fn {_mod, spec} -> spec.name in only end), []}

  def create_spec(_core, nil, _id, _cwd, _model, _parent, _tools), do: nil

  def create_spec(core, _dir, id, cwd, model, parent, tools) do
    store = Helyx.Core.store(core)

    fn state ->
      with {:ok, handle} <-
             Helyx.Store.create_session(store, id, cwd, model, parent, tools: tools),
           do: {:ok, %{state | save: {:saving, handle}}}
    end
  end

  def create(%State{} = state, tools, open) do
    case launch(state, tools, open) do
      {:error, {:already_started, _pid}} -> {:error, {:create_failed, :eexist}}
      {:error, :max_children} -> {:error, :too_many_sessions}
      {:started, result} -> result
      error -> error
    end
  end

  defp launch(state, tools, open) do
    ref = make_ref()

    case start_child(state, tools, {open, self(), ref}) do
      {:ok, pid} -> {:started, await_open(pid, ref, session(state))}
      error -> error
    end
  end

  defp session(%State{id: id, core: core}), do: %Helyx.Session{id: id, core: core}

  defp attach(nil, _session, _start), do: {:error, :too_many_sessions}

  defp attach(pid, session, {state, tools, open, requested_tools, runs}) do
    with :ok <-
           GenServer.call(pid, {:attach, state.init.provider_opts, requested_tools}, :infinity),
         do: {:ok, session}
  catch
    :exit, {{:shutdown, {:open_failed, reason}}, _call} -> {:error, reason}
    :exit, {:killed, _call} -> {:error, :open_timeout}
    :exit, _reason when runs > 1 -> start(state, tools, open, requested_tools, runs - 1)
    :exit, _reason -> {:error, :session_not_found}
  end

  # Monitor before sending :go so open crashes always deliver :DOWN to the caller.
  defp await_open(pid, ref, session) do
    monitor = Process.monitor(pid)
    send(pid, {ref, :go})

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        with :ok <- result, do: {:ok, session}

      {:DOWN, ^monitor, :process, ^pid, :killed} ->
        {:error, :open_timeout}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, reason}
    end
  end

  defp start_child(%State{} = state, {tools, concurrent, sources}, start),
    do: start_child(state, {tools, concurrent, sources, nil, []}, start)

  defp start_child(%State{} = state, {tools, concurrent, sources, only}, start),
    do: start_child(state, {tools, concurrent, sources, only, []}, start)

  defp start_child(%State{core: core} = state, {tools, concurrent, sources, only, exclude}, start) do
    explicit = state.plugins.explicit_model_context

    plugins = %{
      model_context: explicit || List.first(Helyx.Core.plugins(core, Helyx.ModelContext)),
      explicit_model_context: explicit,
      compaction: List.first(Helyx.Core.plugins(core, Helyx.Compaction))
    }

    registry = Helyx.Session.ToolRegistry.new(tools, concurrent, sources, only, exclude)
    session = %{state | plugins: plugins, registry: registry}

    DynamicSupervisor.start_child(
      Helyx.Core.session_supervisor(core),
      {Helyx.Session.Server, {session, start}}
    )
  end

  # Keep init/1 non-blocking so the supervisor never blocks; defer open to handle_continue.
  def init({%State{} = state, {open, caller, ref}}) do
    Process.set_label({Helyx.Session.Server, state.id})

    # Trap exits so linked Task crashes stay messages while supervisor/Registry/external exits stop us.
    Process.flag(:trap_exit, true)
    {:ok, state, {:continue, {open, caller, ref, Process.monitor(caller)}}}
  end

  def handle_continue({open, caller, ref, monitor}, state) do
    receive do
      {^ref, :go} -> run_open(state, open, caller, ref, monitor)
      {:DOWN, ^monitor, :process, _pid, _reason} -> {:stop, :normal, state}
    end
  end

  defp run_open(state, open, caller, ref, monitor) do
    case open_store(state, open) do
      {:ok, state} ->
        receive do
          {:DOWN, ^monitor, :process, _pid, _reason} -> {:stop, :normal, state}
        after
          0 ->
            Process.demonitor(monitor, [:flush])

            state =
              state
              |> Helyx.Session.Server.Calls.refresh_plugins_if_stale()
              |> init_runs()
              |> Sources.start()
              |> Suspended.on_open()

            send(caller, {ref, :ok})
            {:noreply, IdleStop.arm(state)}
        end

      {:error, reason} ->
        send(caller, {ref, {:error, reason}})
        {:stop, {:shutdown, {:open_failed, reason}}, state}
    end
  end

  defp open_store(state, nil), do: {:ok, state}

  defp open_store(state, fun) when is_function(fun, 1) do
    {:ok, tref} = :timer.kill_after(state.deadline_ms.open)
    result = fun.(state)
    :timer.cancel(tref)
    result
  end

  defp init_runs(state) do
    instance_id = Id.new()
    # Scope temp folder to OS pid and instance_id so concurrent Cores never collide.
    background_dir = background_dir(instance_id)

    queue = %Queue{
      ends: %Queue.Ends{items: Background.lost(state.transcript), wake: :off}
    }

    %{
      state
      | runs: %Runs{progress_table: Helyx.Session.Progress.new_table()},
        instance_id: instance_id,
        background_dir: background_dir,
        queue: queue
    }
  end
end
