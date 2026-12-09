defmodule Helyx.Session.Hands.Sources do
  @moduledoc false

  alias Helyx.Session.Hands
  alias Helyx.Session.Hands.{End, Entry, Release}

  @max_server_tasks 16

  def start(hands, plugin, info), do: GenServer.cast(hands, {:source, {:start, plugin, info}})

  def tools(hands, tools), do: GenServer.cast(hands, {:source, {:tools, tools}})

  def pid(state, plugin) do
    Enum.find_value(state.tasks, fn {_ref, entry} ->
      case entry.kind do
        {:source, ^plugin} -> entry.task.pid
        _kind -> nil
      end
    end)
  end

  def handle({:tools, tools}, state), do: %{state | tools: tools}

  def handle({:start, plugin, info}, state) do
    hands = self()

    {task, state} =
      Hands.spawn_task(state, {:source, plugin}, nil, plugin, body(plugin, info, hands))

    send(state.session, {:source, task.pid, plugin})
    state
  end

  def handle({:launch, ref, source, fun}, state) do
    case plugin(state, source) do
      nil -> state
      plugin -> launch(state, ref, source, plugin, fun)
    end
  end

  # Verify the source pid is still live in case it died before the session updated its tool map.
  def lookup(state, name) do
    case Map.fetch(state.tools, name) do
      {:ok, tool} -> if live?(state, tool), do: {:ok, tool}, else: :error
      :error -> :error
    end
  end

  def names(state), do: for({name, tool} <- state.tools, live?(state, tool), do: name)

  defp live?(state, tool), do: not Helyx.Tool.source?(tool) or pid(state, tool) != nil

  defp plugin(state, source) do
    Enum.find_value(state.tasks, fn
      {_ref, %{kind: {:source, plugin}, task: %{pid: ^source}}} -> plugin
      _other -> nil
    end)
  end

  @spec body(module(), map(), pid()) :: (-> no_return())
  @dialyzer {:nowarn_function, body: 3}
  defp body(plugin, info, hands) do
    fn ->
      Process.put(:helyx_source, plugin)
      Helyx.Session.Ask.await_go()
      Helyx.Reason.task("tool source crashed", fn -> run(plugin, info, hands) end)
    end
  end

  # Trap exits and exit :shutdown (never :normal) so linked server Tasks die with the source;
  # guard kills the source if hands dies without running terminate/2.
  defp run(plugin, info, hands) do
    source = self()
    spawn(fn -> guard(source, hands) end)
    Process.flag(:trap_exit, true)

    try do
      plugin.source(info)
    catch
      :exit, :normal -> :ok
    end

    exit(:shutdown)
  end

  defp guard(source, hands) do
    source_ref = Process.monitor(source)
    hands_ref = Process.monitor(hands)

    receive do
      {:DOWN, ^hands_ref, :process, _pid, _reason} -> Process.exit(source, :kill)
      {:DOWN, ^source_ref, :process, _pid, _reason} -> :ok
    end
  end

  defp launch(state, ref, source, plugin, fun) do
    live =
      Enum.count(state.tasks, fn {_ref, entry} ->
        match?({:server, ^source, _launch}, entry.kind)
      end)

    cond do
      state.unconfirmed != [] ->
        send(source, {ref, {:error, :unconfirmed}})
        state

      live >= @max_server_tasks ->
        send(source, {ref, {:error, :too_many_tasks}})
        state

      true ->
        {task, state} =
          Hands.spawn_task(state, {:server, source, ref}, nil, plugin, fn ->
            serve(source, fun)
          end)

        send(source, {ref, {:ok, task.pid}})
        state
    end
  end

  # Link before running fun so a dead or dying source terminates the server Task immediately.
  defp serve(source, fun) do
    Helyx.Reason.task("tool source server crashed", fn ->
      Process.link(source)
      fun.()
    end)
  end

  def deliver(state, ref) do
    %Entry{task: task, kind: kind} = Map.fetch!(state.tasks, ref)
    {left, state} = End.finish(state, [ref], :deliver, state.release_ms, false)
    Release.error(left)
    ended(kind, task.pid, left, state)
  end

  defp ended({:source, _plugin}, pid, _left, state) do
    send(state.session, {:source_down, pid})
    state
  end

  defp ended({:server, source, ref}, _pid, left, state) do
    send(source, {ref, :released, if(left == %{}, do: :ok, else: :unconfirmed)})
    state
  end
end
