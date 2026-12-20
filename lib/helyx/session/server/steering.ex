defmodule Helyx.Session.Server.Steering do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 3, emit: 4]

  alias Helyx.Message
  alias Helyx.Session.{Hands, Id, Queue, Turn}
  alias Helyx.Session.Server.Flow.Live
  alias Helyx.Session.Server.{Records, State, TurnInactivity}

  def queue(%State{} = state, key, message) do
    case Queue.push(state.queue, key, message) do
      {:ok, queue} -> {:ok, put(state, {queue, []})}
      {:error, :queue_full} = error -> {error, state}
    end
  end

  def drain(%State{} = state) do
    {texts, queue} = Queue.drain(state.queue)
    {texts, put(state, {queue, []})}
  end

  def append_steers(%State{} = state) do
    {steers, queue} = Queue.drain_steers(state.queue)
    {ends, queue} = Queue.drain_ends(queue)
    messages = steers ++ ends
    state = Enum.reduce(messages, state, &Records.append_user(&2, &1))
    Enum.each(ends, &taken(state, &1))
    {messages, put(state, {queue, []})}
  end

  defp taken(%State{hands: hands}, %Message{origin: %{kind: :background, id: id}}),
    do: Hands.taken(hands, id)

  def push_end(%State{} = state, message),
    do: send_ends(put(state, {Queue.ended(state.queue, message), []}))

  def started(%State{} = state), do: put(state, {Queue.started(state.queue), []})

  def revoked(%State{} = state, ids), do: put(state, {Queue.revoked(state.queue, ids), []})

  def open(%State{} = state), do: send_ends(put(state, {Queue.open(state.queue), []}))

  # Move end from ends to sent in one put so waiting count stays monotonic.
  def send_ends(%State{phase: %Live{turn: %Turn{compact: nil}}} = state) do
    case Queue.next_end(state.queue) do
      {message, queue} ->
        sent = send_steer({:end, message}, %{state | queue: queue})
        send_ends(put(state, {sent.queue, []}))

      nil ->
        state
    end
  end

  def send_ends(state), do: state

  # Compaction turns cannot be steered directly; queue steers for the next turn.
  def steer(%State{phase: %{turn: %Turn{compact: compact}}} = state, message) when compact != nil,
    do: queue(state, :steers, message)

  def steer(%State{phase: %Live{turn: %Turn{}}} = state, message) do
    if Queue.room?(state.queue),
      do: {:ok, send_steer(message, state)},
      else: {{:error, :queue_full}, state}
  end

  def steer(state, message), do: queue(state, :steers, message)

  def send_local_steers(%State{} = state) do
    {steers, queue} = Queue.drain_steers(state.queue)
    send_ends(Enum.reduce(steers, put(state, {queue, []}), &send_steer/2))
  end

  defp send_steer(entry, %State{phase: %{turn: turn, provider: %{pid: pid}}} = state) do
    steer_id = Id.new()
    text = Message.text(Queue.plain(entry))
    from = ask(state, pid, {:steer, turn.id, steer_id, text}, :reply)
    TurnInactivity.touch(%{state | queue: Queue.sent(state.queue, from, steer_id, entry)})
  end

  def take(state, steer_id), do: send_ends(put(state, Queue.take(state.queue, steer_id)))

  def answer(state, from, reply) do
    accepted? =
      reply == :ok and
        Enum.any?(state.queue.sent, &(&1.from == from and &1.status == :pending))

    state = if accepted?, do: TurnInactivity.touch(state), else: state
    send_ends(put(state, Queue.answer(state.queue, from, reply, open?(state))))
  end

  def abort(state), do: put(state, Queue.abort(state.queue))

  def continue(state, message), do: put(state, {Queue.continue(state.queue, message), []})
  def count(state, users), do: put(state, {Queue.count(state.queue, users), []})

  def end_turn(state, turn_id, normal?),
    do: put(state, Queue.end_turn(state.queue, turn_id, normal?))

  def provider_down(state), do: put(state, Queue.provider_down(state.queue, open?(state)))

  defp open?(%State{phase: phase}), do: match?(%{turn: %Turn{compact: nil}}, phase)

  defp put(%State{queue: old} = state, {queue, effects}) do
    state = Enum.reduce(effects, %{state | queue: queue}, &effect/2)
    counts = Queue.counts(queue)
    if counts == Queue.counts(old), do: state, else: emit(state, :queue_update, counts)
  end

  defp effect({:take, {:end, message}}, state) do
    taken(state, message)
    Records.take_steer(state, message)
  end

  defp effect({:take, message}, state), do: Records.take_steer(state, message)

  defp effect({:notice, turn_id, message}, state),
    do: emit(state, turn_id, :steer_unconfirmed, %{message: message})

  defp effect({:dropped, messages}, state),
    do: emit(state, :queue_dropped, %{messages: messages})
end
