defmodule Helyx.Transport.WebSocketTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Helyx.Test.Secret, only: [refute_secret: 2]

  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Test.Idle
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Frame, Ops, Outbound}

  @doc_path Path.expand("../../../../../docs/features/wire-protocol.md", __DIR__)

  defp serve(context, opts \\ [], core_opts \\ []) do
    core = :"core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, [name: core, plugins: [Fake, Helyx.Test.Tool.Block]] ++ core_opts}
    )

    transport = start_supervised!({WebSocket, [core: core, port: 0] ++ opts})
    Map.merge(context, %{core: core, port: WebSocket.port(transport), transport: transport})
  end

  defp schema(text) do
    [_, rest] = String.split(text, "<!-- wire-schema:start -->\n")
    [schema, _] = String.split(rest, "<!-- wire-schema:end -->")
    schema
  end

  defp sha256(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  describe "the schema fingerprint" do
    test "the schema of the wire doc has the SHA-256 of the protocol number" do
      schema = schema(File.read!(@doc_path))
      assert sha256(schema) == WebSocket.schema_sha256()
      assert String.starts_with?(schema, "```text\nprotocol #{WebSocket.protocol()}\n")
    end
  end

  describe "the upgrade" do
    setup context, do: serve(context, origins: ["https://app.example"])

    test "an Origin outside the list gets 403, a listed one and none upgrade", %{port: port} do
      assert {:http, 403} = Client.upgrade(port, [{"origin", "https://evil.example"}])
      assert {:ok, _socket} = Client.upgrade(port, [{"origin", "https://app.example"}])
      assert {:ok, _socket} = Client.upgrade(port)
    end

    test "a refused upgrade closes at once, and its hello is not logged", %{port: port} do
      hello = JSON.encode!(Map.put(Client.hello(nil, nil), "proof", "fake"))
      # The bytes after a refusal would be the next HTTP request.
      next = [Client.text_frame(hello), "\r\n"]

      for {version, origin, after_bytes} <- [
            {13, "https://evil.example", next},
            {12, "https://app.example", next},
            {13, "https://evil.example", []}
          ] do
        {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
        request = Client.upgrade_request([{"origin", origin}], version)

        log =
          capture_log(fn ->
            :ok = :gen_tcp.send(socket, [request, after_bytes])
            assert [_status] = Regex.scan(~r"HTTP/1.1 ", until_closed(socket, ""))
          end)

        refute log =~ "Bandit.HTTPError"
      end
    end

    test "an HTTP/2 connection closes, and its frames are not logged", %{port: port} do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

      log =
        capture_log(fn ->
          :ok =
            :gen_tcp.send(socket, [
              "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
              # An empty SETTINGS frame, then a frame of an unknown type.
              <<0::24, 4, 0, 0::32>>,
              <<6::24, 0x2A, 0, 0::32, "secret">>
            ])

          assert "" = until_closed(socket, "")
        end)

      refute log =~ "secret"
    end

    test "the 65th connection gets 503 and closes at once, and a closed one frees its place",
         %{port: port} do
      sockets = for _ <- 1..64, do: elem(Client.upgrade(port), 1)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      # The bytes after a refusal would be the next HTTP request.
      hello = JSON.encode!(Map.put(Client.hello(nil, nil), "proof", "fake"))

      log =
        capture_log(fn ->
          :ok =
            :gen_tcp.send(socket, [Client.upgrade_request([]), Client.text_frame(hello), "\r\n"])

          assert ["HTTP/1.1 503"] =
                   Regex.scan(~r"HTTP/1.1 \d+", until_closed(socket, "")) |> List.flatten()
        end)

      refute log =~ "Bandit.HTTPError"
      :gen_tcp.close(hd(sockets))
      Events.wait_until(fn -> match?({:ok, _}, Client.upgrade(port)) end)
    end
  end

  test "a bind outside loopback needs a token, and a bad token or origin list is refused" do
    assert {:error, :token_required} =
             WebSocket.start_link(core: :none, port: 0, ip: {0, 0, 0, 0})

    for opts <- [[token: 7], [token: ""], [origins: "https://a.example"], [origins: [:a]]] do
      assert {:error, :invalid_options} = WebSocket.start_link([core: :none, port: 0] ++ opts)
    end

    # The same checks through `child_spec/1`, which gives the token in a closure.
    for {opts, error} <- [{[token: 7], :invalid_options}, {[token: nil], :token_required}] do
      %{start: {module, fun, [args]}} =
        WebSocket.child_spec([core: :none, port: 0, ip: {0, 0, 0, 0}] ++ opts)

      assert {:error, ^error} = apply(module, fun, [args])
    end
  end

  test "serving plain ws:// on a non-loopback address logs a warning recommending TLS" do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})

    loopback_log =
      capture_log(fn ->
        start_supervised!({WebSocket, core: core, port: 0, ip: {127, 0, 0, 1}}, id: :ws_loopback)
      end)

    refute loopback_log =~ "plain ws://"

    non_loopback_log =
      capture_log(fn ->
        start_supervised!(
          {WebSocket, core: core, port: 0, ip: {0, 0, 0, 0}, token: "secret"},
          id: :ws_non_loopback
        )
      end)

    assert non_loopback_log =~ "plain ws://"
    assert non_loopback_log =~ "unencrypted"
    assert non_loopback_log =~ "TLS"
    refute non_loopback_log =~ "--public"
  end

  describe "the hello" do
    setup context, do: serve(context, token: "secret")

    test "the proof of the token gets welcome", context do
      assert Client.open(context.port, "secret")
    end

    test "a token that is a closure starts under a supervisor and takes its proof", context do
      opts = [core: context.core, port: 0, token: fn -> "closed" end]
      transport = start_supervised!({WebSocket, opts}, id: :closure)
      assert Client.open(WebSocket.port(transport), "closed")
    end

    test "a missing or wrong proof, or the proof of another nonce, closes with 4401", context do
      {:ok, other} = Client.upgrade(context.port)
      stale = Client.proof(Client.challenge(other), "secret")

      for hello <- [
            &Client.hello(&1, nil),
            &Map.put(Client.hello(&1, nil), "proof", "wrong"),
            &Map.put(Client.hello(&1, nil), "proof", 7),
            &Map.put(Client.hello(&1, nil), "proof", stale),
            &Client.hello(&1, "secreT")
          ] do
        {:ok, socket} = Client.upgrade(context.port)
        hello = hello.(Client.challenge(socket))
        Client.send_frame(socket, hello)
        assert {:close, 4401} = Client.recv(socket)
      end
    end

    test "a second hello closes with 4400", %{port: port} do
      socket = Client.open(port, "secret")
      Client.send_frame(socket, Client.hello(nonce(), "secret"))
      assert {:close, 4400} = Client.recv(socket)
    end

    test "the challenge is 32 random bytes", %{port: port} do
      nonces =
        for _ <- 1..2 do
          {:ok, socket} = Client.upgrade(port)
          Base.decode64!(Client.challenge(socket))
        end

      assert [<<_::binary-size(32)>>, <<_::binary-size(32)>>] = nonces
    end

    test "another protocol number gets refused and 4426, before the proof", %{port: port} do
      {:ok, socket} = Client.upgrade(port)
      # A client of protocol 1 sends no proof; it learns that it must update.
      hello = Client.hello(Client.challenge(socket), nil)
      Client.send_frame(socket, %{hello | "protocol" => 1})

      assert {:frame,
              %{
                "type" => "refused",
                "code" => "protocol",
                "server_protocol" => WebSocket.protocol()
              }} == Client.recv(socket)

      assert {:close, 4426} = Client.recv(socket)
    end

    test "a frame before welcome, a protocol that is not an integer >= 0, bad JSON or a byte after it, or a binary frame closes with 4400",
         %{port: port} do
      hello = Map.put(Client.hello(nil, nil), "proof", "fake")
      [hello_part | _] = parts(Map.put(hello, "pad", String.duplicate("p", 1_048_576)))

      for send <- [
            &Client.send_frame(&1, %{"type" => "req", "id" => "1", "op" => "x", "params" => %{}}),
            &Client.send_frame(&1, %{hello | "protocol" => -1}),
            &Client.send_frame(&1, %{hello | "protocol" => 2.0}),
            &Client.send_frame(&1, %{hello | "protocol" => "2"}),
            # A byte after the JSON value; whitespace passes.
            &Client.send_text(&1, JSON.encode!(hello) <> " x"),
            # A hello as parts: a client that gave no proof gets no buffer.
            &Client.send_text(&1, hello_part),
            &Client.send_frame(&1, %{
              "type" => "part",
              "n" => 0,
              "last" => true,
              "data" => Base.encode64(JSON.encode!(hello))
            }),
            &Client.send_text(&1, "{"),
            &Client.send_text(&1, "{}", 2)
          ] do
        {:ok, socket} = Client.upgrade(port)
        Client.challenge(socket)
        send.(socket)
        assert {:close, 4400} = Client.recv(socket)
      end
    end

    test "a bad frame around the hello logs nothing that holds its bytes", context do
      %{port: port, transport: transport} = context

      # Not UTF-8; a continuation with no frame before it; an unknown opcode;
      # a second text frame after a legal empty non-final continuation.
      for {packet, code} <- [
            {&Client.text_frame(binary_part(&1, 0, byte_size(&1) - 2) <> <<0xFF, ?", ?}>>), 4400},
            {&[Client.text_frame(&1), Client.masked_frame(1, 0, "")], 1002},
            {&[Client.text_frame(&1), Client.masked_frame(1, 3, "")], 1002},
            {&[
               Client.masked_frame(0, 1, &1),
               Client.masked_frame(0, 0, ""),
               Client.text_frame("")
             ], 1002}
          ] do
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

  # A log handler that sends each raw event, metadata too, to the test.
  # A formatter prints less than the event holds.
  def log(event, %{config: %{test: pid}}), do: send(pid, {:log_event, event})

  describe "no log, option, or process state holds the token or the key" do
    setup context do
      token = "token-" <> Base.encode16(:crypto.strong_rand_bytes(16))
      id = :"wire_log_#{System.unique_integer([:positive])}"
      :ok = :logger.add_handler(id, __MODULE__, %{config: %{test: self()}})
      on_exit(fn -> :logger.remove_handler(id) end)
      serve(Map.put(context, :token, token), token: token)
    end

    test "a socket error stops with a crash report that holds a hello in fragments", context do
      {:ok, socket} = Client.upgrade(context.port)
      %{"proof" => proof} = hello = Client.hello(Client.challenge(socket), context.token)
      # The first fragment waits in the fragment buffer of the WebSocket server.
      :ok = :gen_tcp.send(socket, Client.masked_frame(0, 1, JSON.encode!(hello), <<0::32>>))
      [connection] = connections(context.transport)
      Events.wait_until(fn -> inspect(:sys.get_state(connection), limit: :infinity) =~ proof end)
      {raw_socket, _state} = :sys.get_state(connection)

      capture_log(fn ->
        send(connection, {:tcp_error, raw_socket.socket, :etimedout})
        assert_logged([proof], context.token)
      end)
    end

    test "a malformed extension returns 400 without logging the following frame", context do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", context.port, [:binary, active: false])
      hello = Client.hello(nonce(), "x")
      request = Client.upgrade_request([{"sec-websocket-extensions", ";"}])
      frame = Client.masked_frame(1, 1, JSON.encode!(hello), <<0::32>>)

      capture_log(fn ->
        :ok = :gen_tcp.send(socket, [request, frame])
        assert "HTTP/1.1 400" <> _ = until_closed(socket, "")
      end)

      :gen_tcp.close(socket)
      {:messages, messages} = Process.info(self(), :messages)

      for {:log_event, event} <- messages do
        text = full_inspect(event)
        refute text =~ hello["proof"]
        refute_secret(text, context.token)
      end
    end

    test "a TLS packet on the clear channel logs the plug options", context do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", context.port, [:binary, active: false])

      capture_log(fn ->
        :ok = :gen_tcp.send(socket, <<22, 3, 1>>)

        assert_logged(
          ["looks like TLS", "Helyx.Transport.WebSocket, %{", "#Function<"],
          context.token
        )
      end)
    end

    test "the state of each process and the child spec hold the key only in a closure",
         context do
      socket = Client.open(context.port, context.token)
      assert %{"ok" => true} = Client.request(socket, "1", "sessions.live", %{})

      states =
        for pid <- tree(context.transport) do
          {:dictionary, dictionary} = Process.info(pid, :dictionary)
          # A supervisor or a gen process; an acceptor takes no system message.
          case dictionary[:"$initial_call"] do
            {m, f, 1} when m == :supervisor or f == :init -> :sys.get_state(pid)
            _task -> nil
          end
        end

      spec = WebSocket.child_spec(core: :core, port: 0, token: context.token)
      text = full_inspect({states, spec})
      assert text =~ "Helyx.Transport.WebSocket.Connection"
      assert text =~ "#Function<"
      refute_secret(text, context.token)
    end
  end

  defp nonce, do: Base.encode64(:crypto.strong_rand_bytes(32))

  # Every process under the transport supervisor.
  defp tree(sup) do
    Enum.flat_map(Supervisor.which_children(sup), fn
      {_id, pid, :supervisor, _} when is_pid(pid) -> [pid | tree(pid)]
      {_id, pid, :worker, _} when is_pid(pid) -> [pid]
      _restarting -> []
    end)
  end

  # Waits for a log event that holds each text of `shown`, which proves that
  # the path ran, and checks that the event holds no form of the token or the
  # key.
  defp assert_logged(shown, token) do
    assert_receive {:log_event, event}
    text = full_inspect(event)

    if Enum.all?(shown, &String.contains?(text, &1)) do
      refute_secret(text, token)
    else
      assert_logged(shown, token)
    end
  end

  # A binary with a byte that is not printable shows as bytes in the first
  # form, and as text in the second.
  defp full_inspect(term) do
    opts = [limit: :infinity, printable_limit: :infinity]
    inspect(term, opts) <> inspect(term, [binaries: :as_strings] ++ opts)
  end

  describe "requests" do
    setup context, do: serve(context)

    test "a server with no token takes a hello with any proof", %{port: port} do
      protocol = WebSocket.protocol()

      for proof <- ["fake", 7, %{}] do
        {:ok, socket} = Client.upgrade(port)

        Client.send_frame(
          socket,
          Map.put(Client.hello(Client.challenge(socket), nil), "proof", proof)
        )

        assert {:frame, %{"type" => "welcome", "protocol" => ^protocol}} = Client.recv(socket)
      end
    end

    test "providers.list gives each provider plugin with its kind, availability, and models" do
      core = :"core_#{System.unique_integer([:positive])}"
      plugins = [Fake, Helyx.Provider.Codex, Helyx.Provider.OpenAI]
      start_supervised!({Helyx.Core, name: core, plugins: plugins}, id: :providers_core)
      transport = start_supervised!({WebSocket, core: core, port: 0}, id: :providers_transport)
      socket = Client.open(WebSocket.port(transport))

      assert %{"ok" => true, "result" => %{"providers" => [fake, codex, openai, openrouter]}} =
               Client.request(socket, "1", "providers.list", %{})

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
               "models" => codex_models
             } = codex

      assert codex_models != [] and codex_models == Enum.sort(codex_models)
      assert Enum.map(codex["model_info"], & &1["id"]) == codex_models

      assert %{
               "display_name" => _,
               "billing" => "subscription",
               "context_window" => _,
               "effort_levels" => ["low", "medium", "high", "xhigh"],
               "default_effort" => "medium",
               "legacy" => legacy
             } = hd(codex["model_info"])

      assert is_boolean(legacy)
      assert Enum.any?(codex["model_info"], &(&1["legacy"] == false))

      assert available ==
               (System.find_executable("codex") != nil and
                  System.find_executable("perl") != nil)

      assert %{"id" => "openai", "kind" => "api", "available" => openai_available} = openai
      assert is_boolean(openai_available)
      assert openai["models"] != [] and openai["models"] == Enum.sort(openai["models"])

      assert %{"billing" => "api", "effort_levels" => [], "default_effort" => nil} =
               hd(openai["model_info"])

      assert %{"id" => "openrouter", "kind" => "api", "models" => models} = openrouter
      assert models == Enum.sort(models)
    end

    test "a session starts, takes a prompt, is live, and stops", %{port: port} do
      socket = Client.open(port)

      assert %{"ok" => true, "result" => %{"session" => id}} =
               Client.request(socket, "1", "start", %{
                 "cwd" => File.cwd!(),
                 "model" => "fake/echo"
               })

      assert %{"ok" => true} =
               Client.request(socket, "2", "prompt", %{"session" => id, "text" => "hi"})

      assert %{
               "ok" => true,
               "result" => %{"sessions" => [%{"id" => ^id, "model" => "fake/echo"}]}
             } =
               Client.request(socket, "3", "sessions.live", %{})

      assert %{"ok" => true} = Client.request(socket, "4", "stop", %{"session" => id})

      assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
               Client.request(socket, "5", "abort", %{"session" => id})
    end

    test "a prompt with an actor keeps it on its user message; a bad actor is bad_params",
         %{port: port} do
      socket = Client.open(port)
      actor = %{"id" => "u1", "name" => "Ada"}

      %{"result" => %{"session" => id}} =
        Client.request(socket, "1", "start", %{"cwd" => File.cwd!(), "model" => "fake/echo"})

      for bad <- [
            %{"id" => "u1"},
            %{"id" => "", "name" => "Ada"},
            "u1",
            %{"id" => 1, "name" => "a"}
          ] do
        assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
                 Client.request(socket, "2", "prompt", %{
                   "session" => id,
                   "text" => "hi",
                   "actor" => bad
                 })
      end

      assert %{"ok" => true} =
               Client.request(socket, "3", "prompt", %{
                 "session" => id,
                 "text" => "hi",
                 "actor" => actor
               })

      assert %{"result" => %{"snapshot" => %{"messages" => [user | _]}}} =
               Client.request(socket, "4", "subscribe", %{"session" => id})

      assert %{"role" => "user", "actor" => ^actor, "origin" => %{"kind" => "user"}} = user
    end

    # The wire does not carry the stop report of `Helyx.Sessions.stop/1` (#752).
    test "a stop with a handle that is not released answers {}", %{core: core, port: port} do
      socket = Client.open(port)

      %{"ok" => true, "result" => %{"session" => id}} =
        Client.request(socket, "1", "start", %{"cwd" => File.cwd!(), "model" => "fake/echo"})

      hands = :sys.get_state(Helyx.Session.pid(%Helyx.Session{id: id, core: core})).hands
      :sys.replace_state(hands, &%{&1 | unconfirmed: [:held]})

      assert %{"ok" => true, "result" => %{}} =
               Client.request(socket, "2", "stop", %{"session" => id})
    end

    test "abort with no params and a model_context key get bad_params", %{port: port} do
      socket = Client.open(port)
      assert %{"error" => %{"code" => "bad_params"}} = Client.request(socket, "2", "abort", %{})

      # The wire has no field for the ModelContext of a start (#854,
      # docs/features/session-model-context.md, "Out of scope").
      start = %{"cwd" => File.cwd!(), "model" => "fake/echo", "model_context" => "x"}
      assert %{"error" => %{"code" => "bad_params"}} = Client.request(socket, "4", "start", start)
    end

    test "a request id whose reply was not sent closes with 4400", %{port: port, core: core} do
      socket = Client.open(port)
      {:ok, session} = Helyx.Sessions.start(core, cwd: File.cwd!(), model: "fake/echo")
      pid = Helyx.Session.pid(session)
      # The first request waits while the session is suspended.
      :erlang.suspend_process(pid)

      req = %{
        "type" => "req",
        "id" => "1",
        "op" => "abort",
        "params" => %{"session" => session.id}
      }

      Client.send_frame(socket, req)
      Client.send_frame(socket, req)
      assert {:close, 4400} = Client.recv(socket)
      :erlang.resume_process(pid)
    end

    test "a close ends the connection process: a request after it in one packet does not run",
         %{port: port, core: core, transport: transport} do
      socket = Client.open(port)
      {:ok, session} = Helyx.Sessions.start(core, cwd: File.cwd!(), model: "fake/echo")
      pid = Helyx.Session.pid(session)
      :ok = :sys.suspend(pid)

      abort = %{
        "type" => "req",
        "id" => "1",
        "op" => "abort",
        "params" => %{"session" => session.id}
      }

      :ok =
        :gen_tcp.send(socket, [Client.text_frame("{"), Client.text_frame(JSON.encode!(abort))])

      assert {:close, 4400} = Client.recv(socket)

      Events.wait_until(fn -> connections(transport) == [] end)
      assert {:messages, []} = Process.info(pid, :messages)
      :ok = :sys.resume(pid)
    end

    test "a text over 1 MiB goes as parts, cut inside a UTF-8 character", %{port: port} do
      socket = Client.open(port)
      # The first piece of 786,000 bytes ends inside an "é".
      json =
        Enum.find_value(0..1, fn pad ->
          text = String.duplicate("a", 700_000 + pad) <> String.duplicate("é", 300_000)
          params = %{"session" => "none", "text" => text}

          json =
            JSON.encode!(%{"type" => "req", "id" => "1", "op" => "prompt", "params" => params})

          if not String.valid?(binary_part(json, 0, 786_000)), do: json
        end)

      for part <- parts(JSON.decode!(json)), do: Client.send_text(socket, part)
      assert %{"error" => %{"code" => "session_not_found"}} = Client.res(socket, "1")
    end

    test "parts that join to 25 MiB and one byte under pass", %{port: port} do
      socket = Client.open(port)

      for {size, id} <- [{26_214_400, "at"}, {26_214_399, "under"}] do
        req =
          JSON.encode!(%{"type" => "req", "id" => id, "op" => "sessions.live", "params" => %{}})

        send_parts(socket, req <> String.duplicate(" ", size - byte_size(req)))
        assert %{"ok" => true} = Client.res(socket, id)
      end
    end

    test "integers of 1,024 and 1,023 characters pass, one of 1,025 closes with 4400",
         %{port: port} do
      socket = Client.open(port)

      req = fn id, integer ->
        ~s({"type":"req","id":"#{id}","op":"sessions.live","params":{},"n":#{integer}})
      end

      # The minus sign counts.
      for {id, integer} <- [
            {"at", String.duplicate("9", 1_024)},
            {"under", "-" <> String.duplicate("9", 1_022)}
          ] do
        Client.send_text(socket, req.(id, integer))
        assert %{"ok" => true} = Client.res(socket, id)
      end

      Client.send_text(socket, req.("over", "-" <> String.duplicate("9", 1_024)))
      assert {:close, 4400} = Client.recv(socket)
    end

    test "frames of 65,536 and 65,535 values pass, one of 65,537 closes with 4400", %{port: port} do
      socket = Client.open(port)

      # The frame takes 11 values before the zeros: the object, the keys,
      # their values, and the list.
      req = fn id, zeros ->
        ~s({"type":"req","id":"#{id}","op":"sessions.live","params":{},"v":[) <>
          Enum.join(List.duplicate("0", zeros), ",") <> "]}"
      end

      for {id, zeros} <- [{"at", 65_525}, {"under", 65_524}] do
        Client.send_text(socket, req.(id, zeros))
        assert %{"ok" => true} = Client.res(socket, id)
      end

      Client.send_text(socket, req.("over", 65_526))
      assert {:close, 4400} = Client.recv(socket)
    end

    test "parts joined over 25 MiB close with 4413", %{port: port} do
      socket = Client.open(port)
      piece = Base.encode64(String.duplicate("x", 786_000))

      # 33 pieces are 25,938,000 bytes; the 34th passes 26,214,400.
      for n <- 0..33 do
        Client.send_frame(socket, %{"type" => "part", "n" => n, "last" => false, "data" => piece})
      end

      assert {:close, 4413} = Client.recv(socket)
    end

    test "a WebSocket frame at 1 MiB passes, one over it closes with 1009", %{port: port} do
      socket = Client.open(port)
      at = JSON.encode!(%{"type" => "req", "id" => "1", "op" => "sessions.live", "params" => %{}})
      Client.send_text(socket, at <> String.duplicate(" ", 1_048_576 - byte_size(at)))
      assert %{"ok" => true} = Client.res(socket, "1")
      under = String.replace(at, ~s("id":"1"), ~s("id":"2"))
      Client.send_text(socket, under <> String.duplicate(" ", 1_048_575 - byte_size(under)))
      assert %{"ok" => true} = Client.res(socket, "2")

      # Only the header goes: the close comes before the payload, and no
      # unread payload resets the socket before the client reads the close.
      :ok = :gen_tcp.send(socket, <<0x81, 1::1, 127::7, 1_048_577::64, 0::32>>)
      assert {:close, 1009} = Client.recv(socket)
    end

    test "a crash of the connection process closes with 1011", %{port: port, transport: transport} do
      socket = Client.open(port)
      [connection] = connections(transport)

      capture_log(fn ->
        # A message that no clause takes: a bug.
        send(connection, :bug)
        assert {:close, 1011} = Client.until_close(socket)
      end)
    end

    test "a message of fragments over 1 MiB closes with 1009, one at 1 MiB passes", %{port: port} do
      socket = Client.open(port)
      at = JSON.encode!(%{"type" => "req", "id" => "1", "op" => "sessions.live", "params" => %{}})
      pad = String.duplicate(" ", 1_048_576 - byte_size(at))
      Client.send_fragments(socket, [at, pad])
      assert %{"ok" => true} = Client.res(socket, "1")

      Client.send_fragments(socket, [at, pad <> " "])
      assert {:close, 1009} = Client.recv(socket)
    end
  end

  @tag :tmp_dir
  test "a saved session from before 1970 is listed with mtime 0", %{tmp_dir: dir} = context do
    %{core: core, port: port} = serve(context, [], sessions_dir: dir)
    id = Helyx.Session.Id.new()

    {:ok, handle} =
      Helyx.Test.SessionFile.create(core, id, "/repo", "fake/echo", nil, now: -86_400)

    Helyx.Test.SessionFile.append_message(handle, Helyx.Message.user("old"), now: -86_400)

    assert %{"ok" => true, "result" => %{"items" => [%{"id" => ^id, "mtime" => 0}]}} =
             Client.request(Client.open(port), "1", "sessions.saved", %{})
  end

  # A side question and a handoff read the saved transcript while the turn
  # runs: the turn stays blocked, and search finds the saved prompt.
  @tag :tmp_dir
  test "sessions.search, session.aside, and session.handoff during a running turn",
       %{tmp_dir: dir} = context do
    %{core: core, port: port} = serve(context, [], sessions_dir: dir)
    _holder = block_holder(core, "block")
    socket = Client.open(port)

    %{"ok" => true, "result" => %{"session" => id}} =
      Client.request(socket, "1", "start", %{"cwd" => File.cwd!(), "model" => "fake/block"})

    %{"ok" => true} =
      Client.request(socket, "2", "prompt", %{"session" => id, "text" => "fix the flaky test"})

    assert_receive {:blocked, ^id}

    assert %{"ok" => true, "result" => %{"items" => [%{"id" => ^id, "snippet" => snippet}]}} =
             Client.request(socket, "3", "sessions.search", %{"query" => "flaky"})

    assert snippet =~ "fix the flaky test"

    aside = %{"session" => id, "text" => "which test?", "model" => "fake/echo"}

    assert %{"ok" => true, "result" => %{"text" => answer}} =
             Client.request(socket, "4", "session.aside", aside)

    assert answer =~ "fix the flaky test"

    handoff = %{"session" => id, "goal" => "only the auth test", "model" => "fake/echo"}

    assert %{"ok" => true, "result" => %{"prompt" => prompt, "source_session" => ^id}} =
             Client.request(socket, "5", "session.handoff", handoff)

    assert prompt =~ "only the auth test"

    assert [%{id: ^id, status: :running}] = Helyx.Sessions.list_live(core)
  end

  # A text op loads a session that a stop unloaded; a subscribe does not
  # (docs/features/idle-unload.md). The loaded turn is held by a blocked
  # call, so the live check does not race the idle stop.
  @tag :tmp_dir
  test "a prompt to a session that stopped for idleness loads it, and a subscribe does not",
       %{tmp_dir: dir} = context do
    %{core: core, port: port} =
      serve(context, [], sessions_dir: dir, idle_stop_ms: Idle.idle_ms())

    holder = block_holder(core, "block")
    socket = Client.open(port)

    %{"ok" => true, "result" => %{"session" => id}} =
      Client.request(socket, "1", "start", %{"cwd" => File.cwd!(), "model" => "fake/block"})

    # The session has no subscriber, so it stops for idleness.
    Events.wait_until(fn -> Helyx.Sessions.list_live(core) == [] end)

    assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
             Client.request(socket, "2", "subscribe", %{"session" => id})

    assert %{"ok" => true} =
             Client.request(socket, "3", "prompt", %{"session" => id, "text" => "again"})

    assert_receive {:blocked, ^id}
    assert Enum.any?(Helyx.Sessions.list_live(core), &(&1.id == id))
    assert is_atom(holder)
  end

  # The probe: the idle timer message is in the mailbox before the prompt, so
  # the session stops and the prompt call meets a stopped session. The sender
  # of the wire loads it once and sends again (docs/features/idle-unload.md).
  @tag :tmp_dir
  test "a prompt that meets the idle stop of the session loads it and sends again",
       %{tmp_dir: dir} = context do
    %{core: core, port: port} = serve(context, [], sessions_dir: dir)
    _holder = block_holder(core, "block")
    socket = Client.open(port)

    %{"ok" => true, "result" => %{"session" => id}} =
      Client.request(socket, "1", "start", %{"cwd" => File.cwd!(), "model" => "fake/block"})

    session = %Helyx.Session{id: id, core: core}
    Idle.arm_timer(session)
    pid = Helyx.Session.pid(session)
    ref = Process.monitor(pid)
    :sys.suspend(pid)
    # The timer message is in the mailbox before the prompt goes.
    Events.wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 1} end)

    request =
      Task.async(fn ->
        Client.request(socket, "2", "prompt", %{"session" => id, "text" => "again"})
      end)

    # The timer message and the prompt call wait in the mailbox.
    Events.wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 2} end)
    :sys.resume(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :idle}}
    assert %{"ok" => true} = Task.await(request)
    assert_receive {:blocked, ^id}
  end

  # A session that dies with the prompt in its mailbox may have taken it: the
  # sender sends no second prompt (docs/features/idle-unload.md).
  @tag :tmp_dir
  test "a prompt to a session that dies in flight gets no second prompt",
       %{tmp_dir: dir} = context do
    %{core: core, port: port} = serve(context, [], sessions_dir: dir)
    _holder = block_holder(core, "block")
    socket = Client.open(port)

    %{"ok" => true, "result" => %{"session" => id}} =
      Client.request(socket, "1", "start", %{"cwd" => File.cwd!(), "model" => "fake/block"})

    session = %Helyx.Session{id: id, core: core}
    pid = Helyx.Session.pid(session)
    :sys.suspend(pid)

    request =
      Task.async(fn ->
        Client.request(socket, "2", "prompt", %{"session" => id, "text" => "again"})
      end)

    Events.wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 1} end)
    Process.exit(pid, :kill)

    assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
             Task.await(request)

    # No load ran: no process of the id is back.
    assert Helyx.Session.pid(session) == nil
  end

  # A process of the test with the name that the blocked call reports to, and
  # the script of the model that calls it.
  defp block_holder(core, model) do
    holder = :"block_#{System.unique_integer([:positive])}"
    Process.register(self(), holder)

    :ok =
      Fake.script(core, model, [
        [
          %Helyx.Message.ToolCall{
            id: "b1",
            name: "block",
            arguments: %{"to" => Atom.to_string(holder)}
          }
        ]
      ])

    holder
  end

  @tag :tmp_dir
  test "a prompt to an id with no file answers session_not_found", %{tmp_dir: dir} = context do
    %{port: port} = serve(context, [], sessions_dir: dir)
    socket = Client.open(port)

    assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
             Client.request(socket, "1", "prompt", %{
               "session" => "zzzzzzzzzzzz",
               "text" => "hi"
             })
  end

  # The idle check reads the clock, and a deadline timer fires, within this
  # time of the test.
  @load_ms 1_000

  @tag :slow
  test "a request leaves no deadline timer after its reply", context do
    %{port: port, transport: transport} = serve(context)
    socket = Client.open(port)
    [connection] = connections(transport)
    :erlang.trace(connection, true, [:receive])

    for n <- 1..50 do
      params = %{"session" => "none", "model" => "fake/echo"}
      assert %{"ok" => false} = Client.request(socket, "#{n}", "set_model", params)
    end

    refute_receive {:trace, ^connection, :receive, {:deadline, _pid, _id}},
                   Ops.deadline("set_model") + @load_ms
  end

  test "45,000 ms with no inbound frame or pong closes with 4408" do
    now = System.monotonic_time(:millisecond)
    connection = Helyx.Transport.WebSocket.Connection

    assert {:stop, {:shutdown, :closed}, 4408, _state} =
             connection.handle_info(:idle, %{last_in: now - 45_000})

    assert {:ok, _state} = connection.handle_info(:idle, %{last_in: now - 45_000 + @load_ms})
  end

  test "the outbound queue closes with 4408 at an add over 64 MiB, not at one at it" do
    out = Outbound.new(self())
    frame = %{"type" => "x"}
    size = IO.iodata_length(JSON.encode_to_iodata!(frame))
    :atomics.put(out.bytes, 1, 67_108_864)
    assert :ok = Outbound.add(out, frame)
    assert_received {:out, _texts, ^size}
    assert :full = Outbound.add(out, frame)
    assert_received {:close, 4408}

    # The connection takes the frame it got; the count of the `:full` add
    # stays, as the connection closes.
    Outbound.taken(out, 67_108_864 + size)
    assert :atomics.get(out.bytes, 1) == size
  end

  test "the deadlines of abort and stop follow the Core bounds of the docs" do
    # Two hands releases, the armed kill of an idle close, and a margin.
    abort =
      2 * Helyx.Session.Hands.State.release_ms() +
        Helyx.Session.Server.State.provider_close_ms() + 1_000

    assert Ops.deadline("abort") == abort

    # The wire deadline (77,000 ms in the Rust client and the TUI) covers the
    # abort bound plus the stop of the session process
    # (docs/features/wire-protocol.md).
    assert Ops.deadline("stop") >= abort + Helyx.Session.Server.Stop.shutdown_ms()
  end

  # Under a Hub, `sessions.saved` is the scan and one Hub call, and a
  # `hub.*` op one Hub call (hub.md, decisions 5 and 7).
  test "under an authority, sessions.saved has 15,000 ms and a hub op 6,000 ms" do
    assert Ops.deadline("sessions.saved", true) == Ops.deadline("sessions.saved") + 5_000
    assert Ops.deadline("sessions.saved", true) == 15_000
    assert Ops.deadline("hub.me", true) == 6_000
    assert Ops.deadline("set_model", true) == Ops.deadline("set_model")
  end

  test "a subscribe has the 5,000 ms call timeout of Core" do
    assert Ops.deadline("subscribe") == 5_000
  end

  # The open deadlines of the session bound them (#834, wire-protocol.md,
  # "Deadlines").
  test "start and resume have no deadline of the wire" do
    assert Ops.deadline("start") == :infinity
    assert Ops.deadline("resume") == :infinity
  end

  test "a subscribe with no tail gets the tail of 200" do
    assert {:ok, _session, [tail: 200]} = Ops.subscribe_params(:core, %{"session" => "s"})
  end

  @tag :slow
  test "the server pings every 15,000 ms", context do
    %{port: port} = serve(context)
    socket = Client.open(port)
    assert {:ping, ""} = Client.recv(socket)
  end

  describe "parts" do
    test "a frame at 1 MiB goes whole, one over it as parts that join to it" do
      at = %{"t" => String.duplicate("a", 1_048_576 - 8)}
      assert [json] = Frame.encode(at)
      assert IO.iodata_length(json) == 1_048_576

      over = %{"type" => "x", "t" => String.duplicate("é", 1_048_576)}
      texts = over |> Frame.encode() |> Enum.map(&IO.iodata_to_binary/1)
      assert length(texts) == 3
      assert Enum.all?(texts, &(byte_size(&1) < 1_048_576))

      joined =
        Enum.reduce(texts, nil, fn text, parts ->
          case Frame.decode(text, parts) do
            {:more, parts} -> parts
            {:joined, frame} -> frame
          end
        end)

      assert joined == over
    end
  end

  # The stop that closes its stalled connections at once takes milliseconds;
  # a stall waits 15,000 ms, the shutdown of the connections.
  @load_stop_ms 5_000

  test "a stop closes the connections inside their headers at once, and a client gets 1000",
       context do
    %{port: port, transport: transport} = serve(context)
    client = Client.open(port)

    # The reproduction of #793: each stalled connection held its acceptor
    # group 15,000 ms, one group after another.
    stalled =
      for _ <- 1..2 do
        {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
        :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nHost: x\r\n")
        socket
      end

    {:listener, bandit, :supervisor, _} =
      List.keyfind(inner_children(transport), :listener, 0)

    # A stalled connection must wait inside its header read: one that has
    # not read its bytes yet stops at once without the fix too.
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
  end

  test "a closed gate gives the connections inside and admits no other" do
    {:ok, gate} = WebSocket.Gate.start_link(64)
    assert :ok = WebSocket.Gate.enter(gate)
    assert WebSocket.Gate.close(gate) == [self()]
    assert :full = Task.await(Task.async(fn -> WebSocket.Gate.enter(gate) end))
  end

  # Thousand Island kills a connection past 15,000 ms; a second acceptor
  # group would wait 15,000 ms more.
  @load_group_ms 5_000

  @tag :slow
  test "connections that do not stop hold the stop 15,000 ms once, in one acceptor group",
       context do
    %{port: port, transport: transport} = serve(context)
    for _ <- 1..3, do: Client.open(port)
    Enum.each(connections(transport), &:erlang.suspend_process/1)

    started = System.monotonic_time(:millisecond)
    :ok = stop_supervised!(WebSocket)
    assert System.monotonic_time(:millisecond) - started < 15_000 + @load_group_ms
  end

  # The header read of Bandit 1.12 (`Bandit.HTTP1.Socket.read_headers/1`).
  defp in_headers?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} -> Enum.any?(stack, &match?({_, :read_headers, 1, _}, &1))
      nil -> false
    end
  end

  test "a crash of the gate ends the transport, its listener with it", context do
    %{port: port, transport: transport} = serve(context)
    ref = Process.monitor(transport)

    [gate] =
      for {WebSocket.Gate, pid, :worker, _} <- inner_children(transport), do: pid

    Process.exit(gate, :kill)
    assert_receive {:DOWN, ^ref, :process, ^transport, _reason}
    assert {:error, :econnrefused} = :gen_tcp.connect(~c"127.0.0.1", port, [])
  end

  defp until_closed(socket, bytes) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, more} -> until_closed(socket, bytes <> more)
      {:error, :closed} -> bytes
    end
  end

  defp inner_children(transport) do
    {:transport, inner, :supervisor, _} =
      List.keyfind(Supervisor.which_children(transport), :transport, 0)

    Supervisor.which_children(inner)
  end

  defp connections(transport) do
    [gate] =
      for {WebSocket.Gate, pid, :worker, _} <- inner_children(transport), do: pid

    {:monitors, monitors} = Process.info(gate, :monitors)
    for {:process, pid} <- monitors, do: pid
  end

  defp parts(frame) do
    [_, _ | _] = parts = Frame.encode(frame)
    Enum.map(parts, &IO.iodata_to_binary/1)
  end

  # The parts of a JSON text, cut by the client itself, as a client of the
  # contract does.
  defp send_parts(socket, json, n \\ 0) do
    {piece, rest} = cut(json)
    part = %{"type" => "part", "n" => n, "last" => rest == "", "data" => Base.encode64(piece)}
    Client.send_frame(socket, part)
    if rest != "", do: send_parts(socket, rest, n + 1)
  end

  defp cut(<<piece::binary-size(786_000), rest::binary>>), do: {piece, rest}
  defp cut(piece), do: {piece, ""}
end
