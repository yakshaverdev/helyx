defmodule Helyx.Tool.WebFetchTest do
  # Boundary tests for `Helyx.Tool.WebFetch`: arguments, SSRF address rules,
  # redirects, bounds, charsets, DNS pinning, and live Mint TCP/TLS transport.
  # Not async: tests mutate the :web_fetch_req_options app env.
  use ExUnit.Case, async: false

  alias Helyx.Tool.WebFetch
  alias Plug.Conn
  alias Req.Response

  # Records pinned outgoing Req requests (URL, Host, timeout options) and
  # delegates response construction to a callback stored in ETS.
  defmodule Capture do
    @moduledoc false
    def run(request) do
      [{:responder, responder}] = :ets.lookup(:web_fetch_capture, :responder)
      opt = &Req.Request.get_option(request, &1)

      entry = %{
        url: URI.to_string(request.url),
        host: Req.Request.get_header(request, "host"),
        connect_options: opt.(:connect_options),
        receive_timeout: opt.(:receive_timeout),
        request_timeout: opt.(:request_timeout)
      }

      :ets.insert(:web_fetch_capture, {:request, System.unique_integer([:monotonic]), entry})
      {request, responder.(request)}
    end
  end

  @public [{93, 184, 216, 34}]
  @public_v6 {0x2606, 0x2800, 0x0220, 1, 0x0248, 0x1893, 0x25C8, 0x1946}

  setup do
    Application.put_env(:helyx_plugins, :web_fetch_req_options, [])
    on_exit(fn -> Application.delete_env(:helyx_plugins, :web_fetch_req_options) end)
  end

  defp run(args), do: WebFetch.run(args, System.tmp_dir!())
  defp url(path \\ "/"), do: "http://docs.example" <> path
  defp fetch(target \\ url()), do: run(%{"url" => target})

  defp mint(uri, addrs, opts, deadline),
    do: WebFetch.mint_request(URI.new!(uri), addrs, opts, deadline)

  defp ip!(str) do
    {:ok, addr} = :inet.parse_strict_address(String.to_charlist(str))
    addr
  end

  defp resolver(ipv4, ipv6 \\ []) do
    fn
      _host, :inet -> {:ok, ipv4}
      _host, :inet6 -> {:ok, ipv6}
    end
  end

  defp public_resolver, do: resolver(@public)
  defp put_opts(opts), do: Application.put_env(:helyx_plugins, :web_fetch_req_options, opts)

  defp put_plug(plug, resolver \\ nil),
    do: put_opts(plug: plug, resolver: resolver || public_resolver())

  defp stub(status, type, body, resolver \\ nil) do
    plug = fn conn ->
      conn = if type, do: Conn.put_resp_header(conn, "content-type", type), else: conn
      Conn.send_resp(conn, status, body)
    end

    put_plug(plug, resolver)
  end

  defp send_text(conn, body),
    do: conn |> Conn.put_resp_header("content-type", "text/plain") |> Conn.send_resp(200, body)

  defp send_redirect(conn, location),
    do: conn |> Conn.put_resp_header("location", location) |> Conn.send_resp(302, "")

  defp put_capture(responder, resolver \\ nil) do
    case :ets.whereis(:web_fetch_capture) do
      :undefined -> :ets.new(:web_fetch_capture, [:named_table, :public, :bag])
      _ref -> :ets.delete_all_objects(:web_fetch_capture)
    end

    :ets.insert(:web_fetch_capture, {:responder, responder})
    put_opts(adapter: Capture, resolver: resolver || public_resolver())
  end

  defp captured_requests do
    :web_fetch_capture
    |> :ets.lookup(:request)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 2))
  end

  defp req_resp(status, {header, value} \\ {"content-type", "text/plain"}),
    do: Response.put_header(Response.new(status: status), header, value)

  defp rebinding_resolver(host, second_ip, counter) do
    fn
      ^host, :inet -> if bump(counter) == 1, do: {:ok, @public}, else: {:ok, [second_ip]}
      _other, _family -> {:ok, []}
    end
  end

  defp counter, do: :counters.new(1, [])

  defp bump(counter) do
    :counters.add(counter, 1, 1)
    :counters.get(counter, 1)
  end

  test "validates url, scheme, port, max_bytes, and unknown arguments" do
    stub(200, "text/plain", "abcdef")
    head = "http://docs.example/ (200, text/plain)\n"
    max_u = WebFetch.max_url_bytes()
    max_b = WebFetch.max_bytes()

    # URL byte bound (including multibyte UTF-8 over byte limit but under char count)
    prefix = "http://docs.example/"
    at = prefix <> String.duplicate("a", max_u - byte_size(prefix))
    assert byte_size(at) == max_u
    assert {:ok, text} = fetch(at)
    assert String.starts_with?(text, at)
    assert {:ok, _} = fetch(binary_part(at, 0, byte_size(at) - 1))

    long_utf8 = prefix <> String.duplicate("é", 1_020)
    assert byte_size(long_utf8) > max_u and String.length(long_utf8) < max_u

    # max_bytes truncation, UTF-8 char boundary, and default bound
    assert run(%{"url" => url(), "max_bytes" => 3}) == {:ok, head <> "abc\n[… cut …]"}
    assert run(%{"url" => url(), "max_bytes" => max_b}) == {:ok, head <> "abcdef"}
    assert fetch() == {:ok, head <> "abcdef"}

    stub(200, "text/plain", "aéé")
    assert run(%{"url" => url(), "max_bytes" => 4}) == {:ok, head <> "aé\n[… cut …]"}
    assert run(%{"url" => url(), "max_bytes" => 5}) == {:ok, head <> "aéé"}

    stub(200, "text/plain", String.duplicate("a", max_b + 10))
    assert {:ok, cut_default} = fetch()
    assert String.ends_with?(cut_default, "\n[… cut …]")
    assert byte_size(cut_default) == byte_size(head) + max_b + byte_size("\n[… cut …]")

    stub(200, "text/plain", "ok")
    url_len_err = "url must be a string of 1 to #{max_u} bytes"
    max_bytes_err = "max_bytes must be an integer from 1 to #{max_b}"
    scheme_err = "url must be an http or https URL"

    bad_cases = [
      {%{}, "url is required"},
      {%{"url" => nil}, "url is required"},
      {%{"url" => 1}, "url must be a string"},
      {%{"url" => at <> "a"}, url_len_err},
      {%{"url" => long_utf8}, url_len_err},
      {%{"url" => url(), "bytes" => 3}, "bytes is not an argument"},
      {%{"url" => url(), "max_bytes" => 0}, max_bytes_err},
      {%{"url" => url(), "max_bytes" => -1}, max_bytes_err},
      {%{"url" => url(), "max_bytes" => max_b + 1}, max_bytes_err},
      {%{"url" => url(), "max_bytes" => 1.0}, "max_bytes must be an integer"},
      {%{"url" => url(), "max_bytes" => "3"}, "max_bytes must be an integer"},
      {%{"url" => url(), "max_bytes" => true}, "max_bytes must be an integer"},
      {%{"url" => "ftp://docs.example/x"}, scheme_err},
      {%{"url" => "file:///etc/passwd"}, scheme_err},
      {%{"url" => "javascript:alert(1)"}, scheme_err},
      {%{"url" => "//docs.example/x"}, scheme_err},
      {%{"url" => "not a url"}, "url is not a valid URL"},
      {%{"url" => "http://exa mple.com/"}, "url is not a valid URL"},
      {%{"url" => "http://"}, "url has no host"},
      {%{"url" => "https://docs.example:99999/"}, "url has an invalid port"},
      {%{"url" => "http://docs.example:0/"}, "url has an invalid port"},
      {%{"url" => "http://docs.example:65536/"}, "url has an invalid port"}
    ]

    for {args, expected} <- bad_cases do
      assert run(args) == {:error, expected}, inspect(args)
    end
  end

  test "enforces public address rules for resolved IPs, literals, and unresolved hosts" do
    # Public IPv4 and IPv6 addresses are accepted.
    stub(200, "text/plain", "ok")
    assert {:ok, _} = fetch()
    stub(200, "text/plain", "ok", resolver([], [@public_v6]))
    assert {:ok, _} = fetch()

    # Loopback, RFC1918, link-local, unspecified, CGNAT, reserved, and multicast IPv4
    private_v4 = ~w(
      127.0.0.1 10.1.2.3 172.16.0.1 172.31.255.255 192.168.1.1 169.254.169.254
      0.0.0.0 100.64.0.1 100.127.255.255 192.0.0.1 198.18.0.1 224.0.0.1 255.255.255.255
    )

    # NAT64 (well-known & local-use), 6to4, Teredo, multicast, loopback, unspecified,
    # link-local, deprecated site-local, ULA, and IPv4-mapped private IPv6
    private_v6 = ~w(
      64:ff9b::7f00:1 64:ff9b:1::1 2002:7f00:1::1 2001::1 ff02::1 ::1 ::
      fe80::1 fe80::ffff:fe00:1 fec0::1 feff::1 fc00::1 fdff::1 ::ffff:7f00:1 ::ffff:a00:1
    )

    # One private address among public answers must still reject the host.
    mixed = {@public, [ip!("::ffff:c0a8:1")]}

    cases =
      Enum.map(private_v4, &{[ip!(&1)], []}) ++ Enum.map(private_v6, &{[], [ip!(&1)]}) ++ [mixed]

    for {ipv4, ipv6} <- cases do
      put_opts(resolver: resolver(ipv4, ipv6))
      assert fetch() == {:error, "the address is not public"}, inspect({ipv4, ipv6})
    end

    # Address literals bypass the resolver and are refused even when it returns a public IP.
    put_opts(resolver: public_resolver())

    literals = ~w(
      127.0.0.1 [::1] 169.254.169.254 10.0.0.1 0.0.0.0
      [fe80::1] [fec0::1] [64:ff9b:1::1] [2001::1]
    )

    for host <- literals do
      assert fetch("http://" <> host <> "/") == {:error, "the address is not public"}, host
    end

    put_opts(resolver: fn _host, _family -> {:error, :nxdomain} end)
    assert fetch() == {:error, "the host did not resolve: docs.example"}
  end

  test "follows redirects up to the bound and refuses unsafe or malformed targets" do
    # Relative redirect updates the final URL reported on the first line.
    put_plug(fn conn ->
      case conn.request_path do
        "/old" -> send_redirect(conn, "/new")
        "/new" -> send_text(conn, "here")
      end
    end)

    assert fetch(url("/old")) == {:ok, "http://docs.example/new (200, text/plain)\nhere"}

    # Redirect loop stops at max_redirects() + 1 requests.
    loop_count = counter()

    put_plug(fn conn ->
      bump(loop_count)
      send_redirect(conn, "/again")
    end)

    assert {:error, loop_err} = fetch()
    assert loop_err =~ "redirects more than #{WebFetch.max_redirects()} times"
    assert :counters.get(loop_count, 1) == WebFetch.max_redirects() + 1

    # Exactly max_redirects() hops ending in 200 succeeds.
    ok_count = counter()

    put_plug(fn conn ->
      if bump(ok_count) <= WebFetch.max_redirects(),
        do: send_redirect(conn, "/again"),
        else: send_text(conn, "end")
    end)

    assert {:ok, text} = fetch()
    assert String.ends_with?(text, "(200, text/plain)\nend")

    # Redirect without a Location header is refused.
    stub(301, "text/plain", "")
    assert fetch() == {:error, "the 301 response has no location"}

    # Redirects to private IPs, non-HTTP schemes, or invalid ports are refused.
    redirect_resolver = fn
      "docs.example", :inet -> {:ok, @public}
      "internal.example", :inet -> {:ok, [{10, 1, 2, 3}]}
      _host, _family -> {:ok, []}
    end

    bad_targets = [
      {"http://internal.example/secret", "the address is not public"},
      {"file:///etc/passwd", "url must be an http or https URL"},
      {"https://docs.example:99999/next", "url has an invalid port"},
      {"http://docs.example:0/next", "url has an invalid port"}
    ]

    for {location, error} <- bad_targets do
      put_plug(&send_redirect(&1, location), redirect_resolver)
      assert fetch() == {:error, error}, location
    end
  end

  test "handles download bounds, content types, charsets, and error status codes" do
    dl = WebFetch.download_bytes()

    # Download byte bound: exact limit, 1 byte over, and split multibyte UTF-8 at the boundary.
    stub(200, "text/plain", String.duplicate("a", dl))
    assert {:ok, at_bound} = fetch()
    refute at_bound =~ "download bound"
    assert String.ends_with?(at_bound, "a\n[… cut …]")

    stub(200, "text/plain", String.duplicate("a", dl + 1))
    assert {:ok, over} = fetch()
    assert over =~ "[the body is over the #{dl}-byte download bound]"

    stub(200, "text/plain", "a" <> String.duplicate("é", div(dl, 2)))
    assert {:ok, split_utf8} = fetch()
    assert split_utf8 =~ "download bound"

    # Accepted content types, HTML-to-text conversion, and charsets
    stub(200, "text/html; charset=utf-8", "<h1>Title</h1><p>Body</p>")
    assert fetch() == {:ok, "http://docs.example/ (200, text/html)\nTitle\n\nBody"}

    accepted = [
      {"text/plain", "plain", "plain"},
      {"text/markdown", "# md", "# md"},
      {"application/json", "{\"a\":1}", "{\"a\":1}"},
      {"application/xml", "<x/>", "<x/>"},
      {"application/ld+json", "{}", "{}"},
      {"image/svg+xml", "<svg/>", "<svg/>"},
      {"text/plain; charset=utf-8", "héllo", "héllo"},
      {"text/plain; charset=ISO-8859-1", "h" <> <<0xE9>> <> "llo", "héllo"},
      {"text/plain; charset=latin1", <<0xE9>>, "é"}
    ]

    for {type, body, expected_tail} <- accepted do
      stub(200, type, body)
      assert {:ok, text} = fetch()
      assert String.ends_with?(text, "\n" <> expected_tail), type
    end

    # Rejected content types and charsets
    rejected = [
      {"application/octet-stream", <<0, 1, 2>>,
       "the content type is application/octet-stream, which the tool does not read"},
      {"image/png", "png", "the content type is image/png, which the tool does not read"},
      {nil, "x", "the response has no content type"},
      {"text/plain; charset=windows-1252", "x", "the charset windows-1252 is not supported"},
      {"text/plain; charset=utf-8", <<0xFF, 0xFE>>, "the page is not valid UTF-8"}
    ]

    for {type, body, expected} <- rejected do
      stub(200, type, body)
      assert fetch() == {:error, expected}, inspect(type)
    end

    # HTTP >= 400 error responses and error body truncation
    stub(404, "text/html", "<h1>Not found</h1><p>no page</p>")
    assert fetch() == {:error, "http://docs.example/ (404, text/html)\nNot found\n\nno page"}

    err_max = WebFetch.max_error_bytes()
    stub(500, "text/plain", String.duplicate("x", err_max + 100))
    assert {:error, err_cut} = fetch()
    assert byte_size(err_cut) == byte_size("http://docs.example/ (500, text/plain)\n") + err_max
  end

  test "pins validated IPs against DNS rebinding across initial requests and redirects" do
    # Initial request queries DNS once and pins the validated IP with the original Host header.
    lookups = counter()
    initial_resolver = rebinding_resolver("rebind.example", {127, 0, 0, 1}, lookups)
    put_capture(fn _ -> req_resp(200) end, initial_resolver)

    assert fetch("https://rebind.example/page") ==
             {:ok, "https://rebind.example/page (200, text/plain)\n"}

    assert :counters.get(lookups, 1) == 1
    assert [%{url: "https://93.184.216.34/page", host: ["rebind.example"]}] = captured_requests()

    # Redirect hop re-resolves DNS and refuses when it rebinds to the link-local metadata IP.
    hop_lookups = counter()
    hop_resolver = rebinding_resolver("rebind.example", {169, 254, 169, 254}, hop_lookups)
    put_capture(fn _ -> req_resp(302, {"location", "/next"}) end, hop_resolver)
    assert fetch("https://rebind.example/first") == {:error, "the address is not public"}
    assert length(captured_requests()) == 1

    # Non-default ports, IPv6, and cross-host redirects each pin their checked IP and Host.
    hop_responder = fn request ->
      case request.url.path do
        "/start" -> req_resp(302, {"location", "https://ipv6.example:8443/final"})
        "/final" -> req_resp(200)
      end
    end

    cross_resolver = fn
      "start.example", :inet -> {:ok, @public}
      "ipv6.example", :inet6 -> {:ok, [@public_v6]}
      _host, _family -> {:ok, []}
    end

    put_capture(hop_responder, cross_resolver)

    assert fetch("https://start.example:9443/start") ==
             {:ok, "https://ipv6.example:8443/final (200, text/plain)\n"}

    assert Enum.map(captured_requests(), &Map.take(&1, [:url, :host])) == [
             %{url: "https://93.184.216.34:9443/start", host: ["start.example:9443"]},
             %{
               url: "https://[2606:2800:220:1:248:1893:25c8:1946]:8443/final",
               host: ["ipv6.example:8443"]
             }
           ]
  end

  test "enforces deadlines, multi-address fallback, transport errors, and option validation" do
    # Deadline bounds receive/request timeouts; connect_options stays nil for the default pool.
    put_capture(fn _ -> req_resp(200) end)
    assert fetch() == {:ok, "http://docs.example/ (200, text/plain)\n"}

    assert [%{connect_options: nil, receive_timeout: recv, request_timeout: req}] =
             captured_requests()

    assert recv in 1..WebFetch.deadline_ms()
    assert req in 1..WebFetch.deadline_ms()

    # Multi-address fallback retries the next validated IP on connect failure, not HTTP 500.
    addrs = [{93, 184, 216, 34}, {93, 184, 216, 35}]

    fallback_responder = fn request ->
      if request.url.host == "93.184.216.34",
        do: %Req.TransportError{reason: :econnrefused},
        else: req_resp(200)
    end

    put_capture(fallback_responder, resolver(addrs))

    assert fetch("https://multi.example/ok") ==
             {:ok, "https://multi.example/ok (200, text/plain)\n"}

    assert Enum.map(captured_requests(), & &1.url) == [
             "https://93.184.216.34/ok",
             "https://93.184.216.35/ok"
           ]

    put_capture(fn _ -> req_resp(500) end, resolver(addrs))

    assert fetch("https://multi.example/fail") ==
             {:error, "https://multi.example/fail (500, text/plain)\n"}

    assert length(captured_requests()) == 1

    # Transport error surfaces its human-readable reason.
    put_capture(fn _ -> %Req.TransportError{reason: :econnrefused} end)
    assert fetch() == {:error, "the request failed: connection refused"}

    # Invalid :web_fetch_req_options app env values are rejected.
    for bad <- [%{}, [:a], [resolver: :nope], "nope"] do
      put_opts(bad)
      assert {:error, text} = fetch()
      assert text =~ "web_fetch options", inspect(bad)
    end

    # Configurable Req options cannot override mandatory redirect/into/retry invariants.
    put_opts(
      plug: fn conn ->
        case conn.request_path do
          "/from" -> send_redirect(conn, "/to")
          "/to" -> send_text(conn, "hello world")
        end
      end,
      redirect: true,
      follow_redirects: true,
      into: "",
      resolver: public_resolver()
    )

    assert fetch(url("/from")) == {:ok, "http://docs.example/to (200, text/plain)\nhello world"}
  end

  test "mint tcp transport handles fallback, download cap, header pinning, and ipv6" do
    parent = self()
    port = start_tcp_server(parent, 4)
    deadline = System.monotonic_time(:millisecond) + 5_000

    # ::1 fails on the IPv4-only listener, so Mint falls back to 127.0.0.1.
    assert {:ok, %{status: 200, headers: headers}, {"ok-body", false}} =
             mint(
               "http://fallback.example:#{port}/hello?x=1",
               [{0, 0, 0, 0, 0, 0, 0, 1}, {127, 0, 0, 1}],
               [],
               deadline
             )

    assert headers["content-type"] == ["text/plain"]
    assert_receive {:tcp_request, raw}
    assert raw =~ "GET /hello?x=1 HTTP/1.1\r\n"
    assert raw =~ "host: fallback.example:#{port}\r\n"

    # Body over the download bound is cut cleanly at download_bytes().
    assert {:ok, %{status: 200}, {body, true}} =
             mint("http://fallback.example:#{port}/over", [{127, 0, 0, 1}], [], deadline)

    assert_receive {:tcp_request, _over_raw}
    assert byte_size(body) == WebFetch.download_bytes()

    # Configured list/map headers are forwarded without Host or Accept-Encoding spoofing.
    hdr_url = "http://headers.example:#{port}/check"
    host_line = "host: headers.example:#{port}\r\n"

    list_opts = [
      headers: [
        {"X-Test", "from-list"},
        {"Host", "spoof.example"},
        {"Accept-Encoding", "gzip"},
        {"Accept", "text/plain"}
      ]
    ]

    map_opts = [
      headers: %{"X-Map" => "from-map", "host" => "evil.example", user_agent: "helyx-test"}
    ]

    header_cases = [
      {list_opts,
       [
         host_line,
         "accept-encoding: identity\r\n",
         "x-test: from-list\r\n",
         "accept: text/plain\r\n"
       ], ~w(spoof.example gzip text/markdown)},
      {map_opts, [host_line, "x-map: from-map\r\n", "user-agent: helyx-test\r\n"],
       ~w(evil.example)}
    ]

    for {opts, expected, forbidden} <- header_cases do
      assert {:ok, %{status: 200}, {"ok-body", false}} =
               mint(hdr_url, [{127, 0, 0, 1}], opts, deadline)

      assert_receive {:tcp_request, hdr_raw}
      assert_raw_headers(hdr_raw, expected, forbidden)
    end

    # IPv6 listener: verifies inet6 connection and bracketed Host header for IPv6 literal.
    check_ipv6_loopback(parent, deadline)
  end

  @tag :tmp_dir
  test "mint https verifies TLS hostname, sends SNI + Host, and leaks zero Finch pools or atoms",
       %{tmp_dir: dir} do
    {ca_path, cert_path, key_path} = generate_test_cert!(dir)

    {:ok, listen} =
      :ssl.listen(0, [
        :binary,
        ip: {127, 0, 0, 1},
        active: false,
        reuseaddr: true,
        certfile: String.to_charlist(cert_path),
        keyfile: String.to_charlist(key_path)
      ])

    {:ok, {_ip, port}} = :ssl.sockname(listen)
    parent = self()
    start_supervised!({Task, fn -> serve_tls_loop(listen, parent) end}, restart: :temporary)
    on_exit(fn -> :ssl.close(listen) end)

    deadline = System.monotonic_time(:millisecond) + 10_000
    opts = [connect_options: [transport_opts: [cacertfile: ca_path]]]

    # Valid hostname matching cert SAN succeeds even though we dial 127.0.0.1.
    assert {:ok, %{status: 200, headers: headers}, {"tls-ok", false}} =
             mint("https://tls.example:#{port}/secure?k=v", [{127, 0, 0, 1}], opts, deadline)

    assert headers["content-type"] == ["text/plain"]
    assert_receive {:tls_request, ~c"tls.example", raw}
    assert raw =~ "GET /secure?k=v HTTP/1.1\r\n"
    assert raw =~ "host: tls.example:#{port}\r\n"

    # Wrong hostname fails TLS verification.
    assert {:error, "the request failed: " <> _} =
             mint("https://wrong.example:#{port}/", [{127, 0, 0, 1}], opts, deadline)

    # Warm up once, then hit 20 distinct HTTPS hostnames: zero Finch pools, zero atom growth.
    assert_tls_host("host-0.multi.example", port, opts, deadline)
    assert Process.whereis(Req.FinchSupervisor) != nil
    finch_before = DynamicSupervisor.which_children(Req.FinchSupervisor)
    atoms_before = :erlang.system_info(:atom_count)

    for i <- 1..20 do
      assert_tls_host("host-#{i}.multi.example", port, opts, deadline)
    end

    assert DynamicSupervisor.which_children(Req.FinchSupervisor) == finch_before
    assert :erlang.system_info(:atom_count) == atoms_before
  end

  defp assert_raw_headers(raw, expected, forbidden) do
    Enum.each(expected, fn line -> assert raw =~ line end)
    Enum.each(forbidden, fn bad -> refute raw =~ bad end)
  end

  defp assert_tls_host(host, port, opts, deadline) do
    assert {:ok, %{status: 200}, {"tls-ok", false}} =
             mint("https://#{host}:#{port}/", [{127, 0, 0, 1}], opts, deadline)

    expected_sni = String.to_charlist(host)
    assert_receive {:tls_request, ^expected_sni, _}
  end

  defp start_tcp_server(parent, count) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    start_supervised!({Task, fn -> serve_tcp(listen, parent, count) end}, restart: :temporary)
    on_exit(fn -> :gen_tcp.close(listen) end)
    port
  end

  defp check_ipv6_loopback(parent, deadline) do
    opts = [:binary, :inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}, active: false, reuseaddr: true]

    case :gen_tcp.listen(0, opts) do
      {:ok, listen} -> run_ipv6_check(listen, parent, deadline)
      {:error, _reason} -> :ok
    end
  end

  defp run_ipv6_check(listen, parent, deadline) do
    {:ok, port} = :inet.port(listen)
    server = Task.async(fn -> serve_tcp(listen, parent, 1) end)

    try do
      assert {:ok, %{status: 200}, {"ok-body", false}} =
               mint("http://[::1]:#{port}/v6", [{0, 0, 0, 0, 0, 0, 0, 1}], [], deadline)

      assert_receive {:tcp_request, v6_raw}
      assert v6_raw =~ "host: [::1]:#{port}\r\n"
    after
      :gen_tcp.close(listen)
      Task.shutdown(server, :brutal_kill)
    end
  end

  defp http_ok(body) do
    "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\n" <>
      "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
  end

  defp serve_tcp(_listen, _parent, 0), do: :ok

  defp serve_tcp(listen, parent, remaining) do
    case :gen_tcp.accept(listen, 5_000) do
      {:ok, socket} ->
        raw = read_http_head(:gen_tcp, socket, "")
        send(parent, {:tcp_request, raw})

        body =
          if raw =~ "GET /over ",
            do: String.duplicate("a", WebFetch.download_bytes() + 1_024),
            else: "ok-body"

        _ = :gen_tcp.send(socket, http_ok(body))
        :gen_tcp.close(socket)
        serve_tcp(listen, parent, remaining - 1)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve_tls_loop(listen, parent) do
    case :ssl.transport_accept(listen, 5_000) do
      {:ok, transport_socket} ->
        handle_tls_conn(transport_socket, parent)
        serve_tls_loop(listen, parent)

      {:error, _reason} ->
        :ok
    end
  end

  defp handle_tls_conn(transport_socket, parent) do
    case :ssl.handshake(transport_socket, 5_000) do
      {:ok, socket} ->
        {:ok, [{:sni_hostname, sni}]} = :ssl.connection_information(socket, [:sni_hostname])
        raw = read_http_head(:ssl, socket, "")
        send(parent, {:tls_request, sni, raw})
        _ = :ssl.send(socket, http_ok("tls-ok"))
        :ssl.close(socket)

      {:error, _reason} ->
        :ssl.close(transport_socket)
    end
  end

  defp read_http_head(mod, socket, acc) do
    with false <- String.contains?(acc, "\r\n\r\n"),
         {:ok, chunk} <- mod.recv(socket, 0, 5_000) do
      read_http_head(mod, socket, acc <> chunk)
    else
      _ -> acc
    end
  end

  defp openssl!(args), do: {_, 0} = System.cmd("openssl", args, stderr_to_stdout: true)

  defp generate_test_cert!(dir) do
    p = &Path.join(dir, &1)
    [ca_key, ca_cert, ca_cnf] = Enum.map(~w(ca.key ca.pem ca.cnf), p)
    [srv_key, srv_csr, srv_cert, srv_cnf] = Enum.map(~w(s.key s.csr s.pem s.cnf), p)

    File.write!(
      ca_cnf,
      "[req]\ndistinguished_name = dn\nx509_extensions = ext\nprompt = no\n" <>
        "[dn]\nCN = Helyx Test CA\n[ext]\nbasicConstraints = critical, CA:TRUE\n" <>
        "keyUsage = critical, keyCertSign, cRLSign\n"
    )

    File.write!(
      srv_cnf,
      "[req]\ndistinguished_name = dn\nreq_extensions = ext\nprompt = no\n" <>
        "[dn]\nCN = tls.example\n[ext]\nbasicConstraints = critical, CA:FALSE\n" <>
        "subjectAltName = DNS:tls.example, DNS:*.multi.example\n"
    )

    ec = ~w(-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes)

    openssl!(
      ["req", "-x509" | ec] ++
        ["-days", "1", "-keyout", ca_key, "-out", ca_cert, "-config", ca_cnf]
    )

    openssl!(["req", "-new" | ec] ++ ["-keyout", srv_key, "-out", srv_csr, "-config", srv_cnf])

    openssl!(
      ["x509", "-req", "-in", srv_csr, "-CA", ca_cert, "-CAkey", ca_key] ++
        ["-CAcreateserial", "-days", "1", "-out", srv_cert] ++
        ["-extensions", "ext", "-extfile", srv_cnf]
    )

    {ca_cert, srv_cert, srv_key}
  end
end
