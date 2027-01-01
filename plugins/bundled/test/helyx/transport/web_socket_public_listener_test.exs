defmodule Helyx.Transport.WebSocket.PublicListenerTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.{TlsClient, WireClient}
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Pairing, PublicListener}

  @moduletag :tmp_dir

  test "parse_address, ensure_port, detect_addresses, and resolve enforce bounds and stability",
       %{
         tmp_dir: dir
       } do
    # Address validation: accepts IPv4, DNS, bracketed IPv6; rejects wildcards and bad ports.
    assert {:ok, %{host: "192.168.1.10", port: 7878, address: "192.168.1.10:7878"}} =
             PublicListener.parse_address("192.168.1.10:7878")

    assert {:ok, %{host: "box.ts.net", port: 4443, address: "box.ts.net:4443"}} =
             PublicListener.parse_address("box.ts.net:4443")

    assert {:ok, %{host: "fd7a:115c:a1e0::1", port: 7878, address: "[fd7a:115c:a1e0::1]:7878"}} =
             PublicListener.parse_address("[fd7a:115c:a1e0::1]:7878")

    for bad <- [
          "",
          "0.0.0.0:7878",
          "[::]:7878",
          "[::ffff:0.0.0.0]:80",
          "[box]:443",
          "a..b:443",
          "999.999.0.1:443",
          "0:7878",
          "0.0:7878",
          "0x0:80",
          "224.0.0.1:7878",
          "[ff02::1]:7878",
          "[fe80::1%eth0]:80",
          "192.168.1.10:0",
          "192.168.1.10:65536",
          "192.168.1.10",
          ":7878",
          "bad host:7878",
          "-bad.host:7878"
        ] do
      assert {:error, :invalid_address} = PublicListener.parse_address(bad),
             "expected invalid_address for #{inspect(bad)}"
    end

    # Port persistence: allocates once with 0600 inside 0700 tls/, tightens loose modes,
    # rejects oversized/corrupt/symlink port files and symlinked tls/ directories, and is race-safe.
    data_a = Path.join(dir, "port_persist")
    assert {:ok, port1} = PublicListener.ensure_port(data_a)
    assert port1 in 1..65_535
    port_file = Path.join([data_a, "tls", "public_port"])
    assert Bitwise.band(File.stat!(Path.dirname(port_file)).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(port_file).mode, 0o777) == 0o600
    assert {:ok, ^port1} = PublicListener.ensure_port(data_a)

    # Loose mode (0666) is tightened back to 0600 on read.
    File.chmod!(port_file, 0o666)
    assert {:ok, ^port1} = PublicListener.ensure_port(data_a)
    assert Bitwise.band(File.stat!(port_file).mode, 0o777) == 0o600

    # Oversized port file and corrupt content fail closed.
    File.write!(port_file, String.duplicate(" ", 64) <> "7443\n")

    assert {:error, {:public_port_file, ^port_file, {:too_large, _}}} =
             PublicListener.ensure_port(data_a)

    File.write!(port_file, "not-a-port\n")

    assert {:error, {:public_port_file, ^port_file, :invalid_port}} =
             PublicListener.ensure_port(data_a)

    # Symlinked public_port file is rejected.
    sym_target = Path.join(dir, "real_port")
    File.write!(sym_target, "7443\n")
    File.rm!(port_file)
    File.ln_s!(sym_target, port_file)

    assert {:error, {:public_port_file, ^port_file, {:not_regular, :symlink}}} =
             PublicListener.ensure_port(data_a)

    # Symlinked tls/ directory is rejected without touching target mode (even with explicit port).
    sym_dir_root = Path.join(dir, "sym_tls_root")
    target_dir = Path.join(dir, "outside_dir")
    File.mkdir_p!(sym_dir_root)
    File.mkdir_p!(target_dir)
    File.chmod!(target_dir, 0o755)
    File.ln_s!(target_dir, Path.join(sym_dir_root, "tls"))

    assert {:error, {:tls_folder, :symlink}} = PublicListener.ensure_port(sym_dir_root)

    assert {:error, {:tls_folder, :symlink}} =
             PublicListener.resolve(sym_dir_root,
               get_env: fn
                 "HELYX_PUBLIC_ADDRESS" -> "example.com:7443"
                 _ -> nil
               end
             )

    assert Bitwise.band(File.stat!(target_dir).mode, 0o777) == 0o755

    # Concurrent first-boot port allocation converges on a single winning port.
    race_dir = Path.join(dir, "port_race")

    race_ports =
      1..12
      |> Task.async_stream(
        fn i ->
          PublicListener.ensure_port(race_dir, allocate_port_fun: fn -> {:ok, 40_000 + i} end)
        end,
        max_concurrency: 12
      )
      |> Enum.map(fn {:ok, {:ok, p}} -> p end)

    assert length(Enum.uniq(race_ports)) == 1
    assert {:ok, hd(race_ports)} == PublicListener.ensure_port(race_dir)

    # Interface filtering: prefers default-route LAN IPv4 (never letting Tailscale exit node beat LAN),
    # skips docker/veth/lxdbr/vmnet/vboxnet/link-local, and preserves Tailscale even with many IPv6 routes.
    fake_ifaddrs = fn ->
      {:ok,
       [
         {~c"lo0", [flags: [:up, :loopback, :running], addr: {127, 0, 0, 1}]},
         {~c"docker0", [flags: [:up, :running], addr: {172, 17, 0, 1}]},
         {~c"br-abc123", [flags: [:up, :running], addr: {172, 18, 0, 1}]},
         {~c"lxdbr0", [flags: [:up, :running], addr: {10, 10, 0, 1}]},
         {~c"vmnet1", [flags: [:up, :running], addr: {192, 168, 56, 1}]},
         {~c"vboxnet0", [flags: [:up, :running], addr: {192, 168, 57, 1}]},
         {~c"veth99", [flags: [:up, :running], addr: {10, 200, 0, 2}]},
         {~c"eth0", [flags: [:up], addr: {192, 168, 99, 5}]},
         {~c"en0",
          [
            flags: [:up, :running],
            addr: {169, 254, 1, 2},
            addr: {192, 168, 1, 20},
            addr: {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            addr: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1},
            addr: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 2},
            addr: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 3},
            addr: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 4}
          ]},
         {~c"en1", [flags: [:up, :running], addr: {10, 0, 0, 5}]},
         {~c"utun3",
          [
            flags: [:up, :running, :pointtopoint],
            addr: {10, 99, 0, 2},
            addr: {100, 88, 12, 34},
            addr: {0xFD7A, 0x115C, 0xA1E0, 0, 0, 0, 0, 1}
          ]}
       ]}
    end

    assert {:ok, "10.0.0.5", ["192.168.1.20", "100.88.12.34", "fd7a:115c:a1e0::1", "2001:db8::1"]} =
             PublicListener.detect_addresses(
               ifaddrs_fun: fake_ifaddrs,
               default_route_ip_fun: fn -> {10, 0, 0, 5} end
             )

    # Tailscale exit node as default route does not outrank RFC1918 LAN IPv4.
    assert {:ok, "10.0.0.5", ["192.168.1.20", "100.88.12.34", "fd7a:115c:a1e0::1", "2001:db8::1"]} =
             PublicListener.detect_addresses(
               ifaddrs_fun: fake_ifaddrs,
               default_route_ip_fun: fn -> {100, 88, 12, 34} end
             )

    # IPv4-only bind (0.0.0.0) omits IPv6 routes and errors if only IPv6 exists.
    assert {:ok, {:enabled, pub_v4_only}} =
             PublicListener.resolve(Path.join(dir, "v4_only"),
               get_env: fn
                 "HELYX_PUBLIC_LISTEN" -> "0.0.0.0"
                 _ -> nil
               end,
               ifaddrs_fun: fake_ifaddrs,
               default_route_ip_fun: fn -> {10, 0, 0, 5} end
             )

    assert pub_v4_only.public[:ip] == {0, 0, 0, 0}
    assert pub_v4_only.address == "10.0.0.5:#{pub_v4_only.port}"

    assert pub_v4_only.routes == [
             "192.168.1.20:#{pub_v4_only.port}",
             "100.88.12.34:#{pub_v4_only.port}"
           ]

    v6_only_ifaddrs = fn ->
      {:ok,
       [{~c"utun3", [flags: [:up, :running], addr: {0xFD7A, 0x115C, 0xA1E0, 0, 0, 0, 0, 1}]}]}
    end

    assert {:error, :no_public_address} =
             PublicListener.resolve(Path.join(dir, "v4_no_v4"),
               get_env: fn
                 "HELYX_PUBLIC_LISTEN" -> "0.0.0.0"
                 _ -> nil
               end,
               ifaddrs_fun: v6_only_ifaddrs,
               default_route_ip_fun: fn -> nil end
             )

    loopback_only = fn ->
      {:ok, [{~c"lo0", [flags: [:up, :loopback, :running], addr: {127, 0, 0, 1}]}]}
    end

    assert {:error, :no_public_address} =
             PublicListener.detect_addresses(
               ifaddrs_fun: loopback_only,
               default_route_ip_fun: fn -> nil end
             )

    # Disabled by default when env unset or false (case-insensitive, even if address is set).
    empty_env = fn _ -> nil end
    assert {:ok, :disabled} = PublicListener.resolve(Path.join(dir, "off"), get_env: empty_env)

    for off_val <- ["false", "False", "OFF", "0", "no"] do
      assert {:ok, :disabled} =
               PublicListener.resolve(Path.join(dir, "off_#{off_val}"),
                 get_env: fn
                   "HELYX_PUBLIC_LISTEN" -> off_val
                   "HELYX_PUBLIC_ADDRESS" -> "example.com:7443"
                   _ -> nil
                 end
               )
    end

    # Explicit HELYX_PUBLIC_ADDRESS sets advertised address without inventing mismatched LAN routes.
    explicit_dir = Path.join(dir, "explicit")

    assert {:ok, {:enabled, pub}} =
             PublicListener.resolve(explicit_dir,
               get_env: fn
                 "HELYX_PUBLIC_ADDRESS" -> "mybox.ts.net:7443"
                 _ -> nil
               end
             )

    assert pub.address == "mybox.ts.net:7443"
    assert pub.port == 7443
    assert pub.routes == []
    assert pub.public[:port] == 7443
    assert is_binary(pub.tls.pin)

    # Explicit listen port takes precedence over advertised port (reverse-proxy / port-forwarding).
    assert {:ok, {:enabled, pub_fwd}} =
             PublicListener.resolve(explicit_dir,
               get_env: fn
                 "HELYX_PUBLIC_LISTEN" -> "127.0.0.1:8443"
                 "HELYX_PUBLIC_ADDRESS" -> "example.com:443"
                 _ -> nil
               end
             )

    assert pub_fwd.address == "example.com:443"
    assert pub_fwd.port == 8443
    assert pub_fwd.public[:ip] == {127, 0, 0, 1}
    assert pub_fwd.public[:port] == 8443

    # Explicit HELYX_PUBLIC_PORT overrides listen port and advertised port.
    assert {:ok, {:enabled, pub_override}} =
             PublicListener.resolve(explicit_dir,
               get_env: fn
                 "HELYX_PUBLIC_LISTEN" -> "127.0.0.1:8443"
                 "HELYX_PUBLIC_ADDRESS" -> "example.com:443"
                 "HELYX_PUBLIC_PORT" -> "9443"
                 _ -> nil
               end
             )

    assert pub_override.address == "example.com:443"
    assert pub_override.port == 9443
    assert pub_override.public[:ip] == {127, 0, 0, 1}
    assert pub_override.tls.pin == pub.tls.pin
  end

  test "WebSocket + Pairing emit bounded fallback routes and preserve port/pin across restart", %{
    tmp_dir: dir
  } do
    data_dir = Path.join(dir, "live_tls")
    File.mkdir_p!(data_dir)
    File.chmod!(data_dir, 0o700)

    core = :"core_pub_#{System.unique_integer([:positive])}"
    hub = :"hub_pub_#{System.unique_integer([:positive])}"
    token = "loopback-secret"

    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data_dir})
    start_supervised!({Hub, name: hub, core: core, server_token: fn -> token end})

    fake_ifaddrs = fn ->
      {:ok,
       [
         {~c"en0", [flags: [:up, :running], addr: {192, 168, 1, 55}]},
         {~c"utun4", [flags: [:up, :running, :pointtopoint], addr: {100, 64, 5, 6}]}
       ]}
    end

    resolve_opts = [
      get_env: fn
        "HELYX_PUBLIC_LISTEN" -> "auto"
        _ -> nil
      end,
      ifaddrs_fun: fake_ifaddrs,
      default_route_ip_fun: fn -> {192, 168, 1, 55} end
    ]

    assert {:ok, {:enabled, pub1}} = PublicListener.resolve(data_dir, resolve_opts)
    assert pub1.address == "192.168.1.55:#{pub1.port}"
    assert pub1.routes == ["100.64.5.6:#{pub1.port}"]

    # Bind loopback IP in test while advertising the resolved LAN + Tailscale routes.
    public1 = Keyword.put(pub1.public, :ip, {127, 0, 0, 1})

    transport1 =
      start_supervised!(
        {WebSocket,
         core: core,
         port: 0,
         authority: Hub.authority(hub),
         public: public1,
         tls: pub1.tls,
         pairing: hub},
        id: :ws_1
      )

    assert WebSocket.public_port(transport1) == pub1.port
    loop1 = WebSocket.port(transport1)

    loop_ws = WireClient.open(loop1, token)

    assert %{"ok" => true, "result" => %{"link" => link, "expires_ms" => 600_000}} =
             WireClient.request(loop_ws, "p1", "pair.create", %{
               "kind" => "client",
               "name" => "phone"
             })

    :gen_tcp.close(loop_ws)
    assert byte_size(link) <= 2_048
    "helyx-pair:1:" <> encoded = link
    payload = encoded |> Base.url_decode64!(padding: false) |> JSON.decode!()
    assert payload["a"] == "192.168.1.55:#{pub1.port}"
    assert payload["r"] == ["100.64.5.6:#{pub1.port}"]
    assert payload["p"] == pub1.tls.pin

    # Complete real TLS pairing over the bound public port, then stop and restart on the same persisted port.
    {pub_key, priv_key} = :crypto.generate_key(:eddsa, :ed25519)

    {paired_ws, welcome} =
      TlsClient.open(pub1.port, pub1.tls.pin, fn nonce ->
        text = Pairing.signature_text(pub1.tls.pin, "client", "phone", Base.decode64!(nonce))
        sig = Base.encode64(:crypto.sign(:eddsa, :none, text, [priv_key, :ed25519]))

        %{
          "type" => "hello",
          "protocol" => WebSocket.protocol(),
          "role" => "client",
          "client" => "phone",
          "pair" => %{
            "proof" => WireClient.proof(nonce, payload["t"]),
            "public_key" => Base.encode64(pub_key),
            "signature" => sig
          }
        }
      end)

    assert {:frame, %{"type" => "welcome"}} = welcome
    :ssl.close(paired_ws)
    stop_supervised!(:ws_1)

    # Second resolve + boot reuses exact same persisted port and TLS pin, so saved peer reconnects cleanly.
    assert {:ok, {:enabled, pub2}} = PublicListener.resolve(data_dir, resolve_opts)
    assert pub2.port == pub1.port
    assert pub2.tls.pin == pub1.tls.pin

    public2 = Keyword.put(pub2.public, :ip, {127, 0, 0, 1})

    transport2 =
      start_supervised!(
        {WebSocket,
         core: core,
         port: 0,
         authority: Hub.authority(hub),
         public: public2,
         tls: pub2.tls,
         pairing: hub},
        id: :ws_2
      )

    assert WebSocket.public_port(transport2) == pub1.port

    {reconnected_ws, welcome2} =
      TlsClient.open(pub2.port, pub2.tls.pin, fn nonce ->
        text = Pairing.signature_text(pub2.tls.pin, "client", "phone", Base.decode64!(nonce))
        sig = Base.encode64(:crypto.sign(:eddsa, :none, text, [priv_key, :ed25519]))

        %{
          "type" => "hello",
          "protocol" => WebSocket.protocol(),
          "role" => "client",
          "client" => "phone",
          "signature" => sig
        }
      end)

    assert {:frame, %{"type" => "welcome"}} = welcome2
    :ssl.close(reconnected_ws)

    # Pairing trims trailing fallback routes if long hostnames would exceed the 2,048-byte link cap.
    long_host = Enum.map_join(1..4, ".", fn _ -> String.duplicate("a", 58) end)

    many_routes =
      for i <- 1..8 do
        Enum.map_join(1..4, ".", fn _ -> String.duplicate("b", 55) end) <> ".r#{i}:7878"
      end

    {:ok, bounded_pairing} =
      Pairing.start_link(
        hub: hub,
        address: "#{long_host}:7878",
        routes: many_routes,
        pin: pub1.tls.pin
      )

    assert {:ok, %{"link" => bounded_link}} = Pairing.create(bounded_pairing, "client", "mac")
    assert byte_size(bounded_link) <= 2_048
    GenServer.stop(bounded_pairing)

    # WebSocket and Pairing reject wildcard and oversized primary addresses.
    assert {:error, :invalid_options} =
             WebSocket.start_link(
               core: core,
               port: 0,
               authority: Hub.authority(hub),
               public: [ip: {127, 0, 0, 1}, port: 0, address: "0.0.0.0:443"],
               tls: pub1.tls,
               pairing: hub
             )

    assert {:error, :invalid_address} =
             Pairing.start_link(
               hub: hub,
               address: "#{String.duplicate("a", 300)}:443",
               pin: pub1.tls.pin
             )
  end
end
