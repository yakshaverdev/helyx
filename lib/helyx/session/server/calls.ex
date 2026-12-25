defmodule Helyx.Session.Server.Calls do
  @moduledoc false

  alias Helyx.{Message, ModelRef}
  alias Helyx.Session.{Hands, History, Input, Sync, ToolRegistry, Turn}
  alias Helyx.Session.Server.{Asks, Compaction, Events, Feed, Flow, IdleStop, Prepare, Records}
  alias Helyx.Session.Server.{Sources, State, TurnLoop, Wait}

  require Logger

  @spec handle(term(), GenServer.from(), State.t()) ::
          {:reply, term(), State.t()} | {:noreply, State.t()}
  def handle({:until, deadline, request}, {caller, _tag} = from, state) do
    cond do
      System.monotonic_time(:millisecond) >= deadline ->
        # Log only the op name, never the call payload.
        Logger.info("late session call dropped: #{op(request)}")
        {:noreply, state}

      not caller_alive?(caller) ->
        Logger.info("dead caller session call dropped: #{op(request)}")
        {:noreply, state}

      true ->
        handle(request, from, state)
    end
  end

  def handle({op, text, origin, at_most}, _from, %State{} = state)
      when op in [:prompt, :steer, :follow_up] do
    {reply, state} = TurnLoop.admit(op, Message.user(text, origin), at_most, state)
    state = if reply == :ok, do: IdleStop.arm(state), else: state
    {:reply, reply, state}
  end

  def handle({:compact, text}, _from, %State{} = state) do
    {reply, state} = Compaction.admit(text, state)
    {:reply, reply, state}
  end

  def handle({:subscribe, pid, ref, opts}, _from, %State{} = state) do
    {reply, state} = Events.subscribe(state, pid, ref, opts)
    {:reply, reply, state}
  end

  def handle({:ask, kind, call_id, tool, request}, from, %State{} = state),
    do: {:noreply, Asks.ask(state, from, {kind, call_id}, tool, request)}

  def handle({:answer, ask_id, answer}, _from, %State{} = state) do
    {reply, state} = Asks.answer(state, ask_id, answer)
    {:reply, reply, IdleStop.arm(state)}
  end

  def handle({:history, instance_id, _before, _limit}, _from, %State{instance_id: id} = state)
      when instance_id != id,
      do: {:reply, {:error, :instance_changed}, state}

  def handle({:history, _instance_id, before, limit}, _from, %State{} = state),
    do: {:reply, History.page(state.transcript, before, limit), state}

  def handle(
        {:set_model, %ModelRef{} = ref, provider, supported?, native?, effort},
        _from,
        %State{} = state
      ) do
    with :ok <- Input.limit(supported? or state.init.max_output_tokens == nil, ref.provider),
         :ok <- Input.check_tools_support(state.registry.only != nil, native?, ref.provider) do
      state = put_in(state.init.effort, effort)
      {:reply, :ok, TurnLoop.settle(Records.set_model(state, ref, provider))}
    else
      error -> {:reply, error, state}
    end
  end

  def handle({:set_mode, modes}, _from, %State{} = state) do
    state = %{state | init: Map.merge(state.init, modes)}
    state = narrow_active_turn_modes(state)
    {:reply, :ok, TurnLoop.settle(state)}
  end

  def handle({:announce, _groups} = request, from, %State{} = state),
    do: source_call(request, from, state)

  def handle({:put_tools, _group, _value} = request, from, %State{} = state),
    do: source_call(request, from, state)

  def handle({:notice, _text} = request, from, %State{} = state),
    do: source_call(request, from, state)

  def handle({:deferred, version, wait_ms}, from, %State{} = state),
    do: Sources.deferred(state, from, version, wait_ms)

  def handle({:activate, names}, {pid, _tag}, %State{} = state) do
    {activated, state} = Sources.activate(state, call_turn(state, pid), names)
    {:reply, activated, state}
  end

  def handle(:transcript, _from, %State{} = state),
    do: {:reply, Helyx.Summary.kept(state.transcript, state.summary), state}

  def handle(:user_text_context, _from, %State{} = state),
    do: {:reply, {:ok, state.plugins.model_context, state.cwd}, state}

  # Re-arm idle stop on attach so the resuming client gets a full window to subscribe.
  def handle(
        {:attach, opts, requested_tools},
        _from,
        %State{init: %{provider_opts: opts}} = state
      ) do
    case check_attach_tools(state, requested_tools) do
      :ok -> {:reply, :ok, IdleStop.arm(state)}
      error -> {:reply, error, state}
    end
  end

  def handle({:attach, _provider_opts, _requested_tools}, _from, %State{} = state),
    do: {:reply, {:error, :provider_opts_differ}, state}

  def handle(:live, _from, %State{} = state), do: {:reply, Feed.live(state), state}

  def handle({:disable_plugins, disabled}, _from, %State{} = state) do
    {:reply, :ok, disable_plugins(state, disabled)}
  end

  def handle(:refresh_plugins, _from, %State{} = state) do
    {:reply, :ok, refresh_plugins(state)}
  end

  def handle(:abort, from, %State{} = state), do: {:noreply, TurnLoop.abort(state, from)}

  def handle(:stop, from, %State{} = state), do: {:stop, :normal, %{state | stopper: from}}

  defp narrow_active_turn_modes(%State{phase: %{turn: %Turn{} = turn} = phase} = state) do
    strictest = Input.strictest_modes(turn.tool_modes || turn.modes, State.modes(state))
    %{state | phase: %{phase | turn: %{turn | tool_modes: strictest}}}
  end

  defp narrow_active_turn_modes(state), do: state

  defp caller_alive?(pid), do: node(pid) != node() or Process.alive?(pid)

  defp check_attach_tools(_state, nil), do: :ok

  defp check_attach_tools(%State{} = state, requested_tools) when is_list(requested_tools) do
    native? = state.provider in Helyx.Core.native_tool_providers(state.core)

    with :ok <- Input.check_tools_support(true, native?, state.model.provider) do
      if state.registry.only != nil and
           Enum.all?(state.registry.specs, &(&1.name in requested_tools)),
         do: :ok,
         else: {:error, :tools_exceeded}
    end
  end

  defp source_call(request, {pid, _tag}, state) do
    case Sources.call(state, pid, request) do
      {:ok, reply, state} -> {:reply, reply, state}
      :error -> {:reply, :error, state}
    end
  end

  defp call_turn(%State{phase: %{turn: %Helyx.Session.Turn{id: id, askers: askers}}}, pid)
       when is_map_key(askers, pid),
       do: id

  defp call_turn(_state, _pid), do: nil

  defp op(request) when is_atom(request), do: request
  defp op(request), do: elem(request, 0)

  defp disable_plugins(state, disabled) do
    old_version = state.registry.version
    old_specs = state.registry.specs
    old_fixed = state.registry.fixed
    old_memory = state.plugins.memory
    registry = ToolRegistry.disable(state.registry, disabled)
    plugins = State.disable_plugins(state.plugins, disabled)
    sources = Map.reject(state.sources, fn {_pid, plugin} -> MapSet.member?(disabled, plugin) end)

    cancelled_calls =
      if state.hands != nil, do: Hands.disable_plugins(state.hands, disabled), else: []

    plugins_changed? = plugins != state.plugins
    state = %{state | registry: registry, plugins: plugins, sources: sources}
    state = if old_memory != nil and plugins.memory == nil, do: Sync.close(state), else: state
    state = if plugins_changed?, do: stop_prepare(state), else: state
    state = Enum.reduce(cancelled_calls, state, &Asks.call_end(&2, &1))
    state = if registry.version != old_version, do: Sources.wake_waiters(state), else: state

    if registry.specs != old_specs or registry.fixed != old_fixed,
      do: close_idle_provider(state),
      else: state
  end

  defp refresh_plugins(%State{core: core} = state) do
    old_specs = state.registry.specs
    old_fixed = state.registry.fixed
    old_memory = state.plugins.memory
    registry = ToolRegistry.refresh_fixed(state.registry, core)

    if state.hands != nil do
      Hands.sync_plugins(state.hands, ToolRegistry.modules(registry), Helyx.Core.hooks(core))
    end

    plugins = %{
      model_context:
        state.plugins.model_context || List.first(Helyx.Core.plugins(core, Helyx.ModelContext)),
      compaction:
        state.plugins.compaction || List.first(Helyx.Core.plugins(core, Helyx.Compaction)),
      memory: state.plugins.memory || List.first(Helyx.Core.plugins(core, Helyx.Memory))
    }

    state = %{state | registry: registry, plugins: plugins}
    state = if old_memory == nil and plugins.memory != nil, do: Sync.open(state), else: state

    if registry.specs != old_specs or registry.fixed != old_fixed,
      do: close_idle_provider(state),
      else: state
  end

  defp stop_prepare(%State{phase: %{turn: %Turn{prepare: {ref, pid, _messages}}}} = state) do
    Process.exit(pid, :kill)
    Process.demonitor(ref, [:flush])

    receive do
      {^ref, _result} -> :ok
    after
      0 -> :ok
    end

    Prepare.prepared(state, {:error, "the plugin is disabled"})
  end

  defp stop_prepare(state), do: state

  defp close_idle_provider(%State{phase: %Flow.Idle{provider: %Flow.Up{pid: pid} = p}} = state) do
    State.ask(state, pid, :close, :close)
    %{state | phase: %Flow.Waiting{wait: %Wait{}, provider: Flow.dying(p)}}
  end

  defp close_idle_provider(%State{phase: %{provider: p} = phase} = state)
       when is_map(p) and is_map_key(p, :close_on_idle),
       do: %{state | phase: %{phase | provider: %{p | close_on_idle: true}}}

  defp close_idle_provider(state), do: state
end
