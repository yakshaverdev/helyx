defmodule Helyx.Transport.WebSocketSubscribeTest do
  # The conformance client on subscriptions: join during streaming, page
  # boundaries, reconnect, a slow consumer, and session death.
  use ExUnit.Case, async: true

  alias Helyx.Test.{Events, Gate, Gated}
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Frame, Outbound, Subscription}

  defmodule Burst do
    @moduledoc false
    use Helyx.Provider.Loop
    @impl true
    def id, do: "burst"
    # More deltas than a subscription's credits.
    @impl true
    def stream(_model, _context, opts), do: {:ok, Helyx.Test.Burst.stream(17_000, opts)}
  end

  defmodule Paced do
    @moduledoc false
    use Helyx.Provider.Loop
    @impl true
    def id, do: "paced"
    # Model is delta count; 1 ms pause every 5 so the stream runs while a client acts.
    @impl true
    def stream(count, _context, _opts) do
      deltas =
        Stream.map(1..String.to_integer(count), fn n ->
          if rem(n, 5) == 0, do: Process.sleep(1)
          {:text_delta, "x"}
        end)

      {:ok, Stream.concat(deltas, [{:done, %{stop_reason: :end_turn, usage: nil}}])}
    end
  end

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Gated.Loop, Gate, Burst, Paced]})
    port = WebSocket.port(start_supervised!({WebSocket, core: core, port: 0}))
    socket = Client.open(port)
    %{core: core, port: port, socket: socket, session: start(socket, "gated/#{Gate.open()}")}
  end

  defp ok!(sock, op, params) do
    assert %{"ok" => true, "result" => res} = Client.request(sock, "r", op, params)
    res
  end

  defp err!(sock, op, params, code) do
    assert %{"ok" => false, "error" => %{"code" => ^code}} =
             Client.request(sock, "r", op, params)
  end

  defp start(sock, m), do: ok!(sock, "start", %{"cwd" => File.cwd!(), "model" => m})["session"]
  defp prompt(sock, s, text \\ "go"), do: ok!(sock, "prompt", %{"session" => s, "text" => text})
  defp subscribe(sock, s, p \\ %{}), do: ok!(sock, "subscribe", Map.put(p, "session", s))
  defp after_(inst, seq), do: %{"after" => %{"instance_id" => inst, "seq" => seq}}
  defp session_pid(core, s), do: Helyx.Session.pid(%Helyx.Session{id: s, core: core})
  defp monitors(pid), do: length(elem(Process.info(pid, :monitored_by), 1))
  defp turn_end?(event), do: event["type"] == "turn_end"

  defp open_sub(port, s, p \\ %{}) do
    sock = Client.open(port)
    {sock, subscribe(sock, s, p)}
  end

  defp ack(sock, sub, seq),
    do: Client.send_frame(sock, %{"type" => "ack", "sub" => sub, "seq" => seq})

  defp assert_session_end(sock, sub, reason) do
    assert {:frame, %{"type" => "session_end", "sub" => ^sub, "reason" => ^reason}} =
             Client.recv(sock)
  end

  defp contiguous?(evs, seq),
    do: Enum.map(evs, & &1["seq"]) == Enum.to_list((seq + 1)..(seq + length(evs)))

  # Event frames of `sub` until `stop?.(ev)` holds, or until `session_end` when `stop? == :end`.
  defp events(sock, sub, stop?, acc \\ []) do
    case Client.recv(sock) do
      {:frame, %{"type" => "session_end", "sub" => ^sub}} when stop? == :end ->
        Enum.reverse(acc)

      {:frame, %{"type" => "event", "sub" => ^sub, "event" => ev}} ->
        if is_function(stop?, 1) and stop?.(ev),
          do: Enum.reverse([ev | acc]),
          else: events(sock, sub, stop?, [ev | acc])

      {:frame, _other} ->
        events(sock, sub, stop?, acc)
    end
  end

  defp recv_by_id(sock, count) do
    Map.new(1..count, fn _ ->
      {:frame, %{"id" => id} = frame} = Client.recv(sock)
      {id, frame}
    end)
  end

  # Suspends `session`, starts a subscribe on a fresh socket, returns `{socket, pid, sub, conn}`.
  defp pending_sub(core, port, session) do
    pid = session_pid(core, session)
    client = Client.open(port)
    :ok = :sys.suspend(pid)
    Client.send_request(client, "s", "subscribe", %{"session" => session})
    Events.wait_until(fn -> match?({:messages, [_ | _]}, Process.info(pid, :messages)) end)
    {:messages, [{:"$gen_call", {sub, _tag}, _call}]} = Process.info(pid, :messages)
    {:links, [conn]} = Process.info(sub, :links)
    {client, pid, sub, conn}
  end

  # Ack at the credit base and one above it: only the second reaches the session.
  defp assert_acks_from_base(sock, pid, sub, base, last) do
    :ok = :sys.suspend(pid)
    ack(sock, sub, base)
    ack(sock, sub, last)
    acks = fn -> for {:ack, _sub, seq} <- elem(Process.info(pid, :messages), 1), do: seq end
    Events.wait_until(fn -> acks.() != [] end)
    assert acks.() == [last]
    :ok = :sys.resume(pid)
  end

  defp waiting_for_slot?(conn) do
    {:links, links} = Process.info(conn, :links)
    waiting = {:current_function, {Outbound, :slot, 1}}
    waiting in for(pid when is_pid(pid) <- links, do: Process.info(pid, :current_function))
  end

  test "join during streaming gets every live event once, then stopped/crashed session_end",
       %{core: core, port: port, socket: socket, session: session} do
    prompt(socket, session, "ok")
    assert_receive {:waiting, provider}, 5_000
    {joiner, %{"sub" => sub, "snapshot" => snapshot}} = open_sub(port, session)
    assert %{"turn" => %{"partial" => %{"content" => [%{"text" => "hel"}]}}} = snapshot
    send(provider, :go)
    assert_receive {:waiting, tool}, 5_000
    send(tool, :go)
    evs = events(joiner, sub, &turn_end?/1)
    assert contiguous?(evs, snapshot["seq"])
    ack(joiner, sub, List.last(evs)["seq"])
    ok!(socket, "stop", %{"session" => session})
    assert_session_end(joiner, sub, "stopped")
    :gen_tcp.close(joiner)

    # Session crash emits session_end with reason "crashed".
    crashed = start(socket, "gated/x")
    %{"sub" => crash_sub} = subscribe(socket, crashed)
    Process.exit(session_pid(core, crashed), :kill)
    assert_session_end(socket, crash_sub, "crashed")
  end

  test "reconnect replay, tail/history pagination, and credit bases from snapshot and after",
       %{core: core, port: port, socket: socket, session: s} do
    pid = session_pid(core, s)
    %{"sub" => sub, "snapshot" => %{"instance_id" => inst, "seq" => seq}} = subscribe(socket, s)
    # Another client sends prompts: `Client.request/4` skips events before its reply.
    driver = Client.open(port)
    prompt(driver, s, "hi")
    [first | _] = missed = events(socket, sub, &turn_end?/1)

    {late, %{"replay" => ^missed}} = open_sub(port, s, after_(inst, seq))
    %{"snapshot" => %{"messages" => [newest]}} = subscribe(late, s, %{"tail" => 1})
    hist = %{"session" => s, "instance_id" => inst, "before" => newest["id"]}
    assert %{"messages" => [%{"role" => "user"}]} = ok!(late, "history", hist)
    :gen_tcp.close(late)

    # Snapshot after turn 1 starts credits at snapshot seq (> 0); after starts at after seq.
    {snap, %{"sub" => snap_sub, "snapshot" => %{"seq" => base}}} = open_sub(port, s)
    assert base == List.last(missed)["seq"]
    prompt(driver, s, "hi")
    last = List.last(events(snap, snap_sub, &turn_end?/1))["seq"]
    assert_acks_from_base(snap, pid, snap_sub, base, last)

    {rep, %{"sub" => rsub, "replay" => [_ | _]}} = open_sub(port, s, after_(inst, first["seq"]))
    assert_acks_from_base(rep, pid, rsub, first["seq"], last)
    Enum.each([driver, snap, rep], &:gen_tcp.close/1)
  end

  test "mid-stream reconnect and abort preserve event continuity",
       %{port: port, socket: driver} do
    s1 = start(driver, "paced/900")

    {first, %{"sub" => sub, "snapshot" => %{"instance_id" => inst, "seq" => base}}} =
      open_sub(port, s1)

    prompt(driver, s1)
    seen = events(first, sub, &(&1["seq"] >= base + 20))
    assert contiguous?(seen, base)
    # Drop connection while the session still streams, then resume from last seen seq.
    :ok = :gen_tcp.close(first)

    after_seq = List.last(seen)["seq"]
    {late, %{"sub" => late_sub, "replay" => replay}} = open_sub(port, s1, after_(inst, after_seq))
    live = if Enum.any?(replay, &turn_end?/1), do: [], else: events(late, late_sub, &turn_end?/1)
    missed = replay ++ live
    assert contiguous?(missed, after_seq)
    assert [%{"data" => %{"outcome" => "done"}}] = Enum.filter(missed, &turn_end?/1)
    :gen_tcp.close(late)

    # Mid-stream abort delivers prior events, aborted message_end/turn_end, and no late events.
    s2 = start(driver, "paced/100000")
    {client, %{"sub" => sub2, "snapshot" => %{"seq" => base2}}} = open_sub(port, s2)
    prompt(driver, s2)
    before = events(client, sub2, &(&1["type"] == "message_update"))
    ok!(driver, "abort", %{"session" => s2})
    rest = events(client, sub2, &turn_end?/1)
    assert contiguous?(before ++ rest, base2)
    %{"turn_id" => turn} = turn_end = List.last(rest)
    assert %{"data" => %{"outcome" => "aborted"}} = turn_end

    assert Enum.any?(rest, fn e ->
             e["type"] == "message_end" and get_in(e, ["data", "error", "kind"]) == "aborted"
           end)

    # `session_end` comes after every event: none of the turn follows its end.
    ok!(driver, "stop", %{"session" => s2})
    assert [] = for(%{"turn_id" => ^turn} = ev <- events(client, sub2, :end), do: ev)
    :gen_tcp.close(client)
  end

  test "subscription limits, unknown session, acks, close cleanup, and slow consumer",
       %{core: core, port: port, socket: socket, session: session} do
    # Server close (binary frame -> 4400) ends all subscriptions on the connection.
    pid = session_pid(core, session)
    before = monitors(pid)
    {client, _} = open_sub(port, session)
    assert monitors(pid) == before + 1
    Client.send_text(client, "{}", 2)
    assert {:close, 4400} = Client.recv(client)
    Events.wait_until(fn -> monitors(pid) == before end)

    err!(socket, "subscribe", %{"session" => "none"}, "session_not_found")

    # 17th subscription is refused; duplicate unsubscribe succeeds once then returns unknown_sub.
    subs = for _ <- 1..16, do: subscribe(socket, session)["sub"]
    err!(socket, "subscribe", %{"session" => session}, "too_many_subscriptions")
    Client.send_request(socket, "u", "unsubscribe", %{"sub" => hd(subs)})
    Client.send_request(socket, "u2", "unsubscribe", %{"sub" => hd(subs)})
    replies = recv_by_id(socket, 2)
    assert %{"ok" => true} = replies["u"]
    assert %{"ok" => false, "error" => %{"code" => "unknown_sub"}} = replies["u2"]
    %{"sub" => sub, "snapshot" => %{"seq" => seq}} = subscribe(socket, session)

    # Unknown sub ack is ignored; ack above last seq closes with 4400.
    ack(socket, "nope", 99)
    ack(socket, sub, seq)
    ok!(socket, "sessions.live", %{})
    ack(socket, sub, seq + 1)
    assert {:close, 4400} = Client.recv(socket)

    # A consumer that does not ack closes with 4408.
    slow = Client.open(port)
    burst = start(slow, "burst/x")
    subscribe(slow, burst)
    prompt(slow, burst)
    assert {:close, 4408} = Client.until_close(slow)
  end

  test "pre-reply races: sub death, coalesced acks, and unsubscribe before reply",
       %{core: core, port: port, socket: socket, session: session} do
    # Sub dying before subscribe reply fails both subscribe and queued unsubscribe.
    {c1, p1, sub1, _} = pending_sub(core, port, session)
    # Sub id "0" is the connection's first; client guesses it before reply.
    Client.send_request(c1, "u", "unsubscribe", %{"sub" => "0"})
    Events.wait_until(fn -> {:unsubscribe, "u"} in elem(Process.info(sub1, :messages), 1) end)
    Process.exit(sub1, :kill)
    replies = recv_by_id(c1, 2)
    assert %{"ok" => false, "error" => %{"code" => "failed"}} = replies["s"]
    assert %{"ok" => false, "error" => %{"code" => "failed"}} = replies["u"]
    :ok = :sys.resume(p1)
    :gen_tcp.close(c1)

    # Acks before subscribe reply coalesce to the highest seq in the connection.
    {c2, p2, sub2, _} = pending_sub(core, port, start(socket, "gated/x"))

    # Only the highest ack exceeds seq: keeping first or last would not close with 4400.
    acks =
      for n <- [0 | Enum.to_list(100_000..3//-1)] ++ [0],
          do: Client.text_frame(JSON.encode!(%{"type" => "ack", "sub" => "0", "seq" => n}))

    :ok = :gen_tcp.send(c2, acks)
    # Ordered frame handling ensures the connection processed every ack before replying.
    assert %{"ok" => false} = Client.request(c2, "u", "nope", %{})
    assert {:message_queue_len, 0} = Process.info(sub2, :message_queue_len)
    :ok = :sys.resume(p2)
    assert %{"ok" => true, "result" => %{"sub" => "0"}} = Client.res(c2, "s")
    assert {:close, 4400} = Client.recv(c2)

    # Unsubscribe handled before subscribe reply gets %{} when sub ends normally after reply.
    {c3, p3, sub3, conn3} = pending_sub(core, port, start(socket, "gated/x"))
    # Monitor before any step that can end sub so :DOWN carries the real reason (#805).
    ref = Process.monitor(sub3)
    :erlang.suspend_process(conn3)
    Client.send_request(c3, "u", "unsubscribe", %{"sub" => "0"})
    Events.wait_until(fn -> elem(Process.info(conn3, :message_queue_len), 1) > 0 end)
    :ok = :sys.resume(p3)

    Events.wait_until(fn ->
      Process.info(sub3, :current_function) == {:current_function, {Subscription, :loop, 1}}
    end)

    # Session dies before sub receives the unsubscribe.
    Process.exit(p3, :kill)
    assert_receive {:DOWN, ^ref, :process, ^sub3, :normal}
    :erlang.resume_process(conn3)
    assert %{"ok" => true, "result" => %{"sub" => "0"}} = Client.res(c3, "s")
    assert %{"ok" => true, "result" => unsub_res} = Client.res(c3, "u")
    assert unsub_res == %{}
    :gen_tcp.close(c3)
  end

  test "in-flight limit, encoder slot isolation, and decoded binary retention",
       %{core: core, port: port, socket: socket, session: session} do
    # Bad params answers while encoder slot is held; a waiting op makes no session call yet.
    {c1, p1, _sub, conn} = pending_sub(core, port, session)
    history = %{"session" => session, "instance_id" => "i", "before" => "b"}
    Client.send_request(c1, "h", "history", history)
    Client.send_request(c1, "bad", "history", %{history | "instance_id" => [0]})

    assert {:frame, %{"id" => "bad", "ok" => false, "error" => %{"code" => "bad_params"}}} =
             Client.recv(c1)

    Events.wait_until(fn -> waiting_for_slot?(conn) end)
    assert {:messages, [_subscribe]} = Process.info(p1, :messages)
    :ok = :sys.resume(p1)
    assert %{"ok" => true} = Client.res(c1, "s")
    assert %{"ok" => false, "error" => %{"code" => "instance_changed"}} = Client.res(c1, "h")
    :gen_tcp.close(c1)

    # 17th in-flight request gets busy; slots free after replies.
    s2 = start(socket, "gated/x")
    p2 = session_pid(core, s2)
    # Fresh connection: start's worker counts toward in-flight until it exits (#769).
    c2 = Client.open(port)
    :erlang.suspend_process(p2)

    for n <- 1..16,
        do: Client.send_request(c2, "#{n}", "follow_up", %{"session" => s2, "text" => "t#{n}"})

    Client.send_request(c2, "17", "sessions.live", %{})

    assert {:frame, %{"id" => "17", "ok" => false, "error" => %{"code" => "busy"}}} =
             Client.recv(c2)

    :erlang.resume_process(p2)
    replies = recv_by_id(c2, 16)
    assert Enum.all?(1..16, &match?(%{"ok" => true}, replies["#{&1}"]))

    Events.wait_until(fn ->
      match?(%{"ok" => true}, Client.request(c2, "l", "sessions.live", %{}))
    end)

    :gen_tcp.close(c2)

    # Decoded >64-byte string does not retain single or multi-part padded frame binary in session.
    s3 = start(socket, "gated/x")
    p3 = session_pid(core, s3)
    {pad, params} = {900_000, %{"session" => s3, "text" => String.duplicate("t", 100)}}

    for {id, op, bytes} <- [{"p", "prompt", pad}, {"f", "follow_up", 2 * pad}] do
      req = %{"type" => "req", "id" => id, "op" => op, "params" => params}
      texts = Frame.encode(Map.put(req, "pad", String.duplicate("p", bytes)))
      Enum.each(texts, &Client.send_text(socket, IO.iodata_to_binary(&1)))
      assert %{"ok" => true} = Client.res(socket, id)
    end

    :erlang.garbage_collect(p3)
    {:binary, binaries} = Process.info(p3, :binary)
    assert Enum.all?(binaries, fn {_id, size, _refs} -> size < pad end)
  end

  @tag :slow
  test "a call past its deadline answers timeout, and its late result is dropped",
       %{core: core, socket: socket, session: session} do
    pid = session_pid(core, session)
    :erlang.suspend_process(pid)
    err!(socket, "set_model", %{"session" => session, "model" => "gated/x"}, "timeout")
    :erlang.resume_process(pid)
    assert %{"sessions" => _} = ok!(socket, "sessions.live", %{})
  end
end
