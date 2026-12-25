defmodule Helyx.Transport.WebSocket.PairingTest do
  # The links, the pairing operations, and the two handshakes (`docs/features/pairing.md`).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.{Events, TlsClient, WireClient}
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Pairing, TLS}

  @moduletag :tmp_dir

  @token "secret"
  @test_pin "sha256:test"
  @mac %{"kind" => "client", "name" => "mac"}

  defp start_core(dir, id \\ :core) do
    data = Path.join(dir, "data_#{System.unique_integer([:positive])}")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: id)
    core
  end

  defmodule DenyOperatorAuthority do
    @behaviour Helyx.Transport.WebSocket.Authority
    @impl true
    def hello(_arg, _hello), do: {:ok, :non_operator}
    @impl true
    def paired(_arg, _kind, _name, _conn), do: {:ok, :non_operator}
    @impl true
    def access(_arg, :non_operator, :operator, _params), do: {:error, "forbidden"}
    def access(_arg, _auth, _level, _params), do: :ok
    @impl true
    def check(_arg, _auth, _op, params), do: {:ok, params}
    @impl true
    def run(_arg, _auth, _op, _params), do: {:error, "unknown_op", "unknown operation"}
    @impl true
    def result(_arg, _auth, _op, _params, result), do: {:ok, result}
    @impl true
    def release(_arg, _auth, _op, _params), do: :ok
  end

  defmodule NoAccessAuthority do
    @behaviour Helyx.Transport.WebSocket.Authority
    @impl true
    def hello(_arg, _hello), do: {:ok, :caller}
    @impl true
    def paired(_arg, _kind, _name, _conn), do: {:ok, :caller}
    @impl true
    def check(_arg, _auth, _op, params), do: {:ok, params}
    @impl true
    def run(_arg, _auth, _op, _params), do: {:error, "unknown_op", "unknown operation"}
    @impl true
    def result(_arg, _auth, _op, _params, result), do: {:ok, result}
    @impl true
    def release(_arg, _auth, _op, _params), do: :ok
  end

  defp start_hub(context) do
    core = start_core(context.tmp_dir)
    hub_spec = {Hub, core: core, server_token: fn -> @token end}
    hub = start_supervised!(Supervisor.child_spec(hub_spec, id: :hub))
    Map.merge(context, %{core: core, hub: hub})
  end

  defp serve(context) do
    context = start_hub(context)
    {:ok, tls} = TLS.ensure(context.tmp_dir)
    public = [ip: {127, 0, 0, 1}, port: 0, address: "127.0.0.1:0"]

    transport =
      start_supervised!(
        {WebSocket,
         core: context.core,
         port: 0,
         authority: Hub.authority(context.hub),
         public: public,
         tls: tls,
         pairing: context.hub}
      )

    Map.merge(context, %{
      tls: tls,
      transport: transport,
      port: WebSocket.public_port(transport),
      loop: WebSocket.port(transport)
    })
  end

  defp start_pairing(context, opts \\ []) do
    defaults = [hub: context.hub, address: "127.0.0.1:0", pin: @test_pin, clock: fn -> 0 end]
    {:ok, pairing} = Pairing.start_link(Keyword.merge(defaults, opts))
    pairing
  end

  defp req(socket, id, op, params \\ %{}), do: WireClient.request(socket, id, op, params)

  # A pairing link over the loopback listener, with the server token.
  defp link(context, name \\ "mac") do
    socket = WireClient.open(context.loop, @token)

    %{"ok" => true, "result" => %{"link" => link, "expires_ms" => expires_ms}} =
      req(socket, "1", "pair.create", %{"kind" => "client", "name" => name})

    :gen_tcp.close(socket)
    {link, expires_ms}
  end

  defp link_parts("helyx-pair:1:" <> encoded),
    do: JSON.decode!(Base.url_decode64!(encoded, padding: false))

  defp key_pair, do: :crypto.generate_key(:eddsa, :ed25519)

  defp sign(private_key, bytes),
    do: Base.encode64(:crypto.sign(:eddsa, :none, bytes, [private_key, :ed25519]))

  defp hello_frame(fields),
    do: Map.merge(%{"type" => "hello", "protocol" => WebSocket.protocol()}, fields)

  defp pair_hello(nonce, link, keys \\ nil) do
    keys = keys || key_pair()
    {public_key, private_key} = keys
    %{"p" => pin, "k" => kind, "n" => name, "t" => token} = link_parts(link)
    text = Pairing.signature_text(pin, kind, name, Base.decode64!(nonce))

    hello =
      hello_frame(%{
        "role" => kind,
        "client" => name,
        "pair" => %{
          "proof" => WireClient.proof(nonce, token),
          "public_key" => Base.encode64(public_key),
          "signature" => sign(private_key, text)
        }
      })

    {hello, keys}
  end

  defp signature_hello(nonce, pin, {_public_key, private_key}, name) do
    text = Pairing.signature_text(pin, "client", name, Base.decode64!(nonce))
    hello_frame(%{"role" => "client", "client" => name, "signature" => sign(private_key, text)})
  end

  # A pairing over TLS, its welcome, and the keys that paired.
  defp pair(context, link) do
    keys = key_pair()

    {socket, reply} =
      TlsClient.open(context.port, context.tls.pin, fn nonce ->
        elem(pair_hello(nonce, link, keys), 0)
      end)

    {socket, reply, keys}
  end

  defp direct_hello(link) do
    nonce = :crypto.strong_rand_bytes(32)
    {hello, _keys} = pair_hello(Base.encode64(nonce), link)
    {nonce, hello}
  end

  describe "the pairing operations on the loopback listener" do
    setup context, do: serve(context)

    test "link payload, pair.list, and idempotent pair.revoke lifecycle", context do
      {link1, expires_ms} = link(context)
      assert expires_ms == Pairing.link_ms()

      assert %{"a" => "127.0.0.1:0", "p" => pin, "k" => "client", "n" => "mac", "t" => token} =
               link_parts(link1)

      assert pin == context.tls.pin
      assert String.length(token) == 43

      socket = WireClient.open(context.loop, @token)
      {peer1, {:frame, %{"type" => "welcome"}}, _keys} = pair(context, link1)

      assert %{"ok" => true, "result" => %{"peers" => [peer]}} = req(socket, "1", "pair.list")
      assert %{"kind" => "client", "name" => "mac", "connected" => true} = peer
      assert %{"ok" => true, "result" => res} = req(socket, "2", "pair.revoke", @mac)
      assert res == %{}
      assert %{"ok" => true, "result" => %{"peers" => []}} = req(socket, "3", "pair.list")
      assert {:close, 4401} = TlsClient.until_close(peer1)
      :ssl.close(peer1)

      # Operator path deletes the Hub row without owning the socket; pair.revoke still closes it.
      {link2, _expires} = link(context)
      {peer2, {:frame, %{"type" => "welcome"}}, _keys} = pair(context, link2)
      assert :ok = Hub.revoke_peer(context.hub, "client", "mac")
      assert %{"ok" => true, "result" => res} = req(socket, "4", "pair.revoke", @mac)
      assert res == %{}
      assert {:close, 4401} = TlsClient.until_close(peer2)
      :ssl.close(peer2)
      :gen_tcp.close(socket)
    end

    test "pair.create and pair.revoke reject invalid params (including retired hands)", context do
      socket = WireClient.open(context.loop, @token)

      for {op, params} <- [
            {"pair.create", %{"kind" => "client", "name" => "Mac"}},
            {"pair.create", %{"kind" => "client", "name" => "maç"}},
            {"pair.create", %{"kind" => "client", "name" => String.duplicate("a", 65)}},
            {"pair.create", %{"kind" => "hands", "name" => "mac"}},
            {"pair.create", %{"kind" => "robot", "name" => "mac"}},
            {"pair.create", Map.put(@mac, "extra", true)},
            {"pair.revoke", %{"kind" => 1, "name" => 2}},
            {"pair.revoke", %{"kind" => "client", "name" => 2}},
            {"pair.revoke", %{"kind" => "hands", "name" => "mac"}}
          ] do
        assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
                 req(socket, "1", op, params)
      end

      # 64 bytes is the longest valid name; pairing and listeners still serve after bad_params.
      max_name = String.duplicate("a", 64)

      assert %{"ok" => true, "result" => %{"link" => _link}} =
               req(socket, "2", "pair.create", %{"kind" => "client", "name" => max_name})

      assert %{"ok" => true} = req(socket, "3", "sessions.live")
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
      assert %{"ok" => true, "result" => %{"peers" => []}} = req(socket, "1", "pair.list")

      {client_link, _expires} = link(context, "laptop")
      {peer, {:frame, %{"type" => "welcome"}}, _keys} = pair(context, client_link)
      assert %{"ok" => true, "result" => %{"peers" => [row]}} = req(socket, "2", "pair.list")
      assert %{"kind" => "client", "name" => "laptop"} = row

      :ssl.close(peer)
      :gen_tcp.close(socket)
    end

    test "each listener has its own connection gate and public saturation spares loopback",
         context do
      {:transport, inner, :supervisor, _} =
        List.keyfind(Supervisor.which_children(context.transport), :transport, 0)

      children = Supervisor.which_children(inner)
      {_, loop_gate, :worker, _} = List.keyfind(children, Helyx.Transport.WebSocket.Gate, 0)
      {_, public_gate, :worker, _} = List.keyfind(children, :public_gate, 0)
      assert loop_gate != public_gate
      assert WebSocket.max_connections() == 64

      # Fill the public gate with upgrades that send no `hello`; loopback must stay open.
      public =
        for _ <- 1..WebSocket.max_connections() do
          {:ok, socket} = TlsClient.upgrade(context.port, context.tls.pin)
          socket
        end

      loop = WireClient.open(context.loop, @token)
      assert %{"ok" => true} = req(loop, "1", "sessions.live")
      :gen_tcp.close(loop)
      Enum.each(public, &:ssl.close/1)
    end

    test "pairing enforces operator access on custom authorities and fails closed without access/4",
         context do
      public = [ip: {127, 0, 0, 1}, port: 0, address: "127.0.0.1:0"]

      for {id, mod} <- [deny: DenyOperatorAuthority, no_access: NoAccessAuthority] do
        ws =
          start_supervised!(
            {WebSocket,
             core: context.core,
             port: 0,
             authority: {mod, nil},
             public: public,
             tls: context.tls,
             pairing: context.hub},
            id: id
          )

        socket = WireClient.open(WebSocket.port(ws))

        assert %{"ok" => false, "error" => %{"code" => "forbidden"}} =
                 req(socket, "1", "pair.create", @mac)

        :gen_tcp.close(socket)
      end

      server = WireClient.open(context.loop, @token)

      assert %{"ok" => true, "result" => %{"link" => _link}} =
               req(server, "2", "pair.create", @mac)

      :gen_tcp.close(server)
    end

    test "a server with no public listener answers no_public_listener", %{tmp_dir: dir} do
      core = start_core(dir, :plain_core)
      plain = start_supervised!({WebSocket, core: core, port: 0, token: @token}, id: :plain)
      socket = WireClient.open(WebSocket.port(plain), @token)

      for {op, params} <- [{"pair.create", @mac}, {"pair.list", %{}}] do
        assert %{"ok" => false, "error" => %{"code" => "no_public_listener"}} =
                 req(socket, "1", op, params)
      end

      :gen_tcp.close(socket)
    end
  end

  describe "the pairing handshake on the public listener" do
    setup context, do: serve(context)

    test "a pairing, then a second connection with the key alone, and pair.create is unknown_op",
         %{tls: tls} = context do
      {link, _expires} = link(context)
      {socket, reply, keys} = pair(context, link)
      assert {:frame, %{"type" => "welcome"}} = reply
      assert %{"ok" => true} = TlsClient.request(socket, "1", "sessions.live", %{})

      # Pairing ops are loopback-only; the public listener must reject them.
      assert %{"ok" => false, "error" => %{"code" => "unknown_op"}} =
               TlsClient.request(socket, "2", "pair.create", @mac)

      :ssl.close(socket)

      {second, reply} =
        TlsClient.open(context.port, tls.pin, fn nonce ->
          signature_hello(nonce, tls.pin, keys, "mac")
        end)

      assert {:frame, %{"type" => "welcome"}} = reply
      assert %{"ok" => true} = TlsClient.request(second, "3", "sessions.live", %{})
      :ssl.close(second)
    end

    test "invalid pairing keys, bad signatures, wrong names, and reused links close with 4401",
         %{tls: tls} = context do
      {link, _expires} = link(context)
      other_keys = key_pair()

      # Bad key, wrong proof, and wrong signature are rejected without consuming the link.
      pre_pair_cases = [
        {:bad_public_key,
         fn nonce ->
           {hello, _keys} = pair_hello(nonce, link)
           put_in(hello, ["pair", "public_key"], Base.encode64(<<1, 2, 3>>))
         end},
        {:wrong_proof,
         fn nonce ->
           {hello, _keys} = pair_hello(nonce, link)
           put_in(hello, ["pair", "proof"], WireClient.proof(nonce, "wrong"))
         end},
        {:wrong_initial_signature,
         fn nonce ->
           {hello, _keys} = pair_hello(nonce, link)
           {_pub, other_priv} = other_keys
           put_in(hello, ["signature"], sign(other_priv, Base.decode64!(nonce)))
         end}
      ]

      for {label, build_hello} <- pre_pair_cases do
        {sock, reply} = TlsClient.open(context.port, tls.pin, build_hello)
        assert reply == {:close, 4401}, "expected 4401 for #{label}"
        :ssl.close(sock)
      end

      {socket, {:frame, %{"type" => "welcome"}}, keys} = pair(context, link)
      :ssl.close(socket)

      {_public, private} = keys

      nonce_only_hello = fn nonce ->
        hello_frame(%{
          "role" => "client",
          "client" => "mac",
          "signature" => sign(private, Base.decode64!(nonce))
        })
      end

      # Reconnect must sign domain-separated signature_text with the paired key and name;
      # a consumed link cannot be replayed.
      cases = [
        {:wrong_key, fn nonce -> signature_hello(nonce, tls.pin, other_keys, "mac") end},
        {:nonce_only, nonce_only_hello},
        {:unknown_peer, fn nonce -> signature_hello(nonce, tls.pin, keys, "other") end},
        {:reused_link, fn nonce -> elem(pair_hello(nonce, link), 0) end}
      ]

      for {label, build_hello} <- cases do
        {sock, reply} = TlsClient.open(context.port, tls.pin, build_hello)
        assert reply == {:close, 4401}, "expected 4401 for #{label}"
        :ssl.close(sock)
      end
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
        TlsClient.send_frame(socket, hello_frame(hello))
        assert {:close, 4401} = TlsClient.until_close(socket)
        :ssl.close(socket)
      end

      # Loopback listener also rejects role: "hands" with 4400.
      {:ok, loop_bad} = WireClient.upgrade(context.loop)
      nonce = WireClient.challenge(loop_bad)

      WireClient.send_frame(
        loop_bad,
        Map.merge(WireClient.hello(nonce, @token), %{"role" => "hands", "runner" => "mac"})
      )

      assert {:close, 4400} = WireClient.until_close(loop_bad)
      :gen_tcp.close(loop_bad)

      # The loopback listener of the same transport still answers.
      loop = WireClient.open(context.loop, @token)
      assert %{"ok" => true} = req(loop, "1", "sessions.live")
      :gen_tcp.close(loop)
    end

    @tag :slow
    test "a Hub that does not answer closes with 4503, not a connection crash", context do
      {link, _expires} = link(context)
      {socket, {:frame, %{"type" => "welcome"}}, keys} = pair(context, link)
      :ssl.close(socket)

      :sys.suspend(context.hub)

      try do
        {other, reply} =
          TlsClient.open(context.port, context.tls.pin, fn nonce ->
            signature_hello(nonce, context.tls.pin, keys, "mac")
          end)

        assert reply == {:close, 4503}
        :ssl.close(other)
      after
        :sys.resume(context.hub)
      end
    end
  end

  describe "Pairing lifecycle, caps, Hub failures, and secret redaction" do
    setup context, do: start_hub(context)

    test "an expired link is refused, and at most max_links links wait", context do
      clock = :counters.new(1, [])
      :counters.put(clock, 1, 0)
      pairing = start_pairing(context, clock: fn -> :counters.get(clock, 1) end)

      {:ok, %{"link" => link}} = Pairing.create(pairing, "client", "mac")
      {nonce, hello} = direct_hello(link)
      :counters.put(clock, 1, Pairing.link_ms() + 1)

      assert {:close, 4401} = Pairing.hello(pairing, nonce, hello, self())
      assert Pairing.list(pairing) == {:ok, []}

      # Separate Pairing instance with frozen clock enforces the max_links cap.
      capped = start_pairing(context)
      assert Pairing.max_links() == 16

      for n <- 1..Pairing.max_links() do
        assert {:ok, %{"link" => _link}} = Pairing.create(capped, "client", "mac#{n}")
      end

      assert Pairing.create(capped, "client", "one_too_many") == {:error, :too_many_links}
    end

    test "Pairing closes 4503 on unreachable Hub and preserves link on caller death", context do
      unreachable = start_pairing(context, hub: :no_such_hub)
      {:ok, %{"link" => bad_link}} = Pairing.create(unreachable, "client", "mac")
      {bad_nonce, bad_hello} = direct_hello(bad_link)
      assert {:close, 4503} = Pairing.hello(unreachable, bad_nonce, bad_hello, self())

      pairing = start_pairing(context)
      {:ok, %{"link" => link}} = Pairing.create(pairing, "client", "mac")
      {nonce, hello} = direct_hello(link)
      hub_pid = GenServer.whereis(context.hub)
      :sys.suspend(context.hub)

      try do
        {caller, ref} = spawn_monitor(fn -> Pairing.hello(pairing, nonce, hello, self()) end)

        # Hub is suspended so Pairing's Hub call queues; kill caller before the row is written.
        Events.wait_until(fn ->
          {:message_queue_len, n} = Process.info(hub_pid, :message_queue_len)
          n > 0
        end)

        Process.exit(caller, :kill)
        assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
      after
        :sys.resume(context.hub)
      end

      # Sync through Pairing.list so the dead caller's hello finishes; link stays pending.
      assert {:ok, _peers} = Pairing.list(pairing)
      {nonce2, hello2} = direct_hello(link)
      assert {:ok, "client", "mac"} = Pairing.hello(pairing, nonce2, hello2, self())
    end

    test "the link hash is out of the state and out of a crash report", context do
      pairing = start_pairing(context)
      {:ok, %{"link" => client_link}} = Pairing.create(pairing, "client", "phone")
      %{"t" => client_token} = link_parts(client_link)
      raw_hash = :crypto.hash(:sha256, client_token)
      secrets = [client_token, Base.encode16(raw_hash), inspect(raw_hash)]

      state = inspect(:sys.get_state(pairing), limit: :infinity)
      Enum.each(secrets, fn secret -> refute state =~ secret end)

      Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          send(pairing, :boom)
          assert_receive {:EXIT, ^pairing, _reason}
        end)

      Enum.each(secrets, fn secret -> refute log =~ secret end)
    end
  end
end
