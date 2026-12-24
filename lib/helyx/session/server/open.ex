defmodule Helyx.Session.Server.Open do
  @moduledoc false

  alias Helyx.Session.{
    Background,
    Hands,
    Id,
    Input,
    Killer,
    Limits,
    Queue,
    ToolRegistry,
    Transcript
  }

  alias Helyx.Session.Server.{IdleStop, Sources, State}

  @bg_prefix "helyx-bg-"
  @bg_pattern ~r/\Ahelyx-bg-([1-9]\d*)-[A-Za-z0-9_-]{12}\z/

  @doc false
  def background_dir(instance_id, dir \\ tmp_dir()) do
    Path.join(dir, @bg_prefix <> System.pid() <> "-" <> instance_id)
  end

  # Assumes Cores sharing `dir` run in the same OS PID namespace (host or single
  # container); cross-namespace shared /tmp mounts are not supported.
  @doc false
  def sweep_temp_dirs(dir \\ tmp_dir()) do
    own_pid = System.pid()

    with {:ok, entries} <- File.ls(dir) do
      entries
      |> Enum.flat_map(&stale_entry(&1, dir, own_pid))
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.each(&sweep_pid_group/1)
    end

    :ok
  end

  defp stale_entry(name, dir, own_pid) do
    case Regex.run(@bg_pattern, name) do
      [_, pid] when pid != own_pid -> [{pid, Path.join(dir, name)}]
      _ -> []
    end
  end

  defp sweep_pid_group({pid, paths}) do
    if dead_pid?(pid), do: Enum.each(paths, &remove_dir/1)
  end

  defp tmp_dir, do: System.tmp_dir() || "/tmp"

  defp remove_dir(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> File.rm_rf(path)
      _ -> :ok
    end
  end

  defp dead_pid?(pid) do
    case System.cmd("kill", ["-0", pid], stderr_to_stdout: true, env: [{"LC_ALL", "C"}]) do
      {text, status} when status != 0 -> String.contains?(text, "No such process")
      _ -> false
    end
  rescue
    ErlangError -> false
  end

  def start(%State{} = state, tools, open, attach_limits \\ nil, runs \\ 2) do
    start = {state, tools, open, attach_limits, runs}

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

  def load(state, store, {tools, concurrent, sources}, requested_limits, persist_limits? \\ true) do
    with {:ok, resumed} <- Helyx.Store.load_session(store, state.id, state.cwd),
         effective = Limits.narrow(resumed.limits, requested_limits),
         {:ok, {ref, provider}} <- Input.model(state.core, resumed.model, effective),
         :ok <-
           persist_narrowed_limits(store, state.id, resumed.limits, effective, persist_limits?) do
      {effective_tools, effective_sources} = filter_tools(tools, sources, effective.tools)
      registry = ToolRegistry.new(effective_tools, concurrent, effective_sources, effective.tools)

      registry =
        if effective.tools == nil,
          do: ToolRegistry.restore(registry, resumed.activated),
          else: registry

      init = %{
        state.init
        | permission_mode: effective.permission_mode || :full_access,
          interaction_mode: effective.interaction_mode || :default,
          max_output_tokens: effective.max_output_tokens,
          limits: effective
      }

      {:ok,
       %{
         state
         | model: ref,
           provider: provider,
           parent: resumed.parent,
           init: init,
           save: {:saving, resumed.handle},
           transcript: Transcript.repair(resumed.messages),
           sync: {:replay, resumed.messages},
           summary: resumed.summary,
           resume_ids: resumed.resume_ids,
           compacted: resumed.compacted,
           registry: registry
       }}
    end
  end

  defp persist_narrowed_limits(_store, _id, _saved, _effective, false), do: :ok
  defp persist_narrowed_limits(_store, _id, same, same, true), do: :ok

  defp persist_narrowed_limits(store, id, _saved, effective, true),
    do: Helyx.Store.update_limits(store, id, effective)

  defp filter_tools(tools, sources, nil), do: {tools, sources}

  defp filter_tools(tools, _sources, only),
    do: {Enum.filter(tools, fn {_mod, spec} -> spec.name in only end), []}

  def create_spec(_core, nil, _id, _cwd, _model, _parent, _limits), do: nil

  def create_spec(core, _dir, id, cwd, model, parent, limits) do
    store = Helyx.Core.store(core)

    fn state ->
      with {:ok, handle} <-
             Helyx.Store.create_session(store, id, cwd, model, parent, limits: limits),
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

  defp attach(pid, session, {state, tools, open, attach_limits, runs}) do
    with :ok <- GenServer.call(pid, {:attach, state.init.provider_opts, attach_limits}, :infinity),
         do: {:ok, session}
  catch
    :exit, {{:shutdown, {:open_failed, reason}}, _call} -> {:error, reason}
    :exit, {:killed, _call} -> {:error, :open_timeout}
    :exit, _reason when runs > 1 -> start(state, tools, open, attach_limits, runs - 1)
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
    plugins = %{
      model_context:
        state.plugins.model_context || List.first(Helyx.Core.plugins(core, Helyx.ModelContext)),
      compaction: List.first(Helyx.Core.plugins(core, Helyx.Compaction)),
      memory: List.first(Helyx.Core.plugins(core, Helyx.Memory))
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
    # Trap exits so linked hands crashes arrive as messages and session death kills hands.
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
            state = state |> init_hands() |> Sources.start() |> Helyx.Session.Sync.open()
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
    killer = Killer.arm(state.deadline_ms.open)
    result = fun.(state)
    Killer.cancel(killer)
    result
  end

  defp init_hands(state) do
    disabled = Helyx.Core.disabled_plugins(state.core)
    registry = Helyx.Session.ToolRegistry.disable(state.registry, disabled)
    plugins = State.disable_plugins(state.plugins, disabled)
    state = %{state | registry: registry, plugins: plugins}

    instance_id = Id.new()
    # Scope temp folder to OS pid and instance_id so concurrent Cores never collide
    # and dead VM dirs can be swept safely at Core startup.
    background_dir = background_dir(instance_id)

    {:ok, hands} =
      Hands.start_link(
        core: state.core,
        session_id: state.id,
        cwd: state.cwd,
        background_dir: background_dir,
        session: self(),
        tools: Helyx.Session.ToolRegistry.modules(state.registry),
        hooks: Helyx.Core.hooks(state.core)
      )

    queue = %Queue{
      ends: %Queue.Ends{items: Background.lost(state.transcript), wake: :off}
    }

    %{
      state
      | hands: hands,
        instance_id: instance_id,
        background_dir: background_dir,
        queue: queue
    }
  end
end
