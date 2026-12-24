defmodule Helyx.Client.Wire.ConnectionTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [wait_until: 1]

  import Helyx.Test.WireClient,
    only: [
      client_frame: 1,
      client_raw: 1,
      fake_challenge: 1,
      fake_server: 1,
      fake_upgrade: 1,
      server_frame: 3
    ]

  alias Helyx.Client.Wire
  alias Helyx.Client.Wire.Connection
  alias Helyx.{Event, Message}
  alias Helyx.Session.Snapshot
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.Frame
  alias Helyx.Transport.WebSocket.Wire, as: ServerWire
  require Helyx.Client.Wire

  @loopback {127, 0, 0, 1}
  @max_joined 26_214_400
  @max_carried div(Frame.max_request() - 2_048, 6)
  @old_open_ms 35_000

  defp connect(port),
    do: Wire.connect(@loopback, port, fn -> "token" end, Helyx.Test.Events.wait_ms())

  defp open(port) do
    with {:ok, socket, ws} <- connect(port), do: Connection.open(socket, ws)
  end

  describe "a real server" do
    setup do
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]})
      transport = start_supervised!({WebSocket, core: core, port: 0})
      {:ok, conn, ref} = open(WebSocket.port(transport))
      %{core: core, conn: conn, ref: ref}
    end

    defp node_client(session) do
      test = self()

      spawn_link(fn ->
        {:ok, snapshot, _ref} = Helyx.Session.subscribe(session)
        send(test, {:node_snapshot, snapshot})
        forward(test)
      end)

      assert_receive {:node_snapshot, snapshot}
      snapshot
    end

    defp forward(test) do
      receive do: ({:helyx_event, event} -> send(test, {:helyx_event, :node, event}))
      forward(test)
    end

    defp until_turn_end(sub, acc \\ []) do
      assert_receive {:helyx_event, ^sub, %Event{} = event}

      if event.type == :turn_end,
        do: Enum.reverse([event | acc]),
        else: until_turn_end(sub, [event | acc])
    end

    test "the events of a turn are the Core events of a client in the node", %{core: core} = c do
      assert {:ok, id} = Connection.start(c.conn, cwd: File.cwd!(), model: "fake/echo")
      in_node = node_client(%Helyx.Session{id: id, core: core})

      assert {:ok, %Snapshot{} = snapshot, sub} = Connection.subscribe(c.conn, id)
      assert snapshot == in_node

      assert :ok = Connection.steer(c.conn, id, "hello over the wire")
      events = until_turn_end(sub)
      assert events == until_turn_end(:node)
      assert Enum.any?(events, &(&1.type == :message_update))

      assert :ok = Connection.set_model(c.conn, id, "fake/other")
      assert_receive {:helyx_event, ^sub, %Event{type: :model_change} = change}
      assert_receive {:helyx_event, :node, ^change}

      :ok = Helyx.Sessions.stop(%Helyx.Session{id: id, core: core})
      assert_receive {:helyx_end, ^sub, :stopped}
    end

    test "operations, lifecycle, unsubscribe, and Core errors", c do
      assert {:ok, id} = Connection.start(c.conn, cwd: File.cwd!(), model: "fake/echo")
      assert {:error, {:invalid_model_ref, _text}} = Connection.set_model(c.conn, id, "bad")
      assert {:error, {:unknown_provider, "nope"}} = Connection.set_model(c.conn, id, "nope/m")
      assert {:error, :not_waiting} = Connection.answer(c.conn, id, "no-ask", %{})
      assert :ok = Connection.abort(c.conn, id)
      assert {:error, :session_not_found} = Connection.follow_up(c.conn, "gone", "x")
      assert {:error, :session_not_found} = Connection.compact(c.conn, "gone", "")
      assert {:error, :session_not_found} = Connection.subscribe(c.conn, "gone")
      assert {:error, :session_not_found} = Connection.prompt(c.conn, "gone", "x")
      assert {:error, :session_not_found} = Connection.stop(c.conn, "gone")
      assert {:error, :bad_params} = Connection.list_saved(c.conn, limit: 0)

      assert {:error, {:unknown_provider, "nope"}} =
               Connection.start(c.conn, cwd: "/", model: "nope/m")

      assert {:error, :not_found} = Connection.resume(c.conn, id: "missing")

      assert {:ok, _snapshot, sub} = Connection.subscribe(c.conn, id, [])
      assert :ok = Connection.prompt(c.conn, id, "hi")
      assert_receive {:helyx_event, ^sub, %Event{type: :turn_end, data: %{outcome: :done}}}
      assert {:ok, [%{id: ^id, status: :idle}]} = Connection.list_live(c.conn)

      assert :ok = Connection.unsubscribe(c.conn, sub)
      assert {:error, :unknown_sub} = Connection.unsubscribe(c.conn, sub)
      assert Enum.any?(Helyx.Sessions.list_live(c.core), &(&1.id == id))

      assert {:ok, _snapshot, sub2} = Connection.subscribe(c.conn, id, [])
      assert :ok = Connection.stop(c.conn, id)
      assert_receive {:helyx_end, ^sub2, :stopped}
      assert {:ok, []} = Connection.list_live(c.conn)
    end

    test "take makes the caller the owner", c do
      assert {:ok, id} = Connection.start(c.conn, cwd: File.cwd!(), model: "fake/echo")
      test = self()

      owner =
        spawn(fn ->
          _ref = Connection.take(c.conn)
          {:ok, _snapshot, sub} = Connection.subscribe(c.conn, id)
          send(test, {:sub, sub})
          receive do: (message -> send(test, {:owner, message}))
          Process.sleep(:infinity)
        end)

      assert_receive {:sub, sub}
      :ok = Helyx.Sessions.stop(%Helyx.Session{id: id, core: c.core})
      assert_receive {:owner, {:helyx_end, ^sub, :stopped}}
      refute_received {:helyx_end, _sub, _reason}
      assert Helyx.Sessions.list_live(c.core) == []

      Process.exit(owner, :kill)
      conn = c.conn
      ref = c.ref
      assert_receive {:DOWN, ^ref, :process, ^conn, :normal}
      take_ref = Connection.take(conn)
      assert_receive {:DOWN, ^take_ref, :process, ^conn, :noproc}
    end
  end

  defp fake_port(script) do
    fake_server(fn socket ->
      fake_upgrade(socket)
      fake_challenge(socket)
      _hello = client_frame(socket)
      :ok = :gen_tcp.send(socket, text(%{type: "welcome", protocol: WebSocket.protocol()}))
      script.(socket)
      Process.sleep(:infinity)
    end)
  end

  defp fake(script) do
    case open(fake_port(script)) do
      {:ok, conn, ref} -> {conn, ref}
      {:error, :broken} -> :broken
    end
  end

  defp text(frame) when is_map(frame), do: text(JSON.encode!(frame))
  defp text(iodata), do: server_frame(1, 1, IO.iodata_to_binary(iodata))
  defp texts(frame), do: [text(Frame.encode(frame))]

  defp res(id, result), do: %{type: "res", id: id, ok: true, result: result}

  defp sub_res(id, sub),
    do: res(id, %{sub: sub, snapshot: ServerWire.snapshot(snapshot())})

  defp sub_ok(id, sub \\ "x"), do: text(sub_res(id, sub))

  defp snapshot do
    %Snapshot{
      instance_id: "i1",
      seq: 0,
      messages: [],
      turn: nil,
      model: "fake/echo",
      queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
      persisting: true,
      usage: %Helyx.Session.Totals{},
      context: nil
    }
  end

  defp notice(seq, text \\ "n") do
    %{
      type: "notice",
      session_id: "s1",
      instance_id: "i1",
      turn_id: nil,
      seq: seq,
      data: %{text: text}
    }
  end

  defp event(sub, event), do: text(%{type: "event", sub: sub, event: event})

  defp subscribed(frames) do
    {conn, ref} =
      fake(fn socket ->
        %{"id" => id, "op" => "subscribe", "params" => %{"session" => "s1", "answers" => true}} =
          client_frame(socket)

        :ok = :gen_tcp.send(socket, [sub_ok(id) | frames])
      end)

    assert {:ok, %Snapshot{}, "x"} = Connection.subscribe(conn, "s1")
    {conn, ref}
  end

  defp replies(reply) do
    fake(fn socket ->
      %{"id" => id} = client_frame(socket)
      :ok = :gen_tcp.send(socket, reply.(id))
    end)
  end

  defp message_end(fields) do
    message = %Message{role: :assistant, id: "a1", content: [%Message.Text{text: "t"}]}
    data = %{message: Map.merge(ServerWire.value(message), fields)}
    %{notice(1) | type: "message_end", turn_id: "t1", data: data}
  end

  defp padded_res(id, size) do
    res = res(id, %{session: "s", x: ""})
    put_in(res.result.x, String.duplicate("a", size - byte_size(JSON.encode!(res))))
  end

  defp control(socket, acc) do
    case client_raw(socket) do
      {10, "end"} -> Enum.reverse(acc)
      {10, payload} -> control(socket, [{:pong, payload} | acc])
      {1, text} -> control(socket, ack(JSON.decode!(text), acc))
    end
  end

  defp ack(%{"type" => "ack", "seq" => seq}, acc), do: [{:ack, seq} | acc]
  defp ack(_part, acc), do: acc

  defp writer(conn) do
    {:links, links} = Process.info(conn, :links)
    [writer] = Enum.filter(links, &is_pid/1)
    writer
  end

  test "request and sub-id frame bounds: fits?, carries?, and :too_large refusal before send" do
    empty_req = %{
      "type" => "req",
      "id" => Integer.to_string(2 ** 64 - 1),
      "op" => "abort",
      "params" => %{"session" => ""}
    }

    overhead = IO.iodata_length(JSON.encode_to_iodata!(empty_req))
    at = String.duplicate("s", Frame.max_request() - overhead)
    assert Wire.fits?("abort", %{"session" => at})
    refute Wire.fits?("abort", %{"session" => at <> "s"})

    worst = String.duplicate(<<1>>, @max_carried)
    assert Wire.carries?(worst) and not Wire.carries?(worst <> "s")
    ack = %{"type" => "ack", "sub" => worst, "seq" => 10 ** 309}
    assert IO.iodata_length(JSON.encode_to_iodata!(ack)) <= Frame.max_request()

    test = self()
    {conn, _ref} = fake(fn socket -> send(test, {:frame, client_frame(socket)}) end)
    huge = String.duplicate("s", Frame.max_request())
    assert Connection.abort(conn, huge) == {:error, :too_large}
    assert Connection.resume(conn, id: huge) == {:error, :too_large}
    abort = Task.async(fn -> Connection.abort(conn, "s1") end)

    # Server reads abort "s1" as its first frame, proving the two :too_large calls sent nothing.
    assert_receive {:frame, %{"op" => "abort", "params" => %{"session" => "s1"}}},
                   Helyx.Test.Events.wait_ms()

    Task.shutdown(abort, :brutal_kill)
  end

  test "events, replay on subscribe with after, and local detach of uncarriable sub" do
    sub = String.duplicate("s", @max_carried + 1)

    {conn, _ref} =
      fake(fn socket ->
        %{"id" => id, "op" => "subscribe"} = client_frame(socket)
        :gen_tcp.send(socket, texts(sub_res(id, sub)))
        # Next frame is abort, proving local detach of an uncarriable sub sent no request.
        %{"id" => id, "op" => "abort"} = client_frame(socket)
        :gen_tcp.send(socket, texts(%{type: "event", sub: sub, event: notice(1)}))
        :gen_tcp.send(socket, texts(%{type: "session_end", sub: sub, reason: "stopped"}))
        :gen_tcp.send(socket, text(res(id, %{})))
      end)

    assert {:ok, %Snapshot{}, ^sub} = Connection.subscribe(conn, "s1")
    assert :ok = Connection.unsubscribe(conn, sub)
    assert {:error, :unknown_sub} = Connection.unsubscribe(conn, sub)
    assert :ok = Connection.abort(conn, "s1")
    refute_received {:helyx_event, _sub, _event}

    {_conn, _ref} =
      subscribed([
        event("x", notice(1)),
        event("x", %{notice(2) | type: "future"}),
        event("x", Map.put(notice(3, "m"), :extra, 1)),
        text(%{type: "session_end", sub: "x", reason: "crashed"})
      ])

    assert_receive {:helyx_event, "x", %Event{type: :notice, seq: 1, data: %{text: "n"}}}
    assert_receive {:helyx_event, "x", %Event{type: :notice, seq: 3, data: %{text: "m"}}}
    assert_receive {:helyx_end, "x", :crashed}
    refute_received {:helyx_event, _sub, %Event{seq: 2}}

    {conn, ref} =
      fake(fn socket ->
        %{"id" => id, "op" => "subscribe", "params" => params} = client_frame(socket)
        %{"session" => "s1", "after" => %{"instance_id" => "i1", "seq" => 1}} = params
        :ok = :gen_tcp.send(socket, text(res(id, %{sub: "x", replay: [notice(2)]})))
        %{"id" => id, "op" => "subscribe", "params" => params} = client_frame(socket)
        false = Map.has_key?(params, "after")
        :ok = :gen_tcp.send(socket, text(res(id, %{sub: "y", replay: []})))
      end)

    assert {:ok, {:replay, [%Event{type: :notice, seq: 2}]}, "x"} =
             Connection.subscribe(conn, "s1", after: %{instance_id: "i1", seq: 1})

    assert Connection.subscribe(conn, "s1") == {:error, :closed}
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, :broken}}
  end

  test "a frame that the contract does not allow ends the connection with one error" do
    broken = [
      text("not json"),
      text(%{type: "welcome", protocol: WebSocket.protocol()}),
      text(%{type: "future"}),
      text(res("99", %{})),
      event("nobody", notice(1)),
      text(%{type: "session_end", sub: "nobody", reason: "stopped"}),
      server_frame(1, 2, "binary"),
      [<<1::1, 0::3, 1::4, 1::1, 0::7>>, <<0::32>>],
      server_frame(1, 0, "continuation"),
      [<<1::1, 1::3, 1::4, 0::1, 0::7>>],
      server_frame(1, 9, String.duplicate("p", 126))
    ]

    for frame <- broken do
      case fake(&(:ok = :gen_tcp.send(&1, frame))) do
        :broken -> :ok
        {conn, ref} -> assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, :broken}}
      end
    end

    for frame <- [
          event("x", %{notice(1) | data: %{}}),
          event("x", %{notice(1) | seq: -1}),
          event("x", message_end(%{"content" => %{}})),
          event("x", message_end(%{"usage" => "bad"})),
          event("x", message_end(%{"stop_reason" => 42})),
          text(%{type: "session_end", sub: "x", reason: "gone"})
        ] do
      {conn, ref} = subscribed([frame])
      assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, :broken}}
    end
  end

  test "outbound bounds, large snapshots, integers, fragments, and byte-by-byte reads" do
    calls =
      for n <- 1..64, do: %Message.ToolCall{id: "c#{n}", name: "bash", arguments: %{"n" => n}}

    messages = for n <- 1..200, do: %Message{role: :assistant, id: "a#{n}", content: calls}
    big = ServerWire.snapshot(%{snapshot() | messages: messages})

    {conn, _ref} = replies(&texts(res(&1, %{sub: "x", snapshot: big})))
    assert {:ok, %Snapshot{messages: ^messages}, "x"} = Connection.subscribe(conn, "s1")

    broken =
      update_in(big["messages"], fn [first | rest] -> [%{first | "content" => %{}} | rest] end)

    {conn, ref} = replies(&texts(res(&1, %{sub: "x", snapshot: broken})))
    assert Connection.subscribe(conn, "s1") == {:error, :closed}
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, :broken}}

    {_conn, _ref} = subscribed([event("x", Map.put(notice(1), :x, 10 ** 309))])
    assert_receive {:helyx_event, "x", %Event{seq: 1}}

    {conn, ref} = subscribed([event("x", Map.put(notice(1), :x, 10 ** 310))])
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, :broken}}

    {conn, _ref} = replies(&text(padded_res(&1, 2 * 1_048_576)))
    assert Connection.start(conn, cwd: "/") == {:ok, "s"}

    # Reader rejects oversized headers at parse time, preserves trailing partial bytes,
    # and keeps fragment byte counts across interleaved pings.
    alias Helyx.Client.Wire.Reader

    over_header = <<0x81, 0::1, 127::7, Frame.max_server_frame() + 1::64>>
    assert Reader.read(Reader.new(), over_header) == :broken

    small_r = Reader.new(10)
    f1 = IO.iodata_to_binary(server_frame(1, 1, "hello"))
    f2 = IO.iodata_to_binary(server_frame(1, 1, "world!"))
    <<f2_head::binary-size(4), f2_tail::binary>> = f2
    assert {:ok, [{:text, "hello"}], r1} = Reader.read(small_r, f1 <> f2_head)
    assert r1.buffered == 4
    assert {:ok, [{:text, "world!"}], r2} = Reader.read(r1, f2_tail)
    assert r2.buffered == 0

    frag1 = IO.iodata_to_binary(server_frame(0, 1, "123456"))
    ping = IO.iodata_to_binary(server_frame(1, 9, "p"))
    frag_over = IO.iodata_to_binary(server_frame(1, 0, "78901"))
    assert {:ok, [{:ping, "p"}], r_frag} = Reader.read(small_r, frag1 <> ping)
    assert Reader.read(r_frag, frag_over) == :broken

    # Empty continuations are skipped without growing fragment state; RFC 6455 non-minimal
    # payload lengths, invalid close codes, and non-UTF-8 close reasons are rejected.
    empty_cont = IO.iodata_to_binary(server_frame(0, 0, ""))
    r_empty = Enum.reduce(1..100, r_frag, fn _, r -> elem(Reader.read(r, empty_cont), 2) end)
    assert {{[], ["123456"], 6}, 6} = r_empty.frag

    assert {:ok, [{:text, "12345678"}], _} =
             Reader.read(r_empty, IO.iodata_to_binary(server_frame(1, 0, "78")))

    # IANA registered close codes 1012-1014 are accepted; invalid codes and UTF-8 are rejected.
    for code <- [1012, 1013, 1014] do
      close = IO.iodata_to_binary(server_frame(1, 8, <<code::16, "restart">>))
      assert {:ok, [{:close, ^code, "restart"}], _} = Reader.read(Reader.new(), close)
    end

    # Tiny TCP reads coalesce into 64 KiB blocks rather than retaining one list cell per read.
    big_hdr = <<0x81, 0::1, 127::7, 200_000::64>>
    {:ok, [], r_hdr} = Reader.read(Reader.new(), big_hdr)
    r_1b = Enum.reduce(1..131_072, r_hdr, fn _, r -> elem(Reader.read(r, "a"), 2) end)
    assert {blocks, [], 0} = r_1b.buf
    assert length(blocks) == 2

    for bad_ws <- [
          <<0x81, 126, 5::16, "hello">>,
          <<0x81, 127, 100::64, :binary.copy("a", 100)::binary>>,
          IO.iodata_to_binary(server_frame(1, 8, <<1005::16>>)),
          IO.iodata_to_binary(server_frame(1, 8, <<999::16>>)),
          IO.iodata_to_binary(server_frame(1, 8, <<1000::16, 0xFF>>))
        ] do
      assert Reader.read(Reader.new(), bad_ws) == :broken, inspect(bad_ws)
    end

    # Outbound server frames with deep tool arguments (> 64 levels) decode cleanly.
    deep_args = Enum.reduce(1..70, 0, fn _, acc -> %{"a" => acc} end)
    deep_call = %Message.ToolCall{id: "dc", name: "bash", arguments: deep_args}
    deep_msg = %Message{role: :assistant, id: "da1", content: [deep_call]}
    deep_snap = ServerWire.snapshot(%{snapshot() | messages: [deep_msg]})
    {conn, _ref} = replies(&texts(res(&1, %{sub: "x", snapshot: deep_snap})))
    assert {:ok, %Snapshot{messages: [^deep_msg]}, "x"} = Connection.subscribe(conn, "s1")

    {conn, _ref} =
      replies(fn id ->
        <<first::binary-size(10), rest::binary>> = JSON.encode!(res(id, %{session: "s"}))
        [server_frame(0, 1, first), server_frame(1, 9, "between"), server_frame(1, 0, rest)]
      end)

    assert Connection.start(conn, cwd: "/") == {:ok, "s"}

    {conn, _ref} =
      fake(fn socket ->
        %{"id" => id} = client_frame(socket)

        for <<byte <- IO.iodata_to_binary(text(res(id, %{session: "s"})))>> do
          :ok = :gen_tcp.send(socket, <<byte>>)
          Process.sleep(1)
        end
      end)

    assert Connection.start(conn, cwd: "/") == {:ok, "s"}
  end

  test "pings get pongs, every 1,024th event acks, and queued control frames coalesce" do
    test = self()

    {conn, _ref} =
      fake(fn socket ->
        send(test, {:server, :cadence, self()})
        %{"id" => id} = client_frame(socket)
        events = for seq <- 1..1_024, do: event("x1", notice(seq))
        :ok = :gen_tcp.send(socket, [sub_ok(id, "x1") | events])
        receive do: (:ping -> :ok = :gen_tcp.send(socket, server_frame(1, 9, "p1")))
        send(test, {:client, client_raw(socket)})
        send(test, {:client, client_raw(socket)})
      end)

    {:ok, _snapshot, "x1"} = Connection.subscribe(conn, "s1")
    assert_receive {:server, :cadence, server}

    for seq <- 1..1_023 do
      assert_receive {:helyx_event, "x1", %Event{seq: ^seq} = event}
      :ok = Connection.ack(conn, "x1", event)
    end

    # An early ack would arrive before the pong.
    send(server, :ping)
    assert_receive {:client, {10, "p1"}}
    assert_receive {:helyx_event, "x1", %Event{seq: 1_024} = last}
    :ok = Connection.ack(conn, "x1", last)
    assert_receive {:client, {1, ack}}
    assert JSON.decode!(ack) == %{"type" => "ack", "sub" => "x1", "seq" => 1_024}

    {conn2, _ref} =
      fake(fn socket ->
        send(test, {:server, :coalesce, self()})
        %{"id" => id} = client_frame(socket)
        :ok = :gen_tcp.send(socket, sub_ok(id, "x2"))
        receive do: (:send_burst -> :ok)
        pings = for n <- 1..1_000, do: server_frame(1, 9, Integer.to_string(n))
        events = for seq <- [1_024, 2_048, 3_072], do: event("x2", notice(seq))
        :ok = :gen_tcp.send(socket, [pings | events])
        receive do: (:read -> :ok = :gen_tcp.send(socket, server_frame(1, 9, "end")))
        send(test, {:control, control(socket, [])})
      end)

    {:ok, _snapshot, "x2"} = Connection.subscribe(conn2, "s1")
    assert_receive {:server, :coalesce, server2}
    w2 = writer(conn2)
    :erlang.suspend_process(w2)
    send(server2, :send_burst)

    for seq <- [1_024, 2_048, 3_072] do
      assert_receive {:helyx_event, "x2", %Event{seq: ^seq} = event}
      :ok = Connection.ack(conn2, "x2", event)
    end

    # Sync via an observable call so all 1,000 pings and 3 acks coalesce before resuming writer.
    assert Connection.unsubscribe(conn2, "nope") == {:error, :unknown_sub}
    :erlang.resume_process(w2)
    send(server2, :read)
    assert_receive {:control, control}

    # First ping started writing before suspend; remaining 999 coalesced to "1000" (or "end").
    assert control in [
             [{:pong, "1"}, {:ack, 3_072}],
             [{:pong, "1"}, {:ack, 3_072}, {:pong, "1000"}],
             [{:pong, "1000"}, {:ack, 3_072}]
           ]
  end

  test "at most 16 requests wait for a reply or wait for the writer before returning busy" do
    test = self()

    {conn, _ref} =
      fake(fn socket ->
        for _n <- 1..16, do: client_frame(socket)
        send(test, {:sixteen, self()})
        receive do: (:ping -> :ok = :gen_tcp.send(socket, server_frame(1, 9, "p")))
        send(test, {:next, client_raw(socket)})
      end)

    tasks = for _n <- 1..16, do: Task.async(fn -> Connection.abort(conn, "s1") end)
    assert_receive {:sixteen, server}
    assert Connection.abort(conn, "s1") == {:error, :busy}
    # A 17th request would arrive before the pong.
    send(server, :ping)
    assert_receive {:next, {10, "p"}}
    Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
    GenServer.stop(conn)

    # Early replies free the waiting map while frames remain unwritten, isolating the writer cap.
    {conn2, _ref} =
      fake(fn socket ->
        %{"id" => id, "op" => "subscribe"} = client_frame(socket)
        :gen_tcp.send(socket, sub_ok(id))
        send(test, {:writer_server, self()})

        for _n <- 3..17,
            do: receive(do: ({:reply, id} -> :ok = :gen_tcp.send(socket, text(res(id, %{})))))
      end)

    assert {:ok, %Snapshot{}, "x"} = Connection.subscribe(conn2, "s1")
    assert_receive {:writer_server, server2}
    w2 = writer(conn2)
    :erlang.suspend_process(w2)

    sync_call = fn task ->
      wait_until(fn ->
        Process.info(task.pid, :current_function) == {:current_function, {:gen, :do_call, 4}}
      end)

      assert Connection.unsubscribe(conn2, "nope") == {:error, :unknown_sub}
    end

    steer = Task.async(fn -> Connection.steer(conn2, "s1", "hold") end)
    sync_call.(steer)

    for n <- 3..17 do
      id = Integer.to_string(n)
      abort = Task.async(fn -> Connection.abort(conn2, "s1") end)
      sync_call.(abort)
      send(server2, {:reply, id})
      assert Task.await(abort) == :ok
    end

    assert Connection.abort(conn2, "s1") == {:error, :busy}
    assert Connection.unsubscribe(conn2, "x") == {:error, :busy}
    :erlang.resume_process(w2)
    Task.shutdown(steer, :brutal_kill)
  end

  test "server close ends the connection with its code and cancels waiting requests" do
    for {call, action, code} <- [
          {&Connection.steer(&1, "s1", "x"), server_frame(1, 8, <<4408::16>>), 4408},
          {&Connection.abort(&1, "s1"), :close, nil},
          {&Connection.abort(&1, "s1"), server_frame(1, 8, ""), 1000}
        ] do
      {conn, ref} =
        fake(fn socket ->
          _req = client_frame(socket)

          if action == :close,
            do: :gen_tcp.close(socket),
            else: :ok = :gen_tcp.send(socket, action)
        end)

      assert call.(conn) == {:error, :closed}
      assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:closed, ^code}}}
    end

    test = self()

    for op <- [:start, :resume] do
      {conn, ref} =
        fake(fn socket ->
          %{"op" => _open} = client_frame(socket)
          send(test, {:asked, op, self()})
          receive do: (:close -> :gen_tcp.close(socket))
        end)

      opener = Task.async(fn -> apply(Connection, op, [conn, [cwd: "/repo"]]) end)
      assert_receive {:asked, ^op, server}
      assert [{_id, {_op, {_from, nil}}}] = Map.to_list(:sys.get_state(conn).waiting)
      send(server, :close)
      assert Task.await(opener) == {:error, :closed}
      assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:closed, nil}}}
    end
  end

  test "the connection ends with its owner, and the socket and the writer end with it" do
    test = self()
    port = fake_port(&send(test, {:closed, :gen_tcp.recv(&1, 0, 5_000)}))

    owner =
      spawn(fn ->
        {:ok, conn, _ref} = open(port)
        send(test, {:conn, conn})
        Process.sleep(:infinity)
      end)

    assert_receive {:conn, conn}
    ref = Process.monitor(conn)
    writer_ref = Process.monitor(writer(conn))
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^conn, :normal}
    assert_receive {:DOWN, ^writer_ref, :process, _writer, :killed}
    assert_receive {:closed, {:error, :closed}}

    {conn, _ref} = fake(fn _socket -> :ok end)
    writer_ref = Process.monitor(writer(conn))
    Process.exit(conn, :kill)
    assert_receive {:DOWN, ^writer_ref, :process, _writer, :killed}
  end

  @tag :slow
  @tag timeout: 120_000
  test "a queue_dropped at its bound passes: 64 texts of 4 MiB" do
    text = String.duplicate("é", div(Helyx.Session.max_text_bytes(), 2))
    messages = for n <- 1..64, do: Message.user(text, %{kind: :product, id: "job-#{n}"})
    messages = Enum.with_index(messages, &%{&1 | id: "u#{&2}"})

    dropped = %Event{
      type: :queue_dropped,
      session_id: "s1",
      instance_id: "i1",
      turn_id: nil,
      seq: 1,
      data: %{messages: messages}
    }

    {_conn, _ref} =
      subscribed(texts(%{type: "event", sub: "x", event: ServerWire.event(dropped)}))

    assert_receive {:helyx_event, "x", ^dropped}, 60_000
  end

  @tag :slow
  test "server frames over inbound bound pass and write past send timeout closes with no code" do
    {conn, _ref} =
      replies(fn id ->
        <<first::binary-size(1024), rest::binary>> = JSON.encode!(padded_res(id, @max_joined + 1))
        [server_frame(0, 1, first), server_frame(1, 9, "between"), server_frame(1, 0, rest)]
      end)

    assert Connection.start(conn, cwd: "/") == {:ok, "s"}

    {:ok, socket, ws} = connect(fake_port(fn _socket -> :ok end))
    :ok = :inet.setopts(socket, send_timeout: 1_000)
    {:ok, conn, ref} = Connection.open(socket, ws)
    assert Connection.steer(conn, "s1", String.duplicate("a", 16_777_216)) == {:error, :closed}
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:closed, nil}}}
  end

  @tag :slow
  @tag timeout: 60_000
  test "a resume waits for its answer past the old deadline of the client" do
    {conn, ref} =
      fake(fn socket ->
        %{"id" => id, "op" => "resume"} = client_frame(socket)
        Process.sleep(@old_open_ms + 1_000)
        :ok = :gen_tcp.send(socket, text(res(id, %{session: "s1"})))
      end)

    assert Connection.resume(conn, id: "s1") == {:ok, "s1"}
    refute_received {:DOWN, ^ref, _, _, _}
  end

  @tag :slow
  @tag timeout: 60_000
  test "late replies with a duplicate live sub or broken shape break the connection" do
    test = self()
    user = %{Message.user("hi", %{kind: :user, id: nil}) | id: "u1"}
    snap = ServerWire.snapshot(%{snapshot() | messages: [user]})
    broken_snap = update_in(snap["messages"], fn [u] -> [Map.put(u, "usage", "bad")] end)

    cases = [
      {:dup, &Connection.subscribe(&1, "s1"), &sub_ok/1, true},
      {:steer, &Connection.steer(&1, "s1", "x"), &text(%{type: "res", id: &1, ok: "yes"}), false},
      {:snap, &Connection.subscribe(&1, "s1"), &text(res(&1, %{sub: "x", snapshot: broken_snap})),
       false}
    ]

    tasks =
      for {tag, request, reply, pre_sub?} <- cases do
        {conn, ref} =
          fake(fn socket ->
            send(test, {:server, tag, self()})
            if pre_sub?, do: :ok = :gen_tcp.send(socket, sub_ok(client_frame(socket)["id"]))
            %{"id" => id} = client_frame(socket)
            receive do: (:late -> :ok)
            :ok = :gen_tcp.send(socket, reply.(id))
          end)

        assert_receive {:server, ^tag, server}
        if pre_sub?, do: assert({:ok, %Snapshot{}, "x"} = Connection.subscribe(conn, "s1"))
        {conn, ref, server, Task.async(fn -> request.(conn) end)}
      end

    for {conn, ref, server, task} <- tasks do
      assert Task.await(task, 30_000) == {:error, :timeout}
      send(server, :late)
      assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, :broken}}
    end
  end
end
