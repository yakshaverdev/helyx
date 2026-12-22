defmodule Helyx.Session.Server.Steering do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 3, emit: 4]

  alias Helyx.Message
  alias Helyx.Session.{Hands, Id, Limits, Queue, Turn}
  alias Helyx.Session.Server.Flow.{Live, Waiting}
  alias Helyx.Session.Server.{Records, State, TurnInactivity, TurnLoop, Wait}

  @bg_dropped_notice "a background result was dropped because the session limits changed"

  def queue(%State{} = state, key, message, limits \\ nil, grants \\ MapSet.new()) do
    case Queue.push(state.queue, key, message, limits, grants) do
      {:ok, queue} -> {:ok, put(state, {queue, []})}
      {:error, :queue_full} = error -> {error, state}
    end
  end

  def drain(%State{} = state) do
    {texts, queue} = Queue.drain(state.queue)

    {kept, dropped, work_limits, grants, queue} =
      filter(texts, queue, fn -> State.live_env(state) end, true)

    effects = if dropped == [], do: [], else: [{:dropped, dropped}]
    {kept, work_limits, grants, put(state, {queue, effects})}
  end

  def append_steers(%State{phase: %{turn: %Turn{} = turn}} = state) do
    {steers, queue} = Queue.drain_steers(state.queue)

    {steers, dropped, s_limits, s_grants, queue} =
      filter(steers, queue, fn -> State.live_env(state, turn) end, true)

    {ends, queue} = Queue.drain_ends(queue)

    {ends, dropped_ends, e_limits, e_grants, queue} =
      filter(ends, queue, fn -> State.live_env(state, turn) end, true)

    messages = steers ++ ends
    work_limits = narrow_limit(s_limits, e_limits)
    grants = MapSet.union(s_grants, e_grants)
    state = narrow_turn_work(state, work_limits, grants)
    state = Enum.reduce(messages, state, &Records.append_user(&2, &1))
    Enum.each(ends ++ dropped_ends, &taken(state, &1))

    state =
      Enum.reduce(dropped_ends, state, fn _, acc ->
        emit(acc, nil, :notice, %{text: @bg_dropped_notice})
      end)

    effects = if dropped == [], do: [], else: [{:dropped, dropped}]
    {messages, put(state, {queue, effects})}
  end

  def drain_wake_ends(%State{} = state) do
    {ends, queue} = Queue.drain_ends(state.queue)

    {kept, dropped, work_limits, grants, queue} =
      filter(ends, queue, fn -> State.live_env(state) end, false)

    Enum.each(dropped, &taken(state, &1))

    state =
      Enum.reduce(dropped, state, fn _, acc ->
        emit(acc, nil, :notice, %{text: @bg_dropped_notice})
      end)

    {kept != [], work_limits, grants, put(state, {Queue.put_ends(queue, kept), []})}
  end

  defp filter([], queue, _env_fun, _drop_all?), do: {[], [], nil, MapSet.new(), queue}

  defp filter(messages, %Queue{limits: limits, grants: grants} = queue, _env_fun, _drop_all?)
       when map_size(limits) == 0 and map_size(grants) == 0,
       do: {messages, [], nil, MapSet.new(), queue}

  defp filter(messages, queue, env_fun, drop_all?) do
    {kept, dropped} =
      if map_size(queue.limits) == 0 do
        {messages, []}
      else
        env = env_fun.()
        Enum.split_with(messages, &Limits.satisfies?(env, Queue.limit_for(queue, &1)))
      end

    {work_limits, grants} =
      Enum.reduce(kept, {nil, MapSet.new()}, fn msg, {lim_acc, grant_acc} ->
        {narrow_limit(lim_acc, Queue.limit_for(queue, msg)),
         MapSet.union(grant_acc, Queue.grants_for(queue, msg))}
      end)

    to_drop = if drop_all?, do: messages, else: dropped
    {kept, dropped, work_limits, grants, Queue.drop_limits(queue, to_drop)}
  end

  defp narrow_limit(acc, nil), do: acc
  defp narrow_limit(acc, req), do: Limits.narrow(acc, req)

  defp taken(%State{hands: nil}, _message), do: :ok

  defp taken(%State{hands: hands}, %Message{origin: %{kind: :background, id: id}}),
    do: Hands.taken(hands, id)

  def push_end(%State{} = state, message),
    do: send_ends(put(state, {Queue.ended(state.queue, message), []}))

  def started(state, bg_id \\ nil)

  def started(%State{phase: %{turn: %Turn{} = turn}} = state, bg_id) do
    effective = turn.tool_modes || turn.modes
    bg_limits = bg_limits_for(turn.work_limits, turn.grants, effective)
    put(state, {Queue.started(state.queue, bg_id, bg_limits, turn.grants), []})
  end

  def started(
        %State{phase: %Waiting{wait: %Wait{work_limits: lim, grants: grants}}} = state,
        bg_id
      ) do
    bg_limits = bg_limits_for(lim, grants, State.modes(state))
    put(state, {Queue.started(state.queue, bg_id, bg_limits, grants), []})
  end

  def started(%State{} = state, bg_id),
    do: put(state, {Queue.started(state.queue, bg_id), []})

  defp bg_limits_for(nil, grants, modes) do
    if MapSet.size(grants) == 0,
      do: nil,
      else: %Limits{
        permission_mode: modes.permission_mode,
        interaction_mode: modes.interaction_mode
      }
  end

  defp bg_limits_for(work_limits, _grants, modes) do
    Limits.narrow(work_limits, %Limits{
      permission_mode: modes.permission_mode,
      interaction_mode: modes.interaction_mode
    })
  end

  def revoked(%State{} = state, ids), do: put(state, {Queue.revoked(state.queue, ids), []})

  def open(%State{} = state), do: send_ends(put(state, {Queue.open(state.queue), []}))

  # Move end from ends to sent in one put so waiting count stays monotonic.
  def send_ends(%State{phase: %Live{turn: %Turn{compact: nil} = turn}} = state) do
    case Queue.next_end(state.queue) do
      {message, queue} ->
        if Limits.satisfies?(State.live_env(state, turn), Queue.limit_for(queue, message)) do
          sent = send_steer({:end, message}, %{state | queue: queue})
          send_ends(put(state, {sent.queue, []}))
        else
          taken(state, message)

          state
          |> emit(nil, :notice, %{text: @bg_dropped_notice})
          |> put({Queue.drop_limits(queue, [message]), []})
          |> send_ends()
        end

      nil ->
        state
    end
  end

  def send_ends(state), do: state

  # Compaction turns cannot be steered directly; queue steers for the next turn.
  def steer(state, message, limits \\ nil, grants \\ MapSet.new())

  def steer(%State{phase: %{turn: %Turn{compact: compact}}} = state, message, limits, grants)
      when compact != nil,
      do: queue(state, :steers, message, limits, grants)

  def steer(%State{phase: %Live{turn: %Turn{}}} = state, message, limits, grants) do
    if Queue.room?(state.queue) do
      state = %{state | queue: Queue.put_work(state.queue, message, limits, grants)}
      {:ok, send_steer(message, state)}
    else
      {{:error, :queue_full}, state}
    end
  end

  def steer(state, message, limits, grants), do: queue(state, :steers, message, limits, grants)

  def send_local_steers(%State{phase: %{turn: %Turn{} = turn}} = state) do
    {steers, queue} = Queue.drain_steers(state.queue)

    {kept, dropped, _work_limits, _grants, queue} =
      filter(steers, queue, fn -> State.live_env(state, turn) end, false)

    effects = if dropped == [], do: [], else: [{:dropped, dropped}]
    send_ends(Enum.reduce(kept, put(state, {queue, effects}), &send_steer/2))
  end

  defp narrow_turn_work(%State{phase: %{turn: %Turn{} = turn} = phase} = state, limits, grants) do
    turn = %{
      turn
      | work_limits: narrow_limit(turn.work_limits, limits),
        grants: MapSet.union(turn.grants, grants)
    }

    provider =
      case phase.provider do
        %{last_work: _} = p ->
          %{p | last_work: merge_work(p.last_work, {turn.work_limits, turn.grants})}

        other ->
          other
      end

    %{state | phase: %{phase | turn: turn, provider: provider}}
  end

  defp narrow_turn_work(state, _limits, _grants), do: state

  def merge_work(nil, work), do: work

  def merge_work({l1, g1}, {l2, g2}),
    do: {narrow_limit(l1, l2), MapSet.union(g1, g2)}

  defp send_steer(entry, %State{phase: %{turn: turn, provider: %{pid: pid}}} = state) do
    steer_id = Id.new()
    text = Message.text(Queue.plain(entry))
    from = ask(state, pid, {:steer, turn.id, steer_id, text}, :reply)
    TurnInactivity.touch(%{state | queue: Queue.sent(state.queue, from, steer_id, entry)})
  end

  def take(state, steer_id) do
    state = adopt_sent_work(state, Queue.sent_entry(state.queue, steer_id, :id))
    send_ends(put(state, Queue.take(state.queue, steer_id)))
  end

  def answer(state, from, reply) do
    pending = if reply != :rejected, do: Queue.sent_entry(state.queue, from, :from)

    state =
      if pending != nil,
        do: state |> adopt_sent_work(pending) |> TurnInactivity.touch(),
        else: state

    send_ends(put(state, Queue.answer(state.queue, from, reply, open?(state))))
  end

  defp adopt_sent_work(state, nil), do: state

  defp adopt_sent_work(state, msg) do
    narrow_turn_work(
      state,
      Queue.limit_for(state.queue, msg),
      Queue.grants_for(state.queue, msg)
    )
  end

  def abort(state), do: put(state, Queue.abort(state.queue))

  def revoke_grants(state, revoked) do
    {queue, effects, revoked_runs, dropped_end_ids} = Queue.revoke_grants(state.queue, revoked)

    queue =
      if state.hands != nil do
        in_flight =
          case revoked_runs do
            [] -> []
            ids -> elem(Hands.revoke_runs(state.hands, ids), 1)
          end

        Enum.each(dropped_end_ids, &Hands.taken(state.hands, &1))
        Queue.mark_revoked_ends(queue, in_flight)
      else
        queue
      end

    put(state, {queue, effects})
  end

  def continue(state, message, limits \\ nil, grants \\ MapSet.new()),
    do: put(state, {Queue.continue(state.queue, message, limits, grants), []})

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

  defp effect(:abort_revoked, state), do: TurnLoop.abort_revoked(state)
end
