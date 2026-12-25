defmodule Helyx.Transport.WebSocket.PairingClientTest do
  # The kind `client` of a link, of the pairing `hello`, and of the handshake
  # of a paired client, which acts as the default owner of the Hub (ADR 0012).
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.BusyAuthority
  alias Helyx.Test.TlsClient
  alias Helyx.Test.WireClient
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Pairing, TLS}

  @moduletag :tmp_dir

  @token "secret"
  @public [ip: {127, 0, 0, 1}, port: 0, address: "127.0.0.1:0"]

  defp serve(context) do
    core = :"core_#{System.unique_integer([:positive])}"
    data = Path.join(context.tmp_dir, "data")
    File.mkdir_p!(data)
    Enum.each([context.tmp_dir, data], &File.chmod!(&1, 0o700))
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)
    {:ok, tls} = TLS.ensure(context.tmp_dir)

    hub =
      start_supervised!(
        {Hub, core: core, default_owner: "owner", server_token: fn -> @token end},
        id: :hub
      )

    base = Map.merge(context, %{core: core, hub: hub, tls: tls})
    transport = start_transport(base, authority: Hub.authority(hub))

    Map.merge(base, %{
      transport: transport,
      port: WebSocket.public_port(transport),
      loop: WebSocket.port(transport)
    })
  end

  defp start_transport(context, opts, id \\ WebSocket) do
    base = [core: context.core, port: 0, public: @public, tls: context.tls, pairing: context.hub]
    start_supervised!({WebSocket, base ++ opts}, id: id)
  end

  defp operator_request(context, op, params, id \\ "1") do
    socket = WireClient.open(context.loop, @token)
    reply = WireClient.request(socket, id, op, params)
    :gen_tcp.close(socket)
    reply
  end

  defp link(context, kind, name) do
    %{"ok" => true, "result" => %{"link" => link, "expires_ms" => expires_ms}} =
      operator_request(context, "pair.create", %{"kind" => kind, "name" => name})

    {link, expires_ms}
  end

  defp link_parts("helyx-pair:1:" <> encoded) do
    JSON.decode!(Base.url_decode64!(encoded, padding: false))
  end

  defp key_pair, do: :crypto.generate_key(:eddsa, :ed25519)

  defp sign(private_key, pin, kind, name, nonce) do
    text = Pairing.signature_text(pin, kind, name, Base.decode64!(nonce))
    Base.encode64(:crypto.sign(:eddsa, :none, text, [private_key, :ed25519]))
  end

  # Pairing hello for a link; the signature always covers the link's own kind and name.
  defp pair_hello(nonce, link, keys \\ nil, role \\ nil) do
    {public_key, private_key} = keys = keys || key_pair()
    parts = link_parts(link)
    role = role || parts["k"]

    hello =
      Map.merge(
        %{
          "type" => "hello",
          "protocol" => WebSocket.protocol(),
          "pair" => %{
            "proof" => WireClient.proof(nonce, parts["t"]),
            "public_key" => Base.encode64(public_key),
            "signature" => sign(private_key, parts["p"], parts["k"], parts["n"], nonce)
          }
        },
        role_fields(role, parts["n"])
      )

    {hello, keys}
  end

  # Signed hello for a paired peer; `:signed_kind`/`:signed_name` override what gets signed.
  defp signature_hello(nonce, pin, {_pub, priv}, role, name, opts) do
    signed_kind = Keyword.get(opts, :signed_kind, role)
    signed_name = Keyword.get(opts, :signed_name, name)

    Map.merge(
      %{
        "type" => "hello",
        "protocol" => WebSocket.protocol(),
        "signature" => sign(priv, pin, signed_kind, signed_name, nonce)
      },
      role_fields(role, name)
    )
  end

  defp sig_hello(pin, keys, name, opts \\ []) do
    fn nonce -> signature_hello(nonce, pin, keys, "client", name, opts) end
  end

  defp role_fields("hands", name), do: %{"role" => "hands", "runner" => name}
  defp role_fields("client", name), do: %{"role" => "client", "client" => name}

  defp open(context, name, keys) do
    pin = context.tls.pin
    {socket, reply} = TlsClient.open(context.port, pin, sig_hello(pin, keys, name))
    {socket, reply, keys}
  end

  defp pair(context, link, role \\ nil) do
    keys = key_pair()

    {socket, reply} =
      TlsClient.open(context.port, context.tls.pin, fn nonce ->
        {hello, _keys} = pair_hello(nonce, link, keys, role)
        hello
      end)

    {socket, reply, keys}
  end

  defp open_as_new(context, name) do
    {link, _expires} = link(context, "client", name)
    pair(context, link)
  end

  defp direct_pairing(context, opts) do
    defaults = [
      hub: context.hub,
      address: "127.0.0.1:0",
      pin: context.tls.pin,
      clock: fn -> 0 end
    ]

    start_supervised!({Pairing, Keyword.merge(defaults, opts)}, id: :direct_pairing)
  end

  defp ann_conn(context) do
    {:ok, user} = Hub.add_user(context.hub, "ann")
    {:ok, token} = Hub.create_token(context.hub, user.id, "laptop")
    token_id = hd(String.split(token, "."))
    {:ok, socket} = WireClient.upgrade(context.loop)
    hello = Map.put(WireClient.hello(WireClient.challenge(socket), token), "token", token_id)
    WireClient.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = WireClient.recv(socket)
    socket
  end

  defp start_hub_session(conn, tmp_dir, prefix) do
    assert %{"ok" => true, "result" => %{"session" => id}} =
             WireClient.request(conn, "#{prefix}1", "start", %{
               "cwd" => tmp_dir,
               "model" => "fake/echo"
             })

    assert %{"ok" => true} =
             WireClient.request(conn, "#{prefix}2", "hub.records.update", %{
               "session" => id,
               "visibility" => "hub"
             })

    id
  end

  describe "a client pairing" do
    setup context, do: serve(context)

    test "link lifecycle: format, retired role, pair.list, reconnect, and replay", context do
      # Leave an earlier pending link in place so pairing exercises scanning multiple links.
      {_earlier_link, _} = link(context, "client", "phone")
      {link, expires_ms} = link(context, "client", "phone")
      assert expires_ms == Pairing.link_ms()
      assert %{"k" => "client", "n" => "phone", "p" => pin} = link_parts(link)
      assert pin == context.tls.pin

      # Retired role `hands` closes with 4401 without consuming the link.
      {rejected, reply, _keys} = pair(context, link, "hands")
      assert reply == {:close, 4401}
      :ssl.close(rejected)

      {socket, {:frame, %{"type" => "welcome"}}, keys} = pair(context, link)

      assert %{"ok" => true, "result" => %{"peers" => [row]}} =
               operator_request(context, "pair.list", %{}, "2")

      assert %{"kind" => "client", "name" => "phone", "connected" => true} = row
      :ssl.close(socket)

      # Reconnecting with the paired key alone succeeds; replaying the used link closes 4401.
      {second, reply, _keys} = open(context, "phone", keys)
      assert {:frame, %{"type" => "welcome"}} = reply
      :ssl.close(second)

      {reused, reply, _keys} = pair(context, link)
      assert reply == {:close, 4401}
      :ssl.close(reused)
    end

    test "invalid signature and handshakeless client hellos close with 4401", context do
      pin = context.tls.pin
      {socket, {:frame, %{"type" => "welcome"}}, keys} = open_as_new(context, "phone")
      :ssl.close(socket)
      {_other_public, other_private} = key_pair()

      bare_hello = %{
        "type" => "hello",
        "protocol" => WebSocket.protocol(),
        "role" => "client",
        "client" => "phone"
      }

      # Server token proof is still refused on the public listener.
      with_proof = fn nonce -> Map.put(bare_hello, "proof", WireClient.proof(nonce, @token)) end

      hellos = [
        {"wrong key", sig_hello(pin, {nil, other_private}, "phone")},
        {"wrong signed kind", sig_hello(pin, keys, "phone", signed_kind: "hands")},
        {"wrong signed name", sig_hello(pin, keys, "phone", signed_name: "other")},
        {"unknown peer row", sig_hello(pin, keys, "tablet")},
        {"no handshake", fn _nonce -> bare_hello end},
        {"server token proof", with_proof}
      ]

      for {label, hello} <- hellos do
        {bad, reply} = TlsClient.open(context.port, pin, hello)
        assert reply == {:close, 4401}, label
        :ssl.close(bad)
      end
    end

    test "an expired link is refused", context do
      clock = :counters.new(1, [])
      :counters.put(clock, 1, 0)
      pairing = direct_pairing(context, clock: fn -> :counters.get(clock, 1) end)

      {:ok, %{"link" => link}} = Pairing.create(pairing, "client", "phone")
      nonce = :crypto.strong_rand_bytes(32)
      {hello, _keys} = pair_hello(Base.encode64(nonce), link)

      :counters.put(clock, 1, Pairing.link_ms() + 1)

      assert Pairing.hello(pairing, nonce, hello, self()) == {:close, 4401}
      assert Pairing.list(pairing) == {:ok, []}
    end

    test "reconnecting evicts the prior socket and re-pairing replaces the key", context do
      {first, {:frame, %{"type" => "welcome"}}, old_keys} = open_as_new(context, "phone")

      # A second connection for the same peer closes the first.
      {second, reply, _keys} = open(context, "phone", old_keys)
      assert {:frame, %{"type" => "welcome"}} = reply
      assert {:close, 4401} = TlsClient.until_close(first)
      :ssl.close(first)

      # Re-pairing the same name evicts the live socket and rotates the stored key.
      {third, {:frame, %{"type" => "welcome"}}, new_keys} = open_as_new(context, "phone")
      assert {:close, 4401} = TlsClient.until_close(second)
      :ssl.close(second)
      :ssl.close(third)

      {old_sock, reply, _keys} = open(context, "phone", old_keys)
      assert reply == {:close, 4401}
      :ssl.close(old_sock)

      {fourth, reply, _keys} = open(context, "phone", new_keys)
      assert {:frame, %{"type" => "welcome"}} = reply
      :ssl.close(fourth)
    end

    test "a client link needs an authority that knows a paired peer", context do
      transport = start_transport(context, [token: @token], :no_authority_transport)
      socket = WireClient.open(WebSocket.port(transport), @token)

      for {id, kind, name} <- [{"1", "client", "phone"}, {"2", "hands", "mac"}] do
        assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
                 WireClient.request(socket, id, "pair.create", %{"kind" => kind, "name" => name})
      end

      :gen_tcp.close(socket)
    end

    test "busy authority and unreachable Hub close hellos with 4503", context do
      {public_key, _private_key} = keys = key_pair()
      peer = %{kind: "client", name: "phone", public_key: public_key, created_at: 0}
      assert :ok = Hub.put_peer(context.hub, peer, Hub.max_peers())

      transport =
        start_transport(context, [authority: {BusyAuthority, nil}], :busy_authority_transport)

      pin = context.tls.pin
      port = WebSocket.public_port(transport)
      {bad, reply} = TlsClient.open(port, pin, sig_hello(pin, keys, "phone"))
      assert reply == {:close, 4503}
      :ssl.close(bad)

      # An unreachable Hub also returns 4503 during link pairing.
      pairing = direct_pairing(context, hub: :no_such_hub)
      {:ok, %{"link" => link}} = Pairing.create(pairing, "client", "phone")
      nonce = :crypto.strong_rand_bytes(32)
      {hello, _keys} = pair_hello(Base.encode64(nonce), link)
      assert Pairing.hello(pairing, nonce, hello, self()) == {:close, 4503}
    end
  end

  describe "the authority of a paired client" do
    setup context, do: serve(context)

    test "it is the default owner: it starts, lists, and follows a session", context do
      params = %{"cwd" => context.tmp_dir, "model" => "fake/echo"}
      server = WireClient.open(context.loop, @token)

      %{"ok" => true, "result" => %{"session" => server_session}} =
        WireClient.request(server, "1", "start", params)

      {socket, {:frame, %{"type" => "welcome"}}, _keys} = open_as_new(context, "phone")

      assert %{"ok" => true, "result" => %{"session" => client_session}} =
               TlsClient.request(socket, "1", "start", params)

      assert %{"ok" => true, "result" => %{"sessions" => lines}} =
               TlsClient.request(socket, "2", "sessions.live", %{})

      ids = Enum.map(lines, & &1["id"])
      assert server_session in ids
      assert client_session in ids

      # Default owner can follow both the server token's session and its own.
      for {id, session} <- [{"3", server_session}, {"4", client_session}] do
        assert %{"ok" => true, "result" => %{"snapshot" => _snapshot}} =
                 TlsClient.request(socket, id, "subscribe", %{"session" => session})
      end

      assert %{"ok" => true, "result" => %{"user" => %{"name" => "owner"}}} =
               TlsClient.request(socket, "5", "hub.me", %{})

      :ssl.close(socket)
      :gen_tcp.close(server)
    end

    test "operator and retired hands operations are unknown_op", context do
      {socket, {:frame, %{"type" => "welcome"}}, _keys} = open_as_new(context, "phone")

      for {id, op, params} <- [
            {"1", "pair.create", %{"kind" => "client", "name" => "phone"}},
            {"2", "pair.revoke", %{"kind" => "client", "name" => "phone"}},
            {"3", "pair.list", %{}},
            {"4", "hands.register", %{"runner" => "phone", "folder" => "/tmp/project"}}
          ] do
        assert %{"ok" => false, "error" => %{"code" => "unknown_op"}} =
                 TlsClient.request(socket, id, op, params)
      end

      :ssl.close(socket)
    end

    test "revoke closes an active subscription cleanly and invalidates the key", context do
      {socket, {:frame, %{"type" => "welcome"}}, keys} = open_as_new(context, "phone")
      params = %{"cwd" => context.tmp_dir, "model" => "fake/echo"}

      assert %{"ok" => true, "result" => %{"session" => id}} =
               TlsClient.request(socket, "1", "start", params)

      assert %{"ok" => true} = TlsClient.request(socket, "2", "subscribe", %{"session" => id})

      assert %{"ok" => true, "result" => result} =
               operator_request(context, "pair.revoke", %{"kind" => "client", "name" => "phone"})

      assert result == %{}
      assert {:close, 4401} = TlsClient.until_close(socket)
      assert {:error, _reason} = TlsClient.recv(socket)
      :ssl.close(socket)

      {bad, reply, _keys} = open(context, "phone", keys)
      assert reply == {:close, 4401}
      :ssl.close(bad)
    end

    test "losing read access via private visibility or record delete closes with 4403", context do
      ann = ann_conn(context)

      # Changing visibility to private closes both loopback server and paired client with 4403.
      id1 = start_hub_session(ann, context.tmp_dir, "a")
      server = WireClient.open(context.loop, @token)
      assert %{"ok" => true} = WireClient.request(server, "1", "subscribe", %{"session" => id1})

      {client1, {:frame, %{"type" => "welcome"}}, keys} = open_as_new(context, "phone")
      assert %{"ok" => true} = TlsClient.request(client1, "1", "subscribe", %{"session" => id1})

      assert %{"ok" => true} =
               WireClient.request(ann, "a3", "hub.records.update", %{
                 "session" => id1,
                 "visibility" => "private"
               })

      assert %{"ok" => true} =
               WireClient.request(ann, "a4", "prompt", %{"session" => id1, "text" => "next"})

      assert {:close, 4403} = TlsClient.until_close(client1)
      assert {:close, 4403} = WireClient.until_close(server)
      # No frame from the private prompt turn reaches the closed client.
      assert {:error, _reason} = TlsClient.recv(client1)
      :ssl.close(client1)
      :gen_tcp.close(server)

      # Deleting a shared record hands ownership to the default owner (paired client stays open;
      # another non-owner reader closes with 4403).
      id2 = start_hub_session(ann, context.tmp_dir, "b")
      {:ok, %{id: bob_id}} = Hub.add_user(context.hub, "bob")
      {:ok, bob_token} = Hub.create_token(context.hub, bob_id, "laptop")
      {:ok, bob} = WireClient.upgrade(context.loop)
      bob_nonce = WireClient.challenge(bob)

      WireClient.send_frame(
        bob,
        Map.put(WireClient.hello(bob_nonce, bob_token), "token", hd(String.split(bob_token, ".")))
      )

      assert {:frame, %{"type" => "welcome"}} = WireClient.recv(bob)
      assert %{"ok" => true} = WireClient.request(bob, "1", "subscribe", %{"session" => id2})

      {client2, {:frame, %{"type" => "welcome"}}, _keys} = open(context, "phone", keys)
      assert %{"ok" => true} = TlsClient.request(client2, "1", "subscribe", %{"session" => id2})
      assert %{"ok" => true} = WireClient.request(ann, "b3", "stop", %{"session" => id2})

      assert %{"ok" => true} =
               WireClient.request(ann, "b4", "hub.records.delete", %{"session" => id2})

      assert {:close, 4403} = WireClient.until_close(bob)

      assert %{"ok" => true} =
               TlsClient.request(client2, "2", "hub.records.get", %{"session" => id2})

      :gen_tcp.close(bob)
      :ssl.close(client2)
      :gen_tcp.close(ann)
    end

    test "max_peers caps paired clients and keeps the over-cap link unused", context do
      assert Hub.max_peers() == 64

      for n <- 1..(Hub.max_peers() - 1) do
        peer = %{
          kind: "client",
          name: "c#{n}",
          public_key: :crypto.strong_rand_bytes(32),
          created_at: 0
        }

        assert :ok = Hub.put_peer(context.hub, peer, Hub.max_peers())
      end

      # The 64th row fits.
      {client, {:frame, %{"type" => "welcome"}}, _keys} = open_as_new(context, "phone")
      :ssl.close(client)

      # A client over the cap closes with 4401, and its link stays unused.
      {over_link, _expires} = link(context, "client", "one_more")
      {over, reply, _keys} = pair(context, over_link)
      assert reply == {:close, 4401}
      :ssl.close(over)

      # Freeing a slot lets the exact same link pair.
      assert :ok = Hub.revoke_peer(context.hub, "client", "phone")
      {socket, {:frame, %{"type" => "welcome"}}, _keys} = pair(context, over_link)
      :ssl.close(socket)
    end
  end
end
