defmodule Helyx.Transport.WebSocketTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Helyx.Test.Secret, only: [refute_secret: 2]

  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Sessions
  alias Helyx.Test.Events
  alias Helyx.Test.Idle
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Connection, Frame, Gate, Ops, Outbound}

  @doc_path Path.expand("../../../../../docs/features/wire-protocol.md", __DIR__)
  # Margins for idle checks, deadline timers, and shutdown timings under load.
  @load_ms 1_000
  @load_stop_ms 5_000

  describe "protocol contracts and options" do
    test "schema fingerprint, Frame 1 MiB parts, Ops deadlines, idle/outbound/Gate bounds" do
      [_, rest] = String.split(File.read!(@doc_path), "<!-- wire-schema:start -->\n")
      [schema, _] = String.split(rest, "<!-- wire-schema:end -->")
      digest = Base.encode16(:crypto.hash(:sha256, schema), case: :lower)
      assert digest == WebSocket.schema_sha256()
      assert String.starts_with?(schema, "```text\nprotocol #{WebSocket.protocol()}\n")

      # Exactly 1 MiB goes whole; > 1 MiB splits into < 1 MiB parts that rejoin identically.
      assert [json] = Frame.encode(%{"t" => String.duplicate("a", 1_048_576 - 8)})
      assert IO.iodata_length(json) == 1_048_576
      over = %{"type" => "x", "t" => String.duplicate("é", 1_048_576)}
      texts = parts(over)
      assert length(texts) == 3 and Enum.all?(texts, &(byte_size(&1) < 1_048_576))

      assert Enum.reduce(texts, nil, fn text, acc ->
               case Frame.decode(text, acc) do
                 {:more, next} -> next
                 {:joined, frame} -> frame
               end
             end) == over

      # Abort covers two hands releases, armed idle close kill, and 1s margin; stop adds shutdown.
      abort =
        2 * Helyx.Session.Hands.State.release_ms() +
          Helyx.Session.Server.State.provider_close_ms() + 1_000

      assert Ops.deadline("abort") == abort
      stop_deadline = Ops.deadline("stop")
      assert is_integer(stop_deadline)
      assert stop_deadline >= abort + Helyx.Session.Server.Stop.shutdown_ms()
      # Authority adds 5s to sessions.saved and gives hub.* 6s; start/resume have no wire limit.
      assert Ops.deadline("sessions.saved", true) == Ops.deadline("sessions.saved") + 5_000
      assert Ops.deadline("sessions.saved", true) == 15_000
      assert Ops.deadline("hub.me", true) == 6_000
      assert Ops.deadline("set_model", true) == Ops.deadline("set_model")
      assert Ops.deadline("subscribe") == 5_000
      assert Ops.deadline("start") == :infinity
      assert Ops.deadline("resume") == :infinity
      assert {:ok, _session, [tail: 200]} = Ops.subscribe_params(:core, %{"session" => "s"})

      # 45s idle closes 4408; outbound closes 4408 past 64 MiB; closed Gate rejects new callers.
      now = System.monotonic_time(:millisecond)

      assert {:stop, {:shutdown, :closed}, 4408, _state} =
               Connection.handle_info(:idle, %{last_in: now - 45_000})

      assert {:ok, _state} = Connection.handle_info(:idle, %{last_in: now - 45_000 + @load_ms})
      out = Outbound.new(self())
      frame = %{"type" => "x"}
      size = IO.iodata_length(JSON.encode_to_iodata!(frame))
      :atomics.put(out.bytes, 1, 67_108_864)
      assert :ok = Outbound.add(out, frame)
      assert_received {:out, _texts, ^size}
      assert :full = Outbound.add(out, frame)
      assert_received {:close, 4408}
      # Accepted frame is drained; the :full add's bytes remain until the connection closes.
      Outbound.taken(out, 67_108_864 + size)
      assert :atomics.get(out.bytes, 1) == size
      {:ok, gate} = Gate.start_link(64)
      assert :ok = Gate.enter(gate)
      assert Gate.close(gate) == [self()]
      assert :full = Task.await(Task.async(fn -> Gate.enter(gate) end))
    end

    test "start options validate token/origins and warn on plain ws:// outside loopback" do
      for {opts, err} <- [
            {[ip: {0, 0, 0, 0}], :token_required},
            {[token: 7], :invalid_options},
            {[token: ""], :invalid_options},
            {[origins: "https://a.example"], :invalid_options},
            {[origins: [:a]], :invalid_options}
          ] do
        assert {:error, ^err} = WebSocket.start_link([core: :none, port: 0] ++ opts)
      end

      # Same checks through child_spec/1, which wraps the token in a closure.
      for {opts, err} <- [{[token: 7], :invalid_options}, {[token: nil], :token_required}] do
        %{start: {mod, fun, [args]}} =
          WebSocket.child_spec([core: :none, port: 0, ip: {0, 0, 0, 0}] ++ opts)

        assert {:error, ^err} = apply(mod, fun, [args])
      end

      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Fake]})

      start_ws = fn id, opts ->
        capture_log(fn ->
          start_supervised!({WebSocket, [core: core, port: 0] ++ opts}, id: id)
        end)
      end

      refute start_ws.(:ws_lo, ip: {127, 0, 0, 1}) =~ "plain ws://"
      log = start_ws.(:ws_any, ip: {0, 0, 0, 0}, token: "secret")
      assert log =~ "plain ws://" and log =~ "unencrypted" and log =~ "TLS"
      refute log =~ "--public"
    end
  end

  describe "the upgrade" do
    setup context, do: serve(context, origins: ["https://app.example"])

    test "origin allowlist, refused upgrades, and HTTP/2 close without logging payloads",
         %{port: port} do
      assert {:http, 403} = Client.upgrade(port, [{"origin", "https://evil.example"}])
      assert {:ok, s1} = Client.upgrade(port, [{"origin", "https://app.example"}])
      assert {:ok, s2} = Client.upgrade(port)
      Enum.each([s1, s2], &:gen_tcp.close/1)

      # Bytes after a refused upgrade would otherwise be parsed as the next HTTP request.
      hello = JSON.encode!(Map.put(Client.hello(nil, nil), "proof", "fake"))
      next = [Client.text_frame(hello), "\r\n"]

      for {version, origin, after_bytes} <- [
            {13, "https://evil.example", next},
            {12, "https://app.example", next},
            {13, "https://evil.example", []}
          ] do
        req = Client.upgrade_request([{"origin", origin}], version)

        log =
          capture_log(fn ->
            assert [_status] = Regex.scan(~r"HTTP/1.1 ", raw_exchange(port, [req, after_bytes]))
          end)

        refute log =~ "Bandit.HTTPError"
      end

      # HTTP/2 preface + empty SETTINGS + unknown frame type closes without logging bytes.
      h2 = [
        "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
        <<0::24, 4, 0, 0::32>>,
        <<6::24, 0x2A, 0, 0::32, "secret">>
      ]

      refute capture_log(fn -> assert raw_exchange(port, h2) == "" end) =~ "secret"
    end

    test "the 65th connection gets 503 and closes at once, and a closed one frees its place",
         %{port: port} do
      sockets = for _ <- 1..64, do: elem(Client.upgrade(port), 1)
      hello = JSON.encode!(Map.put(Client.hello(nil, nil), "proof", "fake"))
      payload = [Client.upgrade_request([]), Client.text_frame(hello), "\r\n"]

      log =
        capture_log(fn ->
          body = raw_exchange(port, payload)
          assert ["HTTP/1.1 503"] = List.flatten(Regex.scan(~r"HTTP/1.1 \d+", body))
        end)

      refute log =~ "Bandit.HTTPError"
      :gen_tcp.close(hd(sockets))
      Events.wait_until(fn -> match?({:ok, _}, Client.upgrade(port)) end)
    end
  end

  describe "the hello" do
    setup context, do: serve(context, token: "secret")

    test "handshake validates nonces, proofs, protocol mismatch, and pre-welcome frames",
         %{core: core, port: port} do
      # Challenges are 32 distinct random bytes; proof from open c1 is rejected on c2 with 4401.
      {c1, c2} = {elem(Client.upgrade(port), 1), elem(Client.upgrade(port), 1)}
      nonces = [n1, n2] = Enum.map([c1, c2], &Client.challenge/1)
      assert n1 != n2

      assert [<<_::binary-size(32)>>, <<_::binary-size(32)>>] =
               Enum.map(nonces, &Base.decode64!/1)

      stale = Client.proof(n1, "secret")
      Client.send_frame(c2, Map.put(Client.hello(n2, nil), "proof", stale))
      assert {:close, 4401} = Client.recv(c2)
      Enum.each([c1, c2], &:gen_tcp.close/1)

      # Valid token opens; a second hello closes 4400; closure token starts under supervisor.
      socket = Client.open(port, "secret")
      Client.send_frame(socket, Client.hello(nonce(), "secret"))
      assert {:close, 4400} = Client.recv(socket)
      :gen_tcp.close(socket)
      opts = [core: core, port: 0, token: fn -> "closed" end]
      transport = start_supervised!({WebSocket, opts}, id: :closure)
      :gen_tcp.close(Client.open(WebSocket.port(transport), "closed"))

      # Protocol mismatch is refused with 4426 before proof verification.
      proto = WebSocket.protocol()
      refused = %{"type" => "refused", "code" => "protocol", "server_protocol" => proto}

      assert_hello_close(port, 4426, fn sock, n ->
        Client.send_frame(sock, %{Client.hello(n, nil) | "protocol" => 1})
        assert {:frame, refused} == Client.recv(sock)
      end)

      # Missing, wrong, non-string, stale-nonce, or wrong-case proof closes 4401.
      proof_builders =
        [&Client.hello(&1, nil), &Client.hello(&1, "secreT")] ++
          for(p <- ["wrong", 7, stale], do: &Map.put(Client.hello(&1, nil), "proof", p))

      for build <- proof_builders,
          do: assert_hello_close(port, 4401, &Client.send_frame(&1, build.(&2)))

      # Pre-welcome req, bad protocol, part hello, trailing bytes, bad JSON, binary -> 4400.
      hello = Map.put(Client.hello(nil, nil), "proof", "fake")
      [hello_part | _] = parts(Map.put(hello, "pad", String.duplicate("p", 1_048_576)))
      req_frame = %{"type" => "req", "id" => "1", "op" => "x", "params" => %{}}
      data = Base.encode64(JSON.encode!(hello))
      one_part = %{"type" => "part", "n" => 0, "last" => true, "data" => data}
      bad_protos = for p <- [-1, 2.0, "2"], do: %{hello | "protocol" => p}

      for frame <- [req_frame, one_part | bad_protos],
          do: assert_hello_close(port, 4400, fn sock, _ -> Client.send_frame(sock, frame) end)

      bad_texts = [{JSON.encode!(hello) <> " x", 1}, {hello_part, 1}, {"{", 1}, {"{}", 2}]

      for {text, op} <- bad_texts,
          do: assert_hello_close(port, 4400, fn sock, _ -> Client.send_text(sock, text, op) end)
    end

    test "a bad frame around the hello logs nothing that holds its bytes",
         %{port: port, transport: transport} do
      # Invalid UTF-8; stray continuation; unknown opcode; text after empty non-final cont.
      packets = [
        {&Client.text_frame(binary_part(&1, 0, byte_size(&1) - 2) <> <<0xFF, ?", ?}>>), 4400},
        {&[Client.text_frame(&1), Client.masked_frame(1, 0, "")], 1002},
        {&[Client.text_frame(&1), Client.masked_frame(1, 3, "")], 1002},
        {&[Client.masked_frame(0, 1, &1), Client.masked_frame(0, 0, ""), Client.text_frame("")],
         1002}
      ]

      for {packet, code} <- packets do
        {:ok, socket} = Client.upgrade(port)
        hello = JSON.encode!(Client.hello(Client.challenge(socket), "secret"))
        [connection] = connections(transport)
        ref = Process.monitor(connection)

        log =
          capture_log(fn ->
            :ok = :gen_tcp.send(socket, packet.(hello))
            assert_receive {:DOWN, ^ref, :process, ^connection, _reason}
          end)

        assert {:close, ^code} = Client.until_close(socket)
        :gen_tcp.close(socket)
        refute log =~ inspect(connection)
        refute log =~ "deserializing"
      end
    end

    @tag :slow
    test "no hello within 5,000 ms closes with 4401", %{port: port} do
      {:ok, socket} = Client.upgrade(port)
      Client.challenge(socket)
      assert {:close, 4401} = Client.recv(socket)
    end
  end

  # Logger handler forwarding raw events (including metadata) to the test process.
  def log(event, %{config: %{test: pid}}), do: send(pid, {:log_event, event})

  test "extension errors, TLS packets, fragment crashes, and process states hide secrets",
       context do
    token = "token-" <> Base.encode16(:crypto.strong_rand_bytes(16))
    id = :"wire_log_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(id, __MODULE__, %{config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
    %{port: port, transport: transport} = serve(context, token: token)

    # 1. Malformed extension returns 400 without logging the trailing zero-masked frame.
    ext_hello = Client.hello(nonce(), "x")
    ext_req = Client.upgrade_request([{"sec-websocket-extensions", ";"}])
    ext_frame = Client.masked_frame(1, 1, JSON.encode!(ext_hello), <<0::32>>)
    capture_log(fn -> assert "HTTP/1.1 400" <> _ = raw_exchange(port, [ext_req, ext_frame]) end)
    {:messages, messages} = Process.info(self(), :messages)

    for {:log_event, event} <- messages do
      text = full_inspect(event)
      refute text =~ ext_hello["proof"]
      refute_secret(text, token)
    end

    # 2. A TLS record on the clear channel logs plug options with the key in a closure.
    tls_sock = tcp(port)

    capture_log(fn ->
      :ok = :gen_tcp.send(tls_sock, <<22, 3, 1>>)
      assert_logged(["looks like TLS", "Helyx.Transport.WebSocket, %{", "#Function<"], token)
    end)

    :gen_tcp.close(tls_sock)
    Events.wait_until(fn -> connections(transport) == [] end)

    # 3. Socket error crash report holds buffered fragment proof, never the token or key.
    {:ok, frag_sock} = Client.upgrade(port)
    %{"proof" => proof} = hello = Client.hello(Client.challenge(frag_sock), token)
    :ok = :gen_tcp.send(frag_sock, Client.masked_frame(0, 1, JSON.encode!(hello), <<0::32>>))
    [connection] = connections(transport)
    Events.wait_until(fn -> inspect(:sys.get_state(connection), limit: :infinity) =~ proof end)
    {raw_socket, _state} = :sys.get_state(connection)

    capture_log(fn ->
      send(connection, {:tcp_error, raw_socket.socket, :etimedout})
      assert_logged([proof], token)
    end)

    :gen_tcp.close(frag_sock)
    Events.wait_until(fn -> connections(transport) == [] end)

    # 4. Every supervisor/gen process state and child_spec hold the key only in a closure.
    open_sock = Client.open(port, token)
    assert %{"ok" => true} = req(open_sock, "sessions.live")
    spec = WebSocket.child_spec(core: :core, port: 0, token: token)
    text = full_inspect({tree_states(transport), spec})
    assert text =~ "Helyx.Transport.WebSocket.Connection" and text =~ "#Function<"
    refute_secret(text, token)
    :gen_tcp.close(open_sock)
  end

  test "providers.list gives each provider plugin with its kind, availability, and models",
       context do
    defmodule ReasonProvider do
      @behaviour Helyx.Provider
      @impl true
      def id, do: "reason-harness"
      @impl true
      def init(_, _, _), do: {:error, :unused}
      @impl true
      def request(_, _, state), do: {:ok, [], state}
      @impl true
      def info(_, state), do: {:ok, [], state}
      def status, do: %{kind: :harness, available: false, models: [], reason: :unauthenticated}
    end

    plugins = [Fake, Helyx.Provider.Codex, Helyx.Provider.OpenAI, ReasonProvider]
    %{port: port} = serve(context, [], plugins: plugins)

    assert %{
             "ok" => true,
             "result" => %{"providers" => [fake, codex, openai, openrouter, reported]}
           } = req(Client.open(port), "providers.list")

    assert fake == %{
             "id" => "fake",
             "kind" => "api",
             "available" => true,
             "models" => [],
             "model_info" => []
           }

    assert %{
             "id" => "codex",
             "kind" => "harness",
             "available" => available,
             "models" => codex_models,
             "model_info" => [codex_first | _] = codex_info
           } = codex

    assert codex_models != [] and codex_models == Enum.sort(codex_models)
    assert Enum.map(codex_info, & &1["id"]) == codex_models

    assert %{
             "display_name" => _,
             "billing" => "unknown",
             "context_window" => _,
             "effort_levels" => ["low", "medium", "high", "xhigh"],
             "default_effort" => "medium",
             "legacy" => legacy
           } = codex_first

    assert is_boolean(legacy) and Enum.any?(codex_info, &(&1["legacy"] == false))
    has_bins = System.find_executable("codex") != nil and System.find_executable("perl") != nil
    assert available == has_bins

    assert %{
             "id" => "openai",
             "kind" => "api",
             "available" => oa_ok,
             "models" => oa_models,
             "model_info" => [oa_first | _]
           } = openai

    assert is_boolean(oa_ok) and oa_models != [] and oa_models == Enum.sort(oa_models)
    assert %{"billing" => "api", "effort_levels" => [], "default_effort" => nil} = oa_first
    assert %{"id" => "openrouter", "kind" => "api", "models" => or_models} = openrouter
    assert or_models == Enum.sort(or_models)

    assert %{
             "id" => "reason-harness",
             "kind" => "harness",
             "available" => false,
             "models" => [],
             "model_info" => [],
             "reason" => "unauthenticated"
           } = reported
  end

  describe "requests" do
    setup context, do: serve(context)

    test "tokenless hello, session lifecycle, actors, stop reports, and bad_params",
         %{core: core, port: port} do
      # A server without a token accepts any proof value.
      protocol = WebSocket.protocol()

      for proof <- ["fake", 7, %{}] do
        {:ok, sock} = Client.upgrade(port)
        hello = Map.put(Client.hello(Client.challenge(sock), nil), "proof", proof)
        Client.send_frame(sock, hello)
        assert {:frame, %{"type" => "welcome", "protocol" => ^protocol}} = Client.recv(sock)
        :gen_tcp.close(sock)
      end

      socket = Client.open(port)
      # Wire has no field for ModelContext on start (#854).
      bad_start = %{"cwd" => File.cwd!(), "model" => "fake/echo", "model_context" => "x"}

      for {op, params} <- [{"abort", %{}}, {"start", bad_start}],
          do: assert(%{"error" => %{"code" => "bad_params"}} = req(socket, op, params))

      id = start_session(socket)
      actor = %{"id" => "u1", "name" => "Ada"}

      bad_actors = [
        %{"id" => "u1"},
        %{"id" => "", "name" => "Ada"},
        "u1",
        %{"id" => 1, "name" => "a"}
      ]

      for bad <- bad_actors do
        params = %{"session" => id, "text" => "hi", "actor" => bad}

        assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
                 req(socket, "prompt", params)
      end

      assert %{"ok" => true} =
               req(socket, "prompt", %{"session" => id, "text" => "hi", "actor" => actor})

      assert %{"result" => %{"snapshot" => %{"messages" => [user | _]}}} =
               req(socket, "subscribe", %{"session" => id})

      assert %{"role" => "user", "actor" => ^actor, "origin" => %{"kind" => "user"}} = user

      assert %{
               "ok" => true,
               "result" => %{"sessions" => [%{"id" => ^id, "model" => "fake/echo"}]}
             } = req(socket, "sessions.live")

      assert %{"ok" => true} = req(socket, "stop", %{"session" => id})

      assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
               req(socket, "abort", %{"session" => id})

      # The wire omits the stop report even when a handle is unreleased (#752).
      id2 = start_session(socket)
      hands = :sys.get_state(Session.pid(%Session{id: id2, core: core})).hands
      :sys.replace_state(hands, &%{&1 | unconfirmed: [:held]})
      assert %{"ok" => true, "result" => result} = req(socket, "stop", %{"session" => id2})
      assert result == %{}
      :gen_tcp.close(socket)
    end

    test "pipelined close, duplicate in-flight ids, and connection crashes enforce close codes",
         %{port: port, core: core, transport: transport} do
      {:ok, session} = Sessions.start(core, cwd: File.cwd!(), model: "fake/echo")
      pid = Session.pid(session)
      params = %{"session" => session.id}
      abort = %{"type" => "req", "id" => "1", "op" => "abort", "params" => params}

      # 1. A bad frame stops the connection before any following frame in the same TCP packet.
      s1 = Client.open(port)
      :ok = :sys.suspend(pid)
      :ok = :gen_tcp.send(s1, [Client.text_frame("{"), Client.text_frame(JSON.encode!(abort))])
      assert {:close, 4400} = Client.recv(s1)
      :gen_tcp.close(s1)
      Events.wait_until(fn -> connections(transport) == [] end)
      assert {:messages, []} = Process.info(pid, :messages)
      :ok = :sys.resume(pid)

      # 2. Reusing an in-flight request id closes with 4400.
      s2 = Client.open(port)
      :erlang.suspend_process(pid)
      Client.send_frame(s2, abort)
      Client.send_frame(s2, abort)
      assert {:close, 4400} = Client.recv(s2)
      :gen_tcp.close(s2)
      :erlang.resume_process(pid)
      Events.wait_until(fn -> connections(transport) == [] end)

      # 3. An unhandled message crashes the connection with 1011.
      s3 = Client.open(port)
      [connection] = connections(transport)

      capture_log(fn ->
        send(connection, :bug)
        assert {:close, 1011} = Client.until_close(s3)
      end)

      :gen_tcp.close(s3)
    end

    test "inbound parts, frame, fragment, integer-length, and value-count bounds enforce limits",
         %{port: port} do
      # Parts: UTF-8 split across 786,000 bytes, 25 MiB exact/under pass, >25 MiB closes 4413.
      ps = Client.open(port)

      utf8_json =
        Enum.find_value(0..1, fn pad ->
          text = String.duplicate("a", 700_000 + pad) <> String.duplicate("é", 300_000)
          json = req_json("1", "prompt", %{"session" => "none", "text" => text})
          if not String.valid?(binary_part(json, 0, 786_000)), do: json
        end)

      for part <- parts(JSON.decode!(utf8_json)), do: Client.send_text(ps, part)
      assert %{"error" => %{"code" => "session_not_found"}} = Client.res(ps, "1")

      for {size, id} <- [{26_214_400, "at"}, {26_214_399, "under"}] do
        for part <- Client.parts(pad_req(id, size)), do: Client.send_text(ps, part)
        assert %{"ok" => true} = Client.res(ps, id)
      end

      # 33 pieces = 25,938,000 bytes; the 34th exceeds 26,214,400 bytes.
      piece = Base.encode64(String.duplicate("x", 786_000))
      part = &%{"type" => "part", "n" => &1, "last" => false, "data" => piece}
      for n <- 0..33, do: Client.send_frame(ps, part.(n))
      assert {:close, 4413} = Client.recv(ps)
      :gen_tcp.close(ps)

      # Integer chars (1,024), value count (65,536), single frame (1 MiB), fragments (1 MiB).
      zeros = &"[#{Enum.join(List.duplicate("0", &1), ",")}]"
      nines = &String.duplicate("9", &1)
      at = req_json("1")
      pad = String.duplicate(" ", 1_048_576 - byte_size(at))

      # Value-count envelope uses 11 values before array items (11 + 65,525 = 65,536).
      # {close code, passing {id, text} pairs, sender of the first payload over the bound}
      text_bounds = [
        {4400,
         [
           {"at", extra_req("at", ~s("n":#{nines.(1_024)}))},
           {"under", extra_req("under", ~s("n":-#{nines.(1_022)}))}
         ], &Client.send_text(&1, extra_req("over", ~s("n":-#{nines.(1_024)})))},
        {4400,
         [
           {"at", extra_req("at", ~s("v":#{zeros.(65_525)}))},
           {"under", extra_req("under", ~s("v":#{zeros.(65_524)}))}
         ], &Client.send_text(&1, extra_req("over", ~s("v":#{zeros.(65_526)})))},
        {
          1009,
          [{"1", pad_req("1", 1_048_576)}, {"2", pad_req("2", 1_048_575)}],
          # Header only so close arrives before unread payload could reset the socket.
          &:gen_tcp.send(&1, <<0x81, 1::1, 127::7, 1_048_577::64, 0::32>>)
        }
      ]

      for {code, ok_pairs, fail_send} <- text_bounds do
        sock = Client.open(port)

        for {id, text} <- ok_pairs do
          Client.send_text(sock, text)
          assert %{"ok" => true} = Client.res(sock, id)
        end

        fail_send.(sock)
        assert {:close, ^code} = Client.recv(sock)
        :gen_tcp.close(sock)
      end

      frag_sock = Client.open(port)
      Client.send_fragments(frag_sock, [at, pad])
      assert %{"ok" => true} = Client.res(frag_sock, "1")
      Client.send_fragments(frag_sock, [at, pad <> " "])
      assert {:close, 1009} = Client.recv(frag_sock)
      :gen_tcp.close(frag_sock)
    end
  end

  @tag :tmp_dir
  test "saved mtime, running-turn search/aside/handoff, and in-flight idle reload vs crash",
       %{tmp_dir: dir} = context do
    %{core: core, port: port} = serve(context, [], sessions_dir: dir)
    socket = Client.open(port)

    # Pre-1970 saved session is clamped to mtime 0; unknown id without file fails cleanly.
    old_id = Session.Id.new()
    opts = [now: -86_400]
    {:ok, h} = Helyx.Test.SessionFile.create(core, old_id, "/repo", "fake/echo", nil, opts)
    Helyx.Test.SessionFile.append_message(h, Helyx.Message.user("old"), opts)

    assert %{"ok" => true, "result" => %{"items" => [%{"id" => ^old_id, "mtime" => 0}]}} =
             req(socket, "sessions.saved")

    assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
             req(socket, "prompt", %{"session" => "zzzzzzzzzzzz", "text" => "hi"})

    # Search, aside, and handoff read the saved transcript while the turn remains blocked.
    _holder = block_holder(core, "block", 2)
    id = start_session(socket, "fake/block")
    prompt = %{"session" => id, "text" => "fix the flaky test"}
    assert %{"ok" => true} = req(socket, "prompt", prompt)
    assert_receive {:blocked, ^id}

    assert %{"ok" => true, "result" => %{"items" => [%{"id" => ^id, "snippet" => snippet}]}} =
             req(socket, "sessions.search", %{"query" => "flaky"})

    assert snippet =~ "fix the flaky test"
    aside = %{"session" => id, "text" => "which test?", "model" => "fake/echo"}
    assert %{"ok" => true, "result" => %{"text" => answer}} = req(socket, "session.aside", aside)
    assert answer =~ "fix the flaky test"
    handoff = %{"session" => id, "goal" => "only the auth test", "model" => "fake/echo"}

    assert %{"ok" => true, "result" => %{"prompt" => draft, "source_session" => ^id}} =
             req(socket, "session.handoff", handoff)

    assert draft =~ "only the auth test"
    assert [%{id: ^id, status: :running}] = Sessions.list_live(core)

    send_async = fn sid ->
      Task.async(fn -> req(socket, "prompt", %{"session" => sid, "text" => "again"}) end)
    end

    # Idle timer queued ahead of prompt causes idle shutdown; wire reloads and retries once.
    id1 = start_session(socket, "fake/block")
    s1 = %Session{id: id1, core: core}
    Idle.arm_timer(s1)
    pid1 = Session.pid(s1)
    ref = Process.monitor(pid1)
    :sys.suspend(pid1)
    wait_queue(pid1, 1)
    req1 = send_async.(id1)
    wait_queue(pid1, 2)
    :sys.resume(pid1)
    assert_receive {:DOWN, ^ref, :process, ^pid1, {:shutdown, :idle}}
    assert %{"ok" => true} = Task.await(req1)
    assert_receive {:blocked, ^id1}

    # A crash with the prompt in the mailbox may have taken it; no reload or retry happens.
    id2 = start_session(socket, "fake/block")
    s2 = %Session{id: id2, core: core}
    pid2 = Session.pid(s2)
    :sys.suspend(pid2)
    req2 = send_async.(id2)
    wait_queue(pid2, 1)
    Process.exit(pid2, :kill)
    assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} = Task.await(req2)
    assert Session.pid(s2) == nil
  end

  # A prompt reloads an idle-unloaded session; subscribe does not (docs/features/idle-unload.md).
  @tag :tmp_dir
  test "a prompt to a session that stopped for idleness loads it, and a subscribe does not",
       %{tmp_dir: dir} = context do
    core_opts = [sessions_dir: dir, idle_stop_ms: Idle.idle_ms()]
    %{core: core, port: port} = serve(context, [], core_opts)
    _holder = block_holder(core, "block")
    socket = Client.open(port)
    id = start_session(socket, "fake/block")
    Events.wait_until(fn -> Sessions.list_live(core) == [] end)

    assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
             req(socket, "subscribe", %{"session" => id})

    assert %{"ok" => true} = req(socket, "prompt", %{"session" => id, "text" => "again"})
    assert_receive {:blocked, ^id}
    assert Enum.any?(Sessions.list_live(core), &(&1.id == id))
  end

  test "shutdown closes stalled header reads at once with 1000, and gate crash stops listener",
       context do
    %{core: core, port: port, transport: transport} = serve(context)
    client = Client.open(port)

    # Reproduction of #793: stalled header reads previously held shutdown for 15s per group.
    stalled =
      for _ <- 1..2 do
        socket = tcp(port)
        :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nHost: x\r\n")
        socket
      end

    bandit = inner_child(transport, :listener)

    # Wait until both sockets are blocked in header read, not before receiving any bytes.
    Events.wait_until(fn ->
      {:ok, pids} = ThousandIsland.connection_pids(bandit)
      Enum.count(pids, &in_headers?/1) == 2
    end)

    started = System.monotonic_time(:millisecond)
    :ok = stop_supervised!(WebSocket)
    assert System.monotonic_time(:millisecond) - started < @load_stop_ms
    assert {:close, 1000} = Client.until_close(client)

    for socket <- stalled do
      assert {:error, reason} = :gen_tcp.recv(socket, 0, 1_000)
      assert reason in [:closed, :econnreset]
    end

    # A gate crash brings down the transport supervisor and its listener.
    t2 = start_supervised!({WebSocket, core: core, port: 0}, id: :ws_gate_crash)
    port2 = WebSocket.port(t2)
    ref = Process.monitor(t2)
    Process.exit(inner_child(t2, Gate), :kill)
    assert_receive {:DOWN, ^ref, :process, ^t2, _reason}
    assert {:error, :econnrefused} = :gen_tcp.connect(~c"127.0.0.1", port2, [])
  end

  @tag :tmp_dir
  test "sessions start, persist, search, and resume without a cwd; fs tools and harnesses refuse cleanly",
       %{tmp_dir: dir} = context do
    %{core: core, port: port} = serve(context, [], sessions_dir: dir)
    socket = Client.open(port)

    assert %{"ok" => true, "result" => %{"session" => s1}} =
             req(socket, "start", %{"model" => "fake/echo"})

    assert %{"ok" => true, "result" => %{"session" => s2}} =
             req(socket, "start", %{"cwd" => nil, "model" => "fake/echo"})

    assert %{"ok" => true, "result" => %{"sessions" => live}} = req(socket, "sessions.live")
    assert Enum.find(live, &(&1["id"] == s1))["cwd"] == nil
    assert Enum.find(live, &(&1["id"] == s2))["cwd"] == nil

    assert %{"ok" => true} =
             req(socket, "prompt", %{"session" => s1, "text" => "unique-nocwd-needle"})

    Events.wait_until(fn ->
      %{"ok" => true, "result" => %{"sessions" => current}} = req(socket, "sessions.live")
      Enum.find(current, &(&1["id"] == s1))["status"] == "idle"
    end)

    assert %{"ok" => true} = req(socket, "stop", %{"session" => s1})

    assert %{"ok" => true, "result" => %{"items" => saved}} = req(socket, "sessions.saved")
    assert Enum.find(saved, &(&1["id"] == s1))["cwd"] == nil

    assert %{"ok" => true, "result" => %{"items" => [hit]}} =
             req(socket, "sessions.search", %{"query" => "unique-nocwd-needle"})

    assert hit["id"] == s1 and hit["cwd"] == nil

    assert %{"ok" => true, "result" => %{"session" => ^s1}} = req(socket, "resume", %{"id" => s1})
    assert %{"ok" => true, "result" => %{"sessions" => live_after}} = req(socket, "sessions.live")
    assert Enum.find(live_after, &(&1["id"] == s1))["cwd"] == nil

    # Filesystem tools and CLI harnesses fail cleanly when cwd is nil; inline tools/context/hooks work.
    for {mod, args} <- [
          {Helyx.Tool.Read, %{"path" => "a.txt"}},
          {Helyx.Tool.Write, %{"path" => "a.txt", "content" => "x"}},
          {Helyx.Tool.Edit, %{"path" => "a.txt", "old_text" => "a", "new_text" => "b"}},
          {Helyx.Tool.Find, %{"pattern" => "*"}},
          {Helyx.Tool.Grep, %{"pattern" => "x"}},
          {Helyx.Tool.Bash, %{"command" => "echo hi"}},
          {Helyx.Tool.RenderHTML, %{"title" => "Card", "path" => "index.html"}}
        ] do
      assert {:error, msg} = mod.run(args, nil)
      assert msg =~ "working directory"
    end

    assert {:ok, _, _} =
             Helyx.Tool.RenderHTML.run(%{"html" => "<p>ok</p>", "title" => "Card"}, nil)

    built =
      Helyx.ModelContext.Default.build(%{messages: [], system: "hi", tools: []},
        cwd: nil,
        home: dir,
        model: %Helyx.ModelRef{provider: "fake", model: "echo"},
        session_id: s1
      )

    refute built.system =~ "Working directory:"

    assert {:allow, _} =
             Helyx.Hook.Approval.decide(
               %{tool: "custom", arguments: %{}, provider: nil, cwd: nil},
               [repo_root: dir, default: :allow],
               core
             )

    assert {:deny, _} =
             Helyx.Hook.Approval.decide(
               %{tool: "bash", arguments: %{"command" => "ls"}, provider: nil, cwd: nil},
               [repo_root: dir, default: :allow],
               core
             )

    for provider <- [
          Helyx.Provider.ClaudeCode,
          Helyx.Provider.Codex,
          Helyx.Provider.OpenCode,
          Helyx.Provider.Antigravity,
          Helyx.Provider.GrokBuild
        ] do
      assert {:error, msg} = provider.init(self(), %{cwd: nil, session_id: s1}, [])
      assert msg =~ "working directory"
    end
  end

  @tag :slow
  test "a request leaves no deadline timer after its reply", context do
    %{port: port, transport: transport} = serve(context)
    socket = Client.open(port)
    [connection] = connections(transport)
    :erlang.trace(connection, true, [:receive])
    params = %{"session" => "none", "model" => "fake/echo"}
    for _ <- 1..50, do: assert(%{"ok" => false} = req(socket, "set_model", params))

    refute_receive {:trace, ^connection, :receive, {:deadline, _pid, _id}},
                   Ops.deadline("set_model") + @load_ms
  end

  @tag :slow
  test "the server pings every 15,000 ms", context do
    %{port: port} = serve(context)
    assert {:ping, ""} = Client.recv(Client.open(port))
  end

  @tag :slow
  test "connections that do not stop hold the stop 15,000 ms once, in one acceptor group",
       context do
    %{port: port, transport: transport} = serve(context)
    for _ <- 1..3, do: Client.open(port)
    Enum.each(connections(transport), &:erlang.suspend_process/1)
    started = System.monotonic_time(:millisecond)
    :ok = stop_supervised!(WebSocket)
    assert System.monotonic_time(:millisecond) - started < 15_000 + @load_stop_ms
  end

  defp serve(context, opts \\ [], core_opts \\ []) do
    core = :"core_#{System.unique_integer([:positive])}"
    defaults = [name: core, plugins: [Fake, Helyx.Test.Tool.Block]]
    start_supervised!({Helyx.Core, Keyword.merge(defaults, core_opts)})
    transport = start_supervised!({WebSocket, [core: core, port: 0] ++ opts})
    Map.merge(context, %{core: core, port: WebSocket.port(transport), transport: transport})
  end

  defp tcp(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    socket
  end

  defp raw_exchange(port, payload) do
    socket = tcp(port)
    :ok = :gen_tcp.send(socket, payload)
    body = until_closed(socket)
    :gen_tcp.close(socket)
    body
  end

  defp assert_hello_close(port, code, send_fn) do
    {:ok, socket} = Client.upgrade(port)
    send_fn.(socket, Client.challenge(socket))
    assert {:close, ^code} = Client.recv(socket)
    :gen_tcp.close(socket)
  end

  defp req(socket, op, params \\ %{}),
    do: Client.request(socket, "#{System.unique_integer([:positive])}", op, params)

  defp start_session(socket, model \\ "fake/echo") do
    assert %{"ok" => true, "result" => %{"session" => id}} =
             req(socket, "start", %{"cwd" => File.cwd!(), "model" => model})

    id
  end

  defp wait_queue(pid, count) do
    Events.wait_until(fn ->
      Process.info(pid, :message_queue_len) == {:message_queue_len, count}
    end)
  end

  defp req_json(id, op \\ "sessions.live", params \\ %{}),
    do: JSON.encode!(%{"type" => "req", "id" => id, "op" => op, "params" => params})

  defp extra_req(id, field),
    do: ~s({"type":"req","id":"#{id}","op":"sessions.live","params":{},#{field}})

  defp pad_req(id, size) do
    req = req_json(id)
    req <> String.duplicate(" ", size - byte_size(req))
  end

  defp nonce, do: Base.encode64(:crypto.strong_rand_bytes(32))

  defp block_holder(core, model, count \\ 1) do
    holder = :"block_#{System.unique_integer([:positive])}"
    Process.register(self(), holder)
    call = %Helyx.Message.ToolCall{id: "b1", name: "block", arguments: %{"to" => "#{holder}"}}
    :ok = Fake.script(core, model, List.duplicate([call], count))
    holder
  end

  defp tree_states(sup) do
    Enum.flat_map(Supervisor.which_children(sup), fn
      {_, pid, :supervisor, _} when is_pid(pid) -> [:sys.get_state(pid) | tree_states(pid)]
      {_, pid, :worker, _} when is_pid(pid) -> worker_state(pid)
      _restarting -> []
    end)
  end

  defp worker_state(pid) do
    {:dictionary, dict} = Process.info(pid, :dictionary)

    case dict[:"$initial_call"] do
      {m, f, 1} when m == :supervisor or f == :init -> [:sys.get_state(pid)]
      # An acceptor is a plain task; it takes no system message.
      _task -> []
    end
  end

  defp assert_logged(shown, token) do
    assert_receive {:log_event, event}
    text = full_inspect(event)

    if Enum.all?(shown, &String.contains?(text, &1)),
      do: refute_secret(text, token),
      else: assert_logged(shown, token)
  end

  # Inspect both default and :as_strings forms so non-printable binaries are checked either way.
  defp full_inspect(term) do
    opts = [limit: :infinity, printable_limit: :infinity]
    inspect(term, opts) <> inspect(term, [binaries: :as_strings] ++ opts)
  end

  # :read_headers/1 is a private Bandit function.
  defp in_headers?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} -> Enum.any?(stack, &match?({_, :read_headers, 1, _}, &1))
      nil -> false
    end
  end

  defp until_closed(socket, bytes \\ "") do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, more} -> until_closed(socket, bytes <> more)
      {:error, :closed} -> bytes
    end
  end

  defp inner_child(transport, id) do
    {:transport, inner, _, _} = List.keyfind(Supervisor.which_children(transport), :transport, 0)
    {^id, pid, _, _} = List.keyfind(Supervisor.which_children(inner), id, 0)
    pid
  end

  defp connections(transport) do
    {:monitors, monitors} = Process.info(inner_child(transport, Gate), :monitors)
    for {:process, pid} <- monitors, do: pid
  end

  defp parts(frame) do
    [_, _ | _] = list = Frame.encode(frame)
    Enum.map(list, &IO.iodata_to_binary/1)
  end
end
