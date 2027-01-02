defmodule Helyx.Session.Server.Events do
  @moduledoc false

  alias Helyx.{Event, ModelRef}
  alias Helyx.Session.{History, Queue, Ring, Snapshot, Suspension, Totals, Turn}
  alias Helyx.Session.Server.{Asks, Feed, Flow, IdleStop, State, Wait}

  @credits 16_384
  def credits, do: @credits

  def subscribe(%State{} = state, pid, ref, {tail, after_, answers?, attends?}) do
    {reply, base} =
      case replay(state, after_) do
        {:ok, events} -> {{:replay, events}, elem(after_, 1)}
        :error -> {snapshot(state, tail), state.ring.seq}
      end

    monitor =
      case state.subscribers do
        %{^pid => {monitor, _ref, _acked, _answers?, _attends?}} -> monitor
        _none -> Process.monitor(pid)
      end

    state = put_in(state.subscribers[pid], {monitor, ref, base, answers?, attends?})
    {reply, IdleStop.arm(state)}
  end

  defp replay(%State{instance_id: id, ring: %Ring{seq: seq} = ring}, {id, after_seq})
       when after_seq <= seq,
       do: Ring.since(ring, after_seq)

  defp replay(_state, _after), do: :error

  def ack(%State{subscribers: subscribers, ring: %Ring{seq: seq}} = state, pid, acked)
      when acked <= seq and is_map_key(subscribers, pid) do
    {monitor, ref, base, answers?, attends?} = subscribers[pid]
    put_in(state.subscribers[pid], {monitor, ref, max(base, acked), answers?, attends?})
  end

  def ack(state, _pid, _acked), do: state

  def unsubscribe(%State{} = state, pid) do
    {entry, subscribers} = Map.pop(state.subscribers, pid)
    _ = entry && Process.demonitor(elem(entry, 0), [:flush])
    IdleStop.arm(%{state | subscribers: subscribers})
  end

  def subscriber_down(%State{subscribers: subscribers} = state, pid),
    do: IdleStop.arm(%{state | subscribers: Map.delete(subscribers, pid)})

  def snapshot(%State{} = state, tail) do
    {usage, context} = Totals.of(state.transcript, state.compacted)

    page =
      if tail,
        do: History.cut(state.transcript, tail),
        else: %{messages: state.transcript, older: 0}

    %Snapshot{
      instance_id: state.instance_id,
      seq: state.ring.seq,
      messages: page.messages,
      older: page.older,
      turn: turn(state.phase),
      model: ModelRef.to_string(state.model),
      permission_mode: state.init.permission_mode,
      interaction_mode: state.init.interaction_mode,
      queue: Queue.counts(state.queue),
      persisting: match?({:saving, _}, state.save),
      usage: usage,
      context: context,
      asks: Asks.snapshot(state),
      activated: state.registry.activated
    }
  end

  defp turn(%Flow.Suspended{suspension: susp}), do: Suspension.snapshot_turn(susp)
  defp turn(%{turn: %Turn{} = turn}), do: Turn.snapshot(turn)
  defp turn(%Flow.Waiting{wait: wait}), do: Wait.snapshot_turn(wait)
  defp turn(_phase), do: nil

  # Only queue events may emit outside a turn; anything else crashes to surface bugs.
  def emit(%State{phase: %{turn: %Turn{id: turn_id}}} = state, type, data),
    do: emit(state, turn_id, type, data)

  def emit(%State{} = state, type, data) when type in [:queue_update, :queue_dropped],
    do: emit(state, nil, type, data)

  def emit(state, turn_id, type, data) do
    # Flush feed status transitions before emitting events for the new status.
    state = Feed.sync(state)
    seq = state.ring.seq + 1

    event = %Event{
      type: type,
      session_id: state.id,
      instance_id: state.instance_id,
      turn_id: turn_id,
      seq: seq,
      data: data
    }

    slow = for {pid, entry} <- state.subscribers, deliver(pid, entry, event) == :slow, do: pid

    state = %{
      state
      | ring: Ring.push(state.ring, event),
        subscribers: Map.drop(state.subscribers, slow)
    }

    state = if slow == [], do: state, else: IdleStop.arm(state)

    _ = Feed.event(state.core, event)
    state
  end

  # Evict subscribers past @credits unacked events rather than letting mailboxes grow unbounded.
  defp deliver(pid, {monitor, ref, acked, _answers?, _attends?}, %Event{seq: seq})
       when seq - acked > @credits do
    Process.demonitor(monitor, [:flush])
    send(pid, {:helyx_end, ref, :slow})
    :slow
  end

  defp deliver(pid, _entry, event), do: send(pid, {:helyx_event, event})
end
