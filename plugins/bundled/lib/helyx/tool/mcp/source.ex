defmodule Helyx.Tool.MCP.Source do
  @moduledoc false
  # Coordinates MCP server Tasks via `Helyx.Tool.launch/1`; each server Task owns its own port.

  alias Helyx.Tool.MCP.{Config, Server}

  @wait_ms 30_000
  @call_ms 60_000
  @max_restarts 3

  defstruct [:core, :cwd, :wait_ms, servers: %{}, launches: %{}, tasks: %{}]

  def run(%{cwd: cwd} = info) do
    core = Map.get(info, :core)
    {servers, notices} = Config.read(Config.path(core))
    Enum.each(notices, &Helyx.Tool.notice/1)
    {:ok, kept} = Helyx.Tool.announce(Enum.map(servers, & &1.name))
    wait_ms = Helyx.PluginConfig.get(core, :mcp_wait_ms, @wait_ms)
    # Avoid the shared /tmp directory when a session has no working directory.
    state = %__MODULE__{
      core: core,
      cwd: cwd || System.user_home() || File.cwd!(),
      wait_ms: wait_ms
    }

    servers
    |> Enum.filter(&(&1.name in kept))
    |> Enum.reduce(state, fn config, state ->
      server = %{config: config, restarts: 0, waiting: [], handles: []}
      launch(%{state | servers: Map.put(state.servers, config.name, server)}, config.name)
    end)
    |> loop()
  end

  defp launch(state, name) do
    %{config: config} = server = state.servers[name]
    deadline = System.monotonic_time(:millisecond) + state.wait_ms
    source = self()

    opts =
      [wait_ms: state.wait_ms, call_ms: call_ms(state.core)] ++ watchdog_exe(state.core, name)

    ref = Helyx.Tool.launch(fn -> Server.run(config, source, state.cwd, deadline, opts) end)

    server = Map.merge(server, %{ref: ref, pid: nil, status: :starting, handles: []})

    %{
      state
      | servers: Map.put(state.servers, name, server),
        launches: Map.put(state.launches, ref, name)
    }
  end

  defp watchdog_exe(core, name) do
    case Helyx.PluginConfig.get(core, :mcp_watchdog_exe, %{}) do
      %{^name => exe} -> [watchdog_exe: exe]
      _none -> []
    end
  end

  defp loop(state) do
    receive do
      message ->
        case handle(message, state) do
          {:ok, state} -> loop(state)
          :stop -> :ok
        end
    end
  end

  defp handle({ref, {:ok, pid}}, state) when is_map_key(state.launches, ref),
    do: {:ok, started(state, ref, pid)}

  defp handle({ref, {:error, reason}}, state) when is_map_key(state.launches, ref) do
    {name, launches} = Map.pop!(state.launches, ref)
    {:ok, fail(%{state | launches: launches}, name, "the hands refused its start (#{reason})")}
  end

  defp handle({:handles, pid, handles}, state) when is_map_key(state.tasks, pid),
    do: {:ok, update(state, state.tasks[pid], &%{&1 | handles: handles})}

  defp handle({:listed, pid, entries, notices}, state) when is_map_key(state.tasks, pid) do
    name = Map.fetch!(state.tasks, pid)
    Enum.each(notices, &Helyx.Tool.notice/1)

    case state.servers[name] do
      %{status: status} = server when status in [:starting, :ready] ->
        :ok = Helyx.Tool.put_tools(name, {:ok, entries})
        for {caller, ref} <- server.waiting, do: send(caller, {ref, {:ok, pid, server.handles}})
        {:ok, put_in(state.servers[name], %{server | status: :ready, waiting: []})}

      _failed ->
        {:ok, state}
    end
  end

  defp handle({:failed, pid, text}, state) when is_map_key(state.tasks, pid),
    do: {:ok, fail(state, Map.fetch!(state.tasks, pid), text)}

  defp handle({:restart, pid}, state) when is_map_key(state.tasks, pid) do
    name = Map.fetch!(state.tasks, pid)
    server = state.servers[name]

    if server.restarts >= @max_restarts,
      do: {:ok, fail(state, name, "did not answer a call #{@max_restarts + 1} times")},
      else:
        {:ok,
         put_in(state.servers[name], %{
           server
           | status: :restarting,
             restarts: server.restarts + 1
         })}
  end

  # Wait for process-group release before relaunching so two instances never overlap.
  defp handle({ref, :released, outcome}, state) do
    case Enum.find(state.servers, fn {_name, server} -> server[:ref] == ref end) do
      {name, %{status: :restarting}} when outcome == :ok ->
        {:ok, launch(state, name)}

      {name, %{status: :restarting}} ->
        {:ok, fail(state, name, "its process group was not confirmed gone; it may still run")}

      _other ->
        {:ok, state}
    end
  end

  defp handle({:route, {pid, ref}, tool}, state), do: {:ok, route(state, tool, pid, ref)}

  defp handle({:EXIT, pid, _reason}, state) when is_map_key(state.tasks, pid) do
    {name, tasks} = Map.pop!(state.tasks, pid)
    state = %{state | tasks: tasks}

    case state.servers[name] do
      %{status: status} when status in [:failed, :restarting] -> {:ok, state}
      %{pid: ^pid} -> {:ok, fail(state, name, "the server ended")}
      _older -> {:ok, state}
    end
  end

  defp handle({:EXIT, _pid, _reason} = exit, state) do
    if map_size(state.launches) > 0,
      do: handle(exit, answers(state)),
      else: :stop
  end

  # A server Task's message or EXIT can arrive before the launch reply from Hands; resolve open launches first.
  defp handle(message, state) when map_size(state.launches) > 0 do
    case task_pid(message) do
      pid when is_pid(pid) and not is_map_key(state.tasks, pid) -> handle(message, answers(state))
      _other -> {:ok, state}
    end
  end

  defp handle(_message, state), do: {:ok, state}

  defp task_pid({kind, pid, _value}) when kind in [:handles, :failed], do: pid
  defp task_pid({:listed, pid, _entries, _notices}), do: pid
  defp task_pid({:restart, pid}), do: pid
  defp task_pid(_message), do: nil

  defp answers(state) do
    receive do
      {ref, {:ok, pid}} when is_map_key(state.launches, ref) ->
        started(state, ref, pid)

      {ref, {:error, _reason}} = refused when is_map_key(state.launches, ref) ->
        elem(handle(refused, state), 1)
    end
  end

  defp started(state, ref, pid) do
    {name, launches} = Map.pop!(state.launches, ref)
    state = %{state | launches: launches, tasks: Map.put(state.tasks, pid, name)}
    update(state, name, &%{&1 | pid: pid})
  end

  defp fail(state, name, text) do
    server = state.servers[name]
    if server.pid, do: Process.exit(server.pid, :kill)

    for {caller, ref} <- server.waiting,
        do: send(caller, {ref, {:error, "the MCP server #{name} " <> text}})

    :ok = Helyx.Tool.put_tools(name, {:error, text})
    put_in(state.servers[name], %{server | status: :failed, waiting: []})
  end

  defp update(state, name, fun), do: %{state | servers: Map.update!(state.servers, name, fun)}

  defp route(state, tool, caller, ref) do
    [name | _] = String.split(tool, "__", parts: 2)

    case state.servers[name] do
      %{status: :ready, pid: pid, handles: handles} ->
        send(caller, {ref, {:ok, pid, handles}})
        state

      %{status: status} when status in [:starting, :restarting] ->
        waiting = fn waiting ->
          [{caller, ref} | Enum.filter(waiting, &Process.alive?(elem(&1, 0)))]
        end

        update(state, name, &%{&1 | waiting: waiting.(&1.waiting)})

      _other ->
        send(caller, {ref, {:error, "the MCP server #{name} is not running"}})
        state
    end
  end

  # Margin past the call deadline so the server Task's own timeout reply arrives first.
  @answer_ms 5_000

  def call(args) do
    ctx = Helyx.Tool.context()
    %{core: core, tool: tool, source: source} = ctx
    prefer_structured? = Map.get(ctx, :parent_call_id) != nil
    call_ms = call_ms(core)
    deadline = System.monotonic_time(:millisecond) + call_ms

    not_run =
      {:error,
       "timed out after #{div(call_ms, 1000)} s: the MCP server did not start, the call did not run"}

    case ask(source, {:route, tool}, deadline, 0) do
      {:ok, pid, handles} ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: not_run,
          else: send_call(pid, handles, tool, args, deadline, call_ms, prefer_structured?)

      :timeout ->
        not_run

      {:error, _text} = error ->
        error
    end
  end

  defp send_call(pid, handles, tool, args, deadline, call_ms, prefer_structured?) do
    :ok = Helyx.Tool.hold({:mcp_call, handles})

    case ask(pid, {:call, tool, args, deadline, prefer_structured?}, deadline, @answer_ms) do
      :timeout -> {:error, "timed out after #{div(call_ms, 1000)} s; the call may have run"}
      reply -> reply
    end
  end

  defp call_ms(core), do: Helyx.PluginConfig.get(core, :mcp_call_ms, @call_ms)

  defp ask(pid, request, deadline, margin) do
    monitor = Process.monitor(pid)
    ref = make_ref()

    message =
      case request do
        {:route, tool} ->
          {:route, {self(), ref}, tool}

        {:call, tool, args, deadline, prefer_structured?} ->
          {:call, {self(), ref}, tool, args, deadline, prefer_structured?}
      end

    send(pid, message)

    receive do
      {^ref, reply} ->
        Process.demonitor(monitor, [:flush])
        reply

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        {:error, "the MCP server ended during the call"}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) + margin ->
        Process.demonitor(monitor, [:flush])
        :timeout
    end
  end
end
