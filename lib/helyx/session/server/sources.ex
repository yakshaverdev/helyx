defmodule Helyx.Session.Server.Sources do
  @moduledoc false

  alias Helyx.Session.{Runs, ToolRegistry}
  alias Helyx.Session.Server.{Events, Records, State, Suspended}

  def start(%State{} = state) do
    info = %{core: state.core, session_id: state.id, cwd: state.cwd}

    Enum.reduce(state.registry.sources, state, fn plugin, state ->
      {pid, state} = Runs.start_source(state, plugin, info)
      %{state | sources: Map.put(state.sources, pid, plugin)}
    end)
  end

  def down(%State{} = state, pid) do
    case Map.pop(state.sources, pid) do
      {nil, _sources} ->
        state

      {plugin, sources} ->
        {registry, notices} = ToolRegistry.remove(state.registry, plugin)

        %{state | sources: sources}
        |> sync(registry, notices)
        |> Suspended.sources_updated()
    end
  end

  def call(%State{} = state, pid, request) do
    with {:ok, plugin} <- Map.fetch(state.sources, pid),
         {:ok, registry, notices, reply} <- apply_call(state.registry, plugin, request) do
      {:ok, reply, state |> sync(registry, notices) |> Suspended.sources_updated()}
    end
  end

  defp apply_call(registry, plugin, {:announce, groups}),
    do: ToolRegistry.announce(registry, plugin, groups)

  defp apply_call(registry, plugin, {:put_tools, group, value}),
    do: ToolRegistry.put(registry, plugin, group, value)

  defp apply_call(registry, _plugin, {:notice, text}), do: ToolRegistry.notice(registry, text)

  @max_waiters 32

  def deferred(%State{registry: registry} = state, from, version, wait_ms) do
    waiters = live(registry.waiters)
    state = %{state | registry: %{registry | waiters: waiters}}

    if version == nil or registry.version > version or wait_ms == 0 or
         map_size(waiters) >= @max_waiters do
      {:reply, view(state), state}
    else
      ref = make_ref()
      timer = :erlang.start_timer(wait_ms, self(), {:deferred, ref})
      waiters = Map.put(waiters, ref, {from, timer})
      {:noreply, %{state | registry: %{state.registry | waiters: waiters}}}
    end
  end

  defp live(waiters) do
    {live, dead} =
      Map.split_with(waiters, fn {_ref, {{pid, _tag}, _timer}} -> Process.alive?(pid) end)

    Enum.each(dead, fn {_ref, {_from, timer}} -> :erlang.cancel_timer(timer) end)
    live
  end

  def timeout(%State{registry: registry} = state, ref) do
    case Map.pop(registry.waiters, ref) do
      {nil, _waiters} ->
        state

      {{from, _timer}, waiters} ->
        GenServer.reply(from, view(state))
        %{state | registry: %{registry | waiters: waiters}}
    end
  end

  def activate(%State{} = state, turn_id, names) do
    state = sync(state, ToolRegistry.activate(state.registry, names), [], turn_id)
    {state.registry.activated, state}
  end

  def catalog(%State{} = state) do
    pending =
      for {_pid, plugin} <- state.sources,
          not is_map_key(state.registry.announced, plugin),
          do: inspect(plugin)

    ToolRegistry.catalog(state.registry, Enum.sort(pending))
  end

  defp view(state) do
    pending =
      for {_pid, plugin} <- state.sources,
          not is_map_key(state.registry.announced, plugin),
          do: inspect(plugin)

    ToolRegistry.view(state.registry, Enum.sort(pending))
  end

  defp sync(state, registry, notices, turn_id \\ nil) do
    old = state.registry
    state = %{state | registry: registry}

    state =
      if registry.activated != old.activated,
        do: Records.tools_change(state, turn_id, registry.activated),
        else: state

    state = if registry.version != old.version, do: wake(state), else: state
    Enum.reduce(notices, state, &Events.emit(&2, nil, :notice, %{text: &1}))
  end

  defp wake(%State{registry: %{waiters: waiters}} = state) when map_size(waiters) == 0,
    do: state

  defp wake(%State{registry: registry} = state) do
    answer = view(state)

    for {_ref, {from, timer}} <- registry.waiters do
      :erlang.cancel_timer(timer)
      GenServer.reply(from, answer)
    end

    %{state | registry: %{registry | waiters: %{}}}
  end
end
