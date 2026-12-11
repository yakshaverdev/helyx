defmodule Helyx.Session.Server.Calls do
  @moduledoc false

  alias Helyx.{Message, ModelRef}
  alias Helyx.Session.{History, Input}
  alias Helyx.Session.Server.{Asks, Compaction, Events, Feed, IdleStop, Records, Sources, State}
  alias Helyx.Session.Server.{TurnLoop, UIBlocks}

  require Logger

  @spec handle(term(), GenServer.from(), State.t()) ::
          {:reply, term(), State.t()} | {:noreply, State.t()}
  def handle({:until, deadline, request}, from, state) do
    if System.monotonic_time(:millisecond) < deadline do
      handle(request, from, state)
    else
      # Log only the op name, never the call payload.
      Logger.info("late session call dropped: #{op(request)}")
      {:noreply, state}
    end
  end

  def handle({op, text, origin, actor}, _from, %State{} = state)
      when op in [:prompt, :steer, :follow_up] do
    {reply, state} = TurnLoop.admit(op, Message.user(text, origin, actor), state)
    {:reply, reply, IdleStop.arm(state)}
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

  def handle({:ui_block, call_id, key, block}, {pid, _tag}, %State{} = state),
    do: UIBlocks.tool_block(state, pid, call_id, key, block)

  def handle({:answer, ask_id, answer, actor}, _from, %State{} = state) do
    {reply, state} = Asks.answer(state, ask_id, answer, actor)
    {:reply, reply, IdleStop.arm(state)}
  end

  def handle({:history, instance_id, _before, _limit}, _from, %State{instance_id: id} = state)
      when instance_id != id,
      do: {:reply, {:error, :instance_changed}, state}

  def handle({:history, _instance_id, before, limit}, _from, %State{} = state),
    do: {:reply, History.page(state.transcript, before, limit), state}

  def handle(
        {:set_model, %ModelRef{} = ref, provider, supported?, effort},
        _from,
        %State{} = state
      ) do
    case Input.limit(supported? or state.init.max_output_tokens == nil, ref.provider) do
      :ok ->
        state = put_in(state.init.effort, effort)
        {:reply, :ok, TurnLoop.settle(Records.set_model(state, ref, provider))}

      error ->
        {:reply, error, state}
    end
  end

  def handle({:set_mode, modes}, _from, %State{} = state),
    do: {:reply, :ok, TurnLoop.settle(%{state | init: Map.merge(state.init, modes)})}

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
  def handle({:attach, opts}, _from, %State{init: %{provider_opts: opts}} = state),
    do: {:reply, :ok, IdleStop.arm(state)}

  def handle({:attach, _provider_opts}, _from, %State{} = state),
    do: {:reply, {:error, :provider_opts_differ}, state}

  def handle(:live, _from, %State{} = state), do: {:reply, Feed.live(state), state}

  def handle(:abort, from, %State{} = state), do: {:noreply, TurnLoop.abort(state, from)}

  def handle(:stop, from, %State{} = state), do: {:stop, :normal, %{state | stopper: from}}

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
end
