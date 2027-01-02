defmodule Helyx.Session.Server.Calls do
  @moduledoc false

  alias Helyx.{Message, ModelRef}
  alias Helyx.Session.{History, Input, Runs, ToolRegistry, Turn}
  alias Helyx.Session.Server.{Asks, Compaction, Events, Feed, Flow, IdleStop, Records}
  alias Helyx.Session.Server.{Sources, State, Suspended, TurnLoop}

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
    state = refresh_plugins_if_stale(state)
    {reply, state} = TurnLoop.admit(op, Message.user(text, origin), at_most, state)
    state = if reply == :ok, do: IdleStop.arm(state), else: state
    {:reply, reply, state}
  end

  def handle({:compact, text}, _from, %State{} = state) do
    state = refresh_plugins_if_stale(state)
    {reply, state} = Compaction.admit(text, state)
    {:reply, reply, state}
  end

  def handle({:subscribe, pid, ref, opts}, _from, %State{} = state) do
    {reply, state} = Events.subscribe(state, pid, ref, opts)
    {:reply, reply, state}
  end

  def handle({:ask, kind, call_id, tool, request}, from, %State{} = state),
    do: {:noreply, Asks.ask(state, from, {kind, call_id}, nil, tool, request)}

  def handle({:ask, kind, call_id, parent_call_id, tool, request}, from, %State{} = state),
    do: {:noreply, Asks.ask(state, from, {kind, call_id}, parent_call_id, tool, request)}

  def handle({:answer, ask_id, answer}, _from, %State{} = state) do
    {reply, state} = Asks.answer(state, ask_id, answer)
    {:reply, reply, IdleStop.arm(state)}
  end

  def handle({:deliver_result, token, result}, _from, %State{} = state) do
    {reply, state} = Suspended.deliver_result(state, token, result)
    {:reply, reply, IdleStop.arm(state)}
  end

  def handle({:suspension_executing, call_id}, {pid, _tag}, %State{} = state) do
    {reply, state} = Suspended.mark_executing(state, call_id, pid)
    {:reply, reply, state}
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

  def handle(
        {:set_mode, _modes},
        _from,
        %State{phase: %Flow.Waiting{wait: %{suspended: %Flow.Suspended{}}}} = state
      ),
      do: {:reply, {:error, :stopping}, state}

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

  def handle(:tool_catalog, _from, %State{} = state),
    do: {:reply, Sources.catalog(state), state}

  def handle({:deferred, version, wait_ms}, from, %State{} = state),
    do: Sources.deferred(state, from, version, wait_ms)

  def handle({:activate, names}, {pid, _tag}, %State{} = state) do
    {activated, state} = Sources.activate(state, call_turn(state, pid), names)
    {:reply, activated, state}
  end

  def handle({:hold, handle}, {pid, _tag}, %State{} = state) do
    {reply, state} = Runs.hold(state, pid, handle)
    {:reply, reply, state}
  end

  def handle({:unhold, handles}, {pid, _tag}, %State{} = state),
    do: {:reply, :ok, Runs.unhold(state, pid, handles)}

  def handle(:background, {pid, _tag}, %State{} = state) do
    {reply, state} = Runs.background(state, pid)
    {:reply, reply, state}
  end

  def handle({:started, result}, {pid, _tag}, %State{} = state) do
    {reply, state} = Runs.started(state, pid, result)
    {:reply, reply, state}
  end

  def handle({:hook, request}, {pid, _tag} = from, %State{} = state),
    do: {:noreply, Runs.start_hook(state, from, pid, request)}

  def handle(:transcript, _from, %State{} = state),
    do: {:reply, Helyx.Summary.kept(state.transcript, state.summary), state}

  def handle(:user_text_context, _from, %State{} = state) do
    {state, snap} = sync_plugins(state)
    mc = state.plugins.model_context
    product? = mc != nil and snap.product_enabled and mc in snap.product_plugins
    {:reply, {:ok, mc, state.cwd, snap.generation, product?}, state}
  end

  # Re-arm idle stop on attach so the resuming client gets a full window to subscribe.
  def handle(
        {:attach, opts, requested_tools},
        _from,
        %State{init: %{provider_opts: opts}} = state
      ) do
    state = refresh_plugins_if_stale(state)

    case check_attach_tools(state, requested_tools) do
      :ok -> {:reply, :ok, IdleStop.arm(state)}
      error -> {:reply, error, state}
    end
  end

  def handle({:attach, _provider_opts, _requested_tools}, _from, %State{} = state),
    do: {:reply, {:error, :provider_opts_differ}, state}

  def handle(:live, _from, %State{} = state), do: {:reply, Feed.live(state), state}

  def handle(:active_modules, _from, %State{runs: runs} = state),
    do: {:reply, Runs.active_modules(runs), state}

  def handle(:abort, from, %State{} = state), do: {:noreply, TurnLoop.abort(state, from)}

  def handle(:prepare_stop, from, %State{phase: %Flow.Suspended{}} = state),
    do: {:noreply, Suspended.prepare_stop(state, from)}

  def handle(:prepare_stop, from, %State{} = state),
    do: {:noreply, TurnLoop.prepare_stop(state, from)}

  def handle(:stop, from, %State{} = state), do: {:stop, :normal, %{state | stopper: from}}

  defp narrow_active_turn_modes(%State{phase: %Flow.Suspended{}} = state),
    do: Suspended.narrow_modes(state)

  defp narrow_active_turn_modes(%State{phase: %{turn: %Turn{} = turn} = phase} = state) do
    strictest = Input.strictest_modes(turn.tool_modes || turn.modes, State.modes(state))
    state = %{state | phase: %{phase | turn: %{turn | tool_modes: strictest}}}
    if turn.parked != [], do: Suspended.persist_live_modes(state), else: state
  end

  defp narrow_active_turn_modes(state), do: state

  defp caller_alive?(pid), do: node(pid) != node() or Process.alive?(pid)

  defp check_attach_tools(_state, nil), do: :ok

  defp check_attach_tools(%State{} = state, requested_tools) when is_list(requested_tools) do
    native? = state.provider in Helyx.Core.native_tool_providers(state.core)

    with :ok <- Input.check_tools_support(true, native?, state.model.provider) do
      if state.registry.only != nil and
           Enum.all?(state.registry.only, &(&1 in requested_tools)) and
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

  defp call_turn(%State{phase: %{turn: %Turn{id: id}}, runs: runs}, pid) do
    if Runs.turn_task?(runs, id, pid), do: id
  end

  defp call_turn(_state, _pid), do: nil

  @doc false
  def refresh_plugins_if_stale(%State{} = state), do: elem(sync_plugins(state), 0)

  @doc false
  def sync_plugins(%State{core: core, plugin_generation: gen} = state) do
    snapshot = Helyx.Core.PluginState.snapshot!(core)

    if snapshot.generation != gen,
      do: {apply_plugin_snapshot(state, snapshot), snapshot},
      else: {state, snapshot}
  end

  @doc false
  def refresh_plugins(%State{core: core} = state) do
    apply_plugin_snapshot(state, Helyx.Core.PluginState.snapshot!(core))
  end

  defp apply_plugin_snapshot(
         %State{core: core, plugins: plugins, registry: registry} = state,
         snapshot
       ) do
    contexts = Map.get(snapshot.plugins, Helyx.ModelContext, [])
    explicit = plugins.explicit_model_context

    model_context =
      if explicit && explicit in contexts, do: explicit, else: List.first(contexts)

    compaction = List.first(Map.get(snapshot.plugins, Helyx.Compaction, []))
    next_plugins = %{plugins | model_context: model_context, compaction: compaction}
    next_registry = refresh_registry(registry, snapshot, core)

    %{
      state
      | plugins: next_plugins,
        plugin_generation: snapshot.generation,
        registry: next_registry
    }
  end

  defp refresh_registry(registry, %{fixed_tools: tools, fixed_concurrent: concurrent}, _core)
       when is_list(tools) and not is_nil(concurrent) do
    filtered = filter_fixed_tools(tools, registry.only, registry.exclude)
    ToolRegistry.refresh_fixed(registry, filtered, concurrent)
  end

  defp refresh_registry(registry, _snapshot, core) do
    case Helyx.Tool.specs(core, registry.only) do
      {:ok, tools} ->
        filtered = filter_fixed_tools(tools, nil, registry.exclude)
        ToolRegistry.refresh_fixed(registry, filtered, Helyx.Tool.concurrent(filtered))

      {:error, _reason} ->
        registry
    end
  end

  defp filter_fixed_tools(tools, only, exclude) do
    Enum.filter(tools, fn {_mod, spec} ->
      (is_nil(only) or spec.name in only) and spec.name not in exclude
    end)
  end

  defp op(request) when is_atom(request), do: request
  defp op(request), do: elem(request, 0)
end
