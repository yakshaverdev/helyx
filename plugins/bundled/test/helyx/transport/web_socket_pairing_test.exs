defmodule Helyx.Transport.WebSocket.PairingTest do
  # The links, the pairing operations, and the two handshakes
  # (`docs/features/pairing.md`).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.TlsClient
  alias Helyx.Test.WireClient
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Pairing, TLS}

  @moduletag :tmp_dir

  @token "secret"

  defp serve(context, opts \\ []) do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]}, id: :core)
    {:ok, tls} = TLS.ensure(context.tmp_dir)

    hub =
      start_supervised!(
        Supervisor.child_spec(
          {Hub, core: core, default_owner: "owner", server_token: fn -> @token end},
          id: :hub
        )
      )

    public = [ip: {127, 0, 0, 1}, port: 0, address: "127.0.0.1:0"]

    transport =
      start_supervised!(
        {WebSocket,
         [
           core: core,
           port: 0,
           authority: Hub.authority(hub),
           public: public,
           tls: tls,
           pairing: hub
         ] ++ opts}
      )

    Map.merge(context, %{
      core: core,
      hub: hub,
      tls: tls,
      transport: transport,
      port: WebSocket.public_port(transport),
      loop: WebSocket.port(transport)
    })
  end

  # A pairing link over the loopback listener, with the server token.
  defp link(context, name \\ "mac") do
    socket = WireClient.open(context.loop, @token)

    %{"ok" => true, "result" => %{"link" => link, "expires_ms" => expires_ms}} =
      WireClient.request(socket, "1", "pair.create", %{"kind" => "client", "name" => name})

    :gen_tcp.close(socket)
    {link, expires_ms}
  end

  defp link_parts(link) do
    "helyx-pair:1:" <> encoded = link
    JSON.decode!(Base.url_decode64!(encoded, padding: false))
  end

  defp key_pair, do: :crypto.generate_key(:eddsa, :ed25519)

  defp pair_hello(nonce, link, keys \\ nil) do
    keys = keys || key_pair()
    {public_key, private_key} = keys
    parts = link_parts(link)
    token = parts["t"]
    nonce_bytes = Base.decode64!(nonce)
    text = Pairing.signature_text(parts["p"], parts["k"], parts["n"], nonce_bytes)

    hello = %{
      "type" => "hello",
      "protocol" => WebSocket.protocol(),
      "role" => parts["k"],
      "client" => parts["n"],
      "pair" => %{
        "proof" =>
          Base.encode64(:crypto.mac(:hmac, :sha256, :crypto.hash(:sha256, token), nonce_bytes)),
        "public_key" => Base.encode64(public_key),
        "signature" => Base.encode64(:crypto.sign(:eddsa, :none, text, [private_key, :ed25519]))
      }
    }

    {hello, keys}
  end

  # A pairing hello of a link, for one connection.
  defp hello(link) do
    fn nonce ->
      {hello, _keys} = pair_hello(nonce, link)
      hello
    end
  end

  defp signature_hello(nonce, pin, {_public_key, private_key}, name) do
    nonce_bytes = Base.decode64!(nonce)
    text = Pairing.signature_text(pin, "client", name, nonce_bytes)

    %{
      "type" => "hello",
      "protocol" => WebSocket.protocol(),
      "role" => "client",
      "client" => name,
      "signature" => Base.encode64(:crypto.sign(:eddsa, :none, text, [private_key, :ed25519]))
    }
  end

  describe "the pairing operations on the loopback listener" do
    setup context, do: serve(context)

    test "a link carries the address, the token, the pin, the kind, and the name",
         %{tls: tls} = context do
      {link, expires_ms} = link(context)

      assert expires_ms == Pairing.link_ms()

      assert %{"a" => "127.0.0.1:0", "p" => pin, "k" => "client", "n" => "mac", "t" => token} =
               link_parts(link)

      assert pin == tls.pin
      assert String.length(token) == 43
    end

    test "pair.list shows the peer after the pairing, and pair.revoke closes it", context do
      {link, _expires} = link(context)
      peer = TlsClient.open(context.port, context.tls.pin, hello(link))

      {_socket, {:frame, %{"type" => "welcome"}}} = peer

      socket = WireClient.open(context.loop, @token)

      %{"ok" => true, "result" => %{"peers" => [peer_row]}} =
        WireClient.request(socket, "2", "pair.list", %{})

      assert %{"kind" => "client", "name" => "mac", "connected" => true} = peer_row

      assert %{"ok" => true, "result" => %{}} =
               WireClient.request(socket, "3", "pair.revoke", %{
                 "kind" => "client",
                 "name" => "mac"
               })

      assert %{"ok" => true, "result" => %{"peers" => []}} =
               WireClient.request(socket, "4", "pair.list", %{})

      assert {:close, 4401} = TlsClient.until_close(elem(peer, 0))
      :gen_tcp.close(socket)
    end

    test "pair.revoke closes a connection whose row is gone", context do
      {link, _expires} = link(context)

      {peer, {:frame, %{"type" => "welcome"}}} =
        TlsClient.open(context.port, context.tls.pin, hello(link))

      # The operator path deletes the row and does not own the connection.
      assert :ok = Hub.revoke_peer(context.hub, "client", "mac")

      socket = WireClient.open(context.loop, @token)

      assert %{"ok" => true, "result" => %{}} =
               WireClient.request(socket, "1", "pair.revoke", %{
                 "kind" => "client",
                 "name" => "mac"
               })

      assert {:close, 4401} = TlsClient.until_close(peer)
      :gen_tcp.close(socket)
    end

    test "pair.create with a bad name or kind (including retired hands) answers bad_params",
         context do
      socket = WireClient.open(context.loop, @token)

      for params <- [
            %{"kind" => "client", "name" => "Mac"},
            %{"kind" => "client", "name" => "maç"},
            %{"kind" => "client", "name" => String.duplicate("a", 65)},
            %{"kind" => "hands", "name" => "mac"},
            %{"kind" => "robot", "name" => "mac"},
            %{"kind" => "client", "name" => "mac", "extra" => true}
          ] do
        assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
                 WireClient.request(socket, "1", "pair.create", params)
      end

      # A name of 64 bytes is the longest that fits.
      assert %{"ok" => true, "result" => %{"link" => _link}} =
               WireClient.request(socket, "2", "pair.create", %{
                 "kind" => "client",
                 "name" => String.duplicate("a", 64)
               })

      :gen_tcp.close(socket)
    end

    test "legacy hands rows are hidden from pair.list and do not block new client pairing",
         context do
      for n <- 1..Hub.max_peers() do
        legacy = %{
          kind: "hands",
          name: "old_runner_#{n}",
          public_key: :crypto.strong_rand_bytes(32),
          created_at: 0
        }

        assert :ok = Hub.put_peer(context.hub, legacy, Hub.max_peers())
      end

      socket = WireClient.open(context.loop, @token)

      assert %{"ok" => true, "result" => %{"peers" => []}} =
               WireClient.request(socket, "1", "pair.list", %{})

      {client_link, _expires} = link(context, "laptop")
      {peer, {:frame, %{"type" => "welcome"}}, _keys} = pair(context, client_link)

      assert %{
               "ok" => true,
               "result" => %{"peers" => [%{"kind" => "client", "name" => "laptop"}]}
             } =
               WireClient.request(socket, "2", "pair.list", %{})

      :ssl.close(peer)
      :gen_tcp.close(socket)
    end

    test "the public gate takes no place of the loopback listener", context do
      # Fill the public gate with upgrades that send no `hello`: each holds
      # its place until the hello wait ends.
      public =
        for _ <- 1..WebSocket.max_connections() do
          {:ok, socket} = TlsClient.upgrade(context.port, context.tls.pin)
          socket
        end

      loop = WireClient.open(context.loop, @token)
      assert %{"ok" => true} = WireClient.request(loop, "1", "sessions.live", %{})
      :gen_tcp.close(loop)
      Enum.each(public, &:ssl.close/1)
    end

    test "pair.revoke with a kind or name that is not valid is bad_params", context do
      socket = WireClient.open(context.loop, @token)

      for params <- [
            %{"kind" => 1, "name" => 2},
            %{"kind" => "client", "name" => 2},
            %{"kind" => "hands", "name" => "mac"}
          ] do
        assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
                 WireClient.request(socket, "1", "pair.revoke", params)
      end

      # The pairing process and both listeners still serve.
      assert %{"ok" => true} = WireClient.request(socket, "2", "sessions.live", %{})
      :gen_tcp.close(socket)
    end

    test "a server with no public listener answers no_public_listener", _context do
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Fake]}, id: :plain_core)
      plain = start_supervised!({WebSocket, core: core, port: 0, token: @token}, id: :plain)
      socket = WireClient.open(WebSocket.port(plain), @token)

      assert %{"ok" => false, "error" => %{"code" => "no_public_listener"}} =
               WireClient.request(socket, "1", "pair.create", %{
                 "kind" => "client",
                 "name" => "mac"
               })

      assert %{"ok" => false, "error" => %{"code" => "no_public_listener"}} =
               WireClient.request(socket, "2", "pair.list", %{})

      :gen_tcp.close(socket)
    end

    test "a Hub user token on the loopback listener cannot pair", %{tmp_dir: dir} do
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Fake]}, id: :auth_core)
      {:ok, tls} = TLS.ensure(Path.join(dir, "auth"))

      hub =
        start_supervised!(
          Supervisor.child_spec(
            {Hub, core: core, default_owner: "owner", server_token: fn -> "server" end},
            id: :auth_hub
          )
        )

      {:ok, user} = Hub.add_user(hub, "ann")
      {:ok, token} = Hub.create_token(hub, user.id, "phone")
      token_id = token |> String.split(".") |> hd()

      transport =
        start_supervised!(
          {WebSocket,
           core: core,
           port: 0,
           authority: Hub.authority(hub),
           public: [ip: {127, 0, 0, 1}, port: 0, address: "127.0.0.1:0"],
           tls: tls,
           pairing: hub},
          id: :auth_transport
        )

      port = WebSocket.port(transport)

      {:ok, socket} = WireClient.upgrade(port)
      nonce = WireClient.challenge(socket)

      WireClient.send_frame(
        socket,
        Map.merge(WireClient.hello(nonce, token), %{"token" => token_id})
      )

      assert {:frame, %{"type" => "welcome"}} = WireClient.recv(socket)

      assert %{"ok" => false, "error" => %{"code" => "forbidden"}} =
               WireClient.request(socket, "1", "pair.create", %{
                 "kind" => "client",
                 "name" => "mac"
               })

      :gen_tcp.close(socket)

      server = WireClient.open(port, "server")

      assert %{"ok" => true, "result" => %{"link" => _link}} =
               WireClient.request(server, "2", "pair.create", %{
                 "kind" => "client",
                 "name" => "mac"
               })

      :gen_tcp.close(server)
    end
  end

  describe "the pairing handshake on the public listener" do
    setup context, do: serve(context)

    test "a pairing, then a second connection with the key alone", %{tls: tls} = context do
      {link, _expires} = link(context)
      {socket, reply, keys} = pair(context, link)
      assert {:frame, %{"type" => "welcome"}} = reply

      assert %{"ok" => true} = TlsClient.request(socket, "1", "sessions.live", %{})
      :ssl.close(socket)

      {second, reply} =
        TlsClient.open(context.port, tls.pin, fn nonce ->
          signature_hello(nonce, tls.pin, keys, "mac")
        end)

      assert {:frame, %{"type" => "welcome"}} = reply
      assert %{"ok" => true} = TlsClient.request(second, "2", "sessions.live", %{})
      :ssl.close(second)
    end

    test "a wrong signature closes with 4401", %{tls: tls} = context do
      {link, _expires} = link(context)
      {socket, {:frame, %{"type" => "welcome"}}, _keys} = pair(context, link)
      :ssl.close(socket)

      {_public, private} = key_pair()

      {other, reply} =
        TlsClient.open(context.port, tls.pin, fn nonce ->
          signature_hello(nonce, tls.pin, {nil, private}, "mac")
        end)

      assert {:close, 4401} = reply
      _ = other
    end

    test "a signature over the nonce alone is refused", %{tls: tls} = context do
      {link, _expires} = link(context)
      {socket, {:frame, %{"type" => "welcome"}}, keys} = pair(context, link)
      :ssl.close(socket)
      {_public, private} = keys

      {_other, reply} =
        TlsClient.open(context.port, tls.pin, fn nonce ->
          %{
            "type" => "hello",
            "protocol" => WebSocket.protocol(),
            "role" => "client",
            "client" => "mac",
            "signature" =>
              Base.encode64(
                :crypto.sign(:eddsa, :none, Base.decode64!(nonce), [private, :ed25519])
              )
          }
        end)

      assert {:close, 4401} = reply
    end

    test "a signature for another name is refused", %{tls: tls} = context do
      {link, _expires} = link(context)
      {socket, {:frame, %{"type" => "welcome"}}, keys} = pair(context, link)
      :ssl.close(socket)

      {_other, reply} =
        TlsClient.open(context.port, tls.pin, fn nonce ->
          signature_hello(nonce, tls.pin, keys, "other")
        end)

      assert {:close, 4401} = reply
    end

    test "a used link closes with 4401", %{tls: tls} = context do
      {link, _expires} = link(context)
      {socket, {:frame, %{"type" => "welcome"}}, _keys} = pair(context, link)
      :ssl.close(socket)

      {_other, reply} = TlsClient.open(context.port, tls.pin, hello(link))
      assert {:close, 4401} = reply
    end

    test "a pairing with a public key that is not 32 bytes closes with 4401",
         %{tls: tls} = context do
      {link, _expires} = link(context)

      {_socket, reply} =
        TlsClient.open(context.port, tls.pin, fn nonce ->
          {hello, _keys} = pair_hello(nonce, link)
          put_in(hello, ["pair", "public_key"], Base.encode64(<<1, 2, 3>>))
        end)

      assert {:close, 4401} = reply
    end

    test "a bad hello (including retired role hands) closes only that connection", context do
      for hello <- [
            %{"role" => "client", "signature" => "AAAA"},
            %{
              "role" => "hands",
              "runner" => "mac",
              "pair" => %{"proof" => "AAAA", "public_key" => "AAAA", "signature" => "AAAA"}
            },
            %{"role" => "client", "client" => "mac", "pair" => "AAAA"}
          ] do
        {:ok, socket} = TlsClient.upgrade(context.port, context.tls.pin)
        TlsClient.challenge(socket)

        TlsClient.send_frame(
          socket,
          Map.merge(%{"type" => "hello", "protocol" => WebSocket.protocol()}, hello)
        )

        assert {:close, 4401} = TlsClient.until_close(socket)
      end

      # Loopback listener also rejects role: "hands" with 4400.
      {:ok, loop_bad} = WireClient.upgrade(context.loop)
      nonce = WireClient.challenge(loop_bad)

      WireClient.send_frame(
        loop_bad,
        Map.merge(WireClient.hello(nonce, @token), %{"role" => "hands", "runner" => "mac"})
      )

      assert {:close, 4400} = WireClient.until_close(loop_bad)

      # The loopback listener of the same transport still answers.
      loop = WireClient.open(context.loop, @token)
      assert %{"ok" => true} = WireClient.request(loop, "1", "sessions.live", %{})
      :gen_tcp.close(loop)
    end

    @tag :slow
    test "a Hub that does not answer closes with 4503, not a connection crash",
         %{tls: tls} = context do
      {link, _expires} = link(context)
      {socket, {:frame, %{"type" => "welcome"}}, keys} = pair(context, link)
      :ssl.close(socket)

      :sys.suspend(context.hub)

      try do
        {_other, reply} =
          TlsClient.open(context.port, tls.pin, fn nonce ->
            signature_hello(nonce, tls.pin, keys, "mac")
          end)

        assert {:close, 4503} = reply
      after
        :sys.resume(context.hub)
      end
    end

    test "pair.create on the public listener is unknown_op", %{tls: tls} = context do
      {link, _expires} = link(context)

      {socket, {:frame, %{"type" => "welcome"}}} =
        TlsClient.open(context.port, tls.pin, hello(link))

      assert %{"ok" => false, "error" => %{"code" => "unknown_op"}} =
               TlsClient.request(socket, "1", "pair.create", %{
                 "kind" => "client",
                 "name" => "mac"
               })

      :ssl.close(socket)
    end

    test "each listener has its own connection gate", context do
      {:transport, inner, :supervisor, _} =
        List.keyfind(Supervisor.which_children(context.transport), :transport, 0)

      children = Supervisor.which_children(inner)
      {_, loop_gate, :worker, _} = List.keyfind(children, Helyx.Transport.WebSocket.Gate, 0)
      {_, public_gate, :worker, _} = List.keyfind(children, :public_gate, 0)
      assert loop_gate != public_gate
      assert WebSocket.max_connections() == 64
    end
  end

  describe "the lifetime and the cap of links" do
    setup context, do: serve(context)

    test "an expired link is refused, with an injected clock", context do
      clock = :counters.new(1, [])
      :counters.put(clock, 1, 0)

      {:ok, pairing} =
        Pairing.start_link(
          hub: context.hub,
          address: "127.0.0.1:0",
          pin: context.tls.pin,
          clock: fn -> :counters.get(clock, 1) end
        )

      {:ok, %{"link" => link}} = Pairing.create(pairing, "client", "mac")
      nonce = :crypto.strong_rand_bytes(32)
      {hello, _keys} = pair_hello(Base.encode64(nonce), link)

      :counters.put(clock, 1, Pairing.link_ms() + 1)

      assert {:close, 4401} = Pairing.hello(pairing, nonce, hello, self())
      assert Pairing.list(pairing) == {:ok, []}
    end

    test "at most max_links links wait", context do
      {:ok, pairing} =
        Pairing.start_link(
          hub: context.hub,
          address: "127.0.0.1:0",
          pin: context.tls.pin,
          clock: fn -> 0 end
        )

      for n <- 1..Pairing.max_links() do
        assert {:ok, %{"link" => _link}} = Pairing.create(pairing, "client", "mac#{n}")
      end

      assert Pairing.create(pairing, "client", "one_too_many") == {:error, :too_many_links}
    end
  end

  describe "a Hub that does not answer, and the state of the links" do
    setup context, do: serve(context)

    test "a pairing closes with 4503 when the Hub does not answer", context do
      {:ok, pairing} =
        Pairing.start_link(
          hub: :no_such_hub,
          address: "127.0.0.1:0",
          pin: context.tls.pin,
          clock: fn -> 0 end
        )

      {:ok, %{"link" => link}} = Pairing.create(pairing, "client", "mac")
      nonce = :crypto.strong_rand_bytes(32)
      {hello, _keys} = pair_hello(Base.encode64(nonce), link)

      assert {:close, 4503} = Pairing.hello(pairing, nonce, hello, self())
    end

    test "a link is not consumed for a caller that dies during the Hub call", context do
      {:ok, pairing} =
        Pairing.start_link(
          hub: context.hub,
          address: "127.0.0.1:0",
          pin: context.tls.pin,
          clock: fn -> 0 end
        )

      {:ok, %{"link" => link}} = Pairing.create(pairing, "client", "mac")
      nonce = :crypto.strong_rand_bytes(32)
      {hello, _keys} = pair_hello(Base.encode64(nonce), link)

      :sys.suspend(context.hub)

      caller = spawn(fn -> Pairing.hello(pairing, nonce, hello, self()) end)
      # The Hub is suspended, so the Hub call of the Pairing stays in its
      # mailbox; the caller dies before the row is written.
      Helyx.Test.Events.wait_until(fn ->
        {:message_queue_len, n} = Process.info(GenServer.whereis(context.hub), :message_queue_len)
        n > 0
      end)

      Process.exit(caller, :kill)
      :sys.resume(context.hub)

      # The hello of the dead caller ends; the link is still pending.
      assert {:ok, _peers} = Pairing.list(pairing)
      nonce2 = :crypto.strong_rand_bytes(32)
      {hello2, _keys2} = pair_hello(Base.encode64(nonce2), link)

      assert {:ok, "client", "mac"} = Pairing.hello(pairing, nonce2, hello2, self())
    end

    test "the link hash is out of the state and out of a crash report", context do
      {:ok, pairing} =
        Pairing.start_link(
          hub: context.hub,
          address: "127.0.0.1:0",
          pin: context.tls.pin,
          clock: fn -> 0 end
        )

      {:ok, %{"link" => client_link}} = Pairing.create(pairing, "client", "phone")
      %{"t" => client_token} = link_parts(client_link)
      client_hash = Base.encode16(:crypto.hash(:sha256, client_token))

      for secret <- [client_token, client_hash] do
        refute inspect(:sys.get_state(pairing)) =~ secret
      end

      Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          send(pairing, :boom)
          assert_receive {:EXIT, ^pairing, _reason}
        end)

      for secret <- [client_token, client_hash] do
        refute log =~ secret
      end
    end
  end

  # A pairing over TLS, its welcome, and the keys that paired.
  defp pair(context, link) do
    keys = key_pair()

    {socket, reply} =
      TlsClient.open(context.port, context.tls.pin, fn nonce ->
        {hello, _keys} = pair_hello(nonce, link, keys)
        hello
      end)

    {socket, reply, keys}
  end
end
