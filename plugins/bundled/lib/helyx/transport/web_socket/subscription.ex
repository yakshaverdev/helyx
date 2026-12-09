defmodule Helyx.Transport.WebSocket.Subscription do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Authorize, Outbound, Wire}

  def start_link(out, sub, req_id, session, opts, access),
    do: spawn_link(fn -> start(out, sub, req_id, session, opts, access) end)

  defp start(out, sub, req_id, session, opts, nil), do: init(out, sub, req_id, session, opts)

  defp start(out, sub, req_id, _session, _opts, {authority, core, params}) do
    case Authorize.subscribe(authority, core, params) do
      {:ok, session, opts} -> init(out, sub, req_id, session, opts)
      answer -> Authorize.answer(out, req_id, "subscribe", answer)
    end
  end

  defp init(out, sub, req_id, session, opts) do
    Outbound.slot(out)
    state = %{out: out, sub: sub, session: session}

    case Helyx.Session.subscribe(session, opts) do
      {:ok, %Helyx.Session.Snapshot{} = snapshot, ref} ->
        Outbound.reply(out, req_id, {:ok, %{"sub" => sub, "snapshot" => Wire.snapshot(snapshot)}})

        loop(Map.merge(state, %{ref: ref, seq: snapshot.seq, acked: snapshot.seq}))

      {:ok, {:replay, events}, ref} ->
        Outbound.reply(
          out,
          req_id,
          {:ok, %{"sub" => sub, "replay" => Enum.map(events, &Wire.event/1)}}
        )

        base = elem(opts[:after], 1)
        seq = if events == [], do: base, else: List.last(events).seq
        loop(Map.merge(state, %{ref: ref, seq: seq, acked: base}))

      {:error, :session_not_found} ->
        Outbound.reply(out, req_id, Outbound.error("session_not_found"))

      {:error, _limit_or_after} ->
        Outbound.reply(out, req_id, Outbound.error("bad_params"))
    end
  catch
    :exit, {:timeout, _call} -> Outbound.reply(out, req_id, Outbound.error("timeout"))
  end

  defp loop(%{ref: ref} = state) do
    receive do
      {:helyx_event, %Helyx.Event{} = event} ->
        frame = %{"type" => "event", "sub" => state.sub, "event" => Wire.event(event)}
        if Outbound.add(state.out, frame) == :ok, do: loop(%{state | seq: event.seq})

      {:ack, seq} when seq > state.seq ->
        Outbound.close(state.out, 4400)

      # Only forward acks above the credit base to the session.
      {:ack, seq} ->
        if seq > state.acked, do: Helyx.Session.ack(state.session, seq)
        Outbound.acked(state.out)
        loop(%{state | acked: max(seq, state.acked)})

      {:unsubscribe, req_id} ->
        Outbound.reply(state.out, req_id, {:ok, %{}})

      {:helyx_end, ^ref, :slow} ->
        Outbound.close(state.out, 4408)

      {:DOWN, ^ref, :process, _pid, reason} ->
        reason = Atom.to_string(Helyx.Session.end_reason(reason))

        Outbound.add(state.out, %{"type" => "session_end", "sub" => state.sub, "reason" => reason})
    end
  end
end
