defmodule Helyx.Session.Server.Steering do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 3, emit: 4]

  alias Helyx.Message
  alias Helyx.Session.{Id, Input, Queue, Runs, Turn}
  alias Helyx.Session.Server.Flow
  alias Helyx.Session.Server.Flow.Live
  alias Helyx.Session.Server.{Records, State, TurnInactivity}

  require Flow

  def queue(%State{} = state, key, message, at_most \\ nil) do
    case Queue.push(state.queue, key, message, at_most) do
      {:ok, queue} -> {:ok, put(state, {queue, []})}
      {:error, :queue_full} = error -> {error, state}
    end
  end

  def drain(%State{} = state) do
    {texts, queue} = Queue.drain(state.queue)

    {kept, dropped, queue} =
      filter(texts, queue, fn cap -> Input.modes_at_most?(State.modes(state), cap) end, true)

    effects = if dropped == [], do: [], else: [{:dropped, dropped}]
    {kept, put(state, {queue, effects})}
  end

  def append_steers(%State{phase: %{turn: %Turn{} = turn}} = state) do
    {steers, queue} = Queue.drain_steers(state.queue)

    {steers, dropped, queue} =
      filter(steers, queue, &steer_allowed?(state, turn, &1), true)

    {ends, queue} = Queue.drain_ends(queue)
    messages = steers ++ ends
    state = Enum.reduce(messages, state, &Records.append_user(&2, &1))
    state = Enum.reduce(ends, state, &taken(&2, &1))
    effects = if dropped == [], do: [], else: [{:dropped, dropped}]
    {messages, put(state, {queue, effects})}
  end

  defp filter([], queue, _check, _drop_all?), do: {[], [], queue}

  defp filter(messages, %Queue{at_most: map} = queue, _check, _drop_all?)
       when map_size(map) == 0,
       do: {messages, [], queue}

  defp filter(messages, queue, check, drop_all?) do
    {kept, dropped} =
      Enum.split_with(messages, fn msg ->
        case Queue.at_most_for(queue, msg) do
          nil -> true
          cap -> check.(cap)
        end
      end)

    to_drop = if drop_all?, do: messages, else: dropped
    {kept, dropped, Queue.drop_at_most(queue, to_drop)}
  end

  defp steer_allowed?(state, turn, cap),
    do: Input.modes_at_most?(State.modes(state), cap) and Input.modes_at_most?(turn.modes, cap)

  defp taken(%State{runs: nil} = state, _message), do: state

  defp taken(%State{} = state, %Message{origin: %{kind: :background, id: id}}),
    do: Runs.taken(state, id)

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
  def steer(state, message, at_most \\ nil)

  def steer(%State{phase: %{turn: %Turn{compact: compact}}} = state, message, at_most)
      when compact != nil,
      do: queue(state, :steers, message, at_most)

  def steer(%State{phase: %Live{turn: %Turn{}}} = state, message, at_most) do
    if Queue.room?(state.queue) do
      state = %{state | queue: Queue.put_at_most(state.queue, message, at_most)}
      {:ok, send_steer(message, state)}
    else
      {{:error, :queue_full}, state}
    end
  end

  def steer(state, message, at_most), do: queue(state, :steers, message, at_most)

  def send_local_steers(%State{phase: %{turn: %Turn{} = turn}} = state) do
    {steers, queue} = Queue.drain_steers(state.queue)
    {kept, dropped, queue} = filter(steers, queue, &steer_allowed?(state, turn, &1), false)
    effects = if dropped == [], do: [], else: [{:dropped, dropped}]
    send_ends(Enum.reduce(kept, put(state, {queue, effects}), &send_steer/2))
  end

  defp send_steer(entry, %State{phase: %{turn: turn, provider: %{pid: pid}}} = state) do
    steer_id = Id.new()
    text = Message.render_text(Queue.plain(entry))
    from = ask(state, pid, {:steer, turn.id, steer_id, text}, :reply)
    TurnInactivity.touch(%{state | queue: Queue.sent(state.queue, from, steer_id, entry)})
  end

  def take(state, steer_id), do: send_ends(put(state, Queue.take(state.queue, steer_id)))

  def answer(state, from, reply) do
    state = if reply != :rejected, do: TurnInactivity.touch(state), else: state
    send_ends(put(state, Queue.answer(state.queue, from, reply, open?(state))))
  end

  def abort(state), do: put(state, Queue.abort(state.queue))

  def continue(state, message), do: put(state, {Queue.continue(state.queue, message), []})

  def count(state, users), do: put(state, {Queue.count(state.queue, users), []})

  def end_turn(state, turn_id, normal?),
    do: put(state, Queue.end_turn(state.queue, turn_id, normal?))

  def provider_down(state), do: put(state, Queue.provider_down(state.queue, open?(state)))

  def suspend(state), do: put(state, Queue.suspend(state.queue))

  defp open?(%State{phase: phase}),
    do: Flow.is_turn(phase) and match?(%{turn: %Turn{compact: nil}}, phase)

  defp put(%State{queue: old} = state, {queue, effects}) do
    state = Enum.reduce(effects, %{state | queue: queue}, &effect/2)
    counts = Queue.counts(queue)
    if counts == Queue.counts(old), do: state, else: emit(state, :queue_update, counts)
  end

  defp effect({:take, {:end, message}}, state),
    do: state |> taken(message) |> Records.take_steer(message)

  defp effect({:take, message}, state), do: Records.take_steer(state, message)

  defp effect({:notice, turn_id, message}, state),
    do: emit(state, turn_id, :steer_unconfirmed, %{message: message})

  defp effect({:dropped, messages}, state),
    do: emit(state, :queue_dropped, %{messages: messages})
end
