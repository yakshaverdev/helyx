defmodule Helyx.Tool.WebFetchTest do
  # The tool at its boundary: the arguments, the address rules, the redirect
  # chain, the bounds, the charset, and the result
  # (`Helyx.Tool.WebFetch`, `docs/features/web-fetch.md`). The `Req` adapter
  # is the stub of the application env, so no test opens a socket.
  # Not async: the tests set the :web_fetch_req_options app env.
  use ExUnit.Case, async: false

  alias Helyx.Tool.WebFetch

  # The `Req` adapter that a refused connection answers with, for the
  # transport-error test: a module, since a function is deprecated.
  defmodule Refused do
    @moduledoc false
    def run(request), do: {request, %Req.TransportError{reason: :econnrefused}}
  end

  # The `Req` adapter that records the time limits of its request and answers
  # a page, for the test of the deadline. A test that waited the deadline out
  # would hold the suite for its whole length, so the test reads the limits
  # that the hop gives `Req` instead.
  defmodule Spy do
    @moduledoc false
    def run(request) do
      option = fn key -> Req.Request.get_option(request, key) end

      :ets.insert(
        :web_fetch_spy,
        {:limits, option.(:connect_options), option.(:receive_timeout), option.(:request_timeout)}
      )

      response =
        Req.Response.new(status: 200) |> Req.Response.put_header("content-type", "text/plain")

      {request, response}
    end
  end

  # Records outgoing Req requests (pinned URL, Host header)
  # and delegates response construction to a callback stored in ETS.
  defmodule Capture do
    @moduledoc false
    def run(request) do
      [{:responder, responder}] = :ets.lookup(:web_fetch_capture, :responder)

      entry = %{
        url: URI.to_string(request.url),
        host: Req.Request.get_header(request, "host")
      }

      :ets.insert(:web_fetch_capture, {:request, System.unique_integer([:monotonic]), entry})
      {request, responder.(request)}
    end
  end

  # A public address, the one that the checks of these tests accept.
  @public [{93, 184, 216, 34}]

  setup do
    Application.put_env(:helyx_plugins, :web_fetch_req_options, [])
    on_exit(fn -> Application.delete_env(:helyx_plugins, :web_fetch_req_options) end)
  end

  defp run(args), do: WebFetch.run(args, System.tmp_dir!())

  defp url(path \\ "/"), do: "http://docs.example" <> path

  defp resolver(ipv4, ipv6 \\ []) do
    fn
      _host, :inet -> {:ok, ipv4}
      _host, :inet6 -> {:ok, ipv6}
    end
  end

  defp public_resolver, do: resolver(@public)

  # The stub of the request: the address rules still run, so every stub
  # carries the resolver that answers them.
  defp stub(status, type, body, resolver \\ nil) do
    plug = fn conn ->
      conn = if type, do: Plug.Conn.put_resp_header(conn, "content-type", type), else: conn
      Plug.Conn.send_resp(conn, status, body)
    end

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      plug: plug,
      resolver: resolver || public_resolver()
    )
  end

  defp only_resolver(resolver) do
    Application.put_env(:helyx_plugins, :web_fetch_req_options, resolver: resolver)
  end

  defp counter, do: :counters.new(1, [])

  defp bump(counter) do
    :counters.add(counter, 1, 1)
    :counters.get(counter, 1)
  end

  test "a missing url, and a url that is not a string, are error results" do
    stub(200, "text/plain", "x")

    assert run(%{}) == {:error, "url is required"}
    assert run(%{"url" => nil}) == {:error, "url is required"}
    assert run(%{"url" => 1}) == {:error, "url must be a string"}
  end

  test "the url bound counts bytes: the bound is fetched, one byte over is an error" do
    stub(200, "text/plain", "ok")
    prefix = "http://docs.example/"

    at = prefix <> String.duplicate("a", WebFetch.max_url_bytes() - byte_size(prefix))
    assert byte_size(at) == WebFetch.max_url_bytes()
    assert {:ok, text} = run(%{"url" => at})
    assert String.starts_with?(text, at)

    under = binary_part(at, 0, byte_size(at) - 1)
    assert {:ok, _text} = run(%{"url" => under})

    assert run(%{"url" => at <> "a"}) ==
             {:error, "url must be a string of 1 to #{WebFetch.max_url_bytes()} bytes"}
  end

  test "the url bound counts bytes, so a multibyte url of fewer characters is over it" do
    stub(200, "text/plain", "ok")

    # 1,020 characters of two bytes each: over the byte bound, under the
    # character count.
    long = "http://docs.example/" <> String.duplicate("é", 1_020)
    assert byte_size(long) > WebFetch.max_url_bytes()
    assert String.length(long) < WebFetch.max_url_bytes()

    assert run(%{"url" => long}) ==
             {:error, "url must be a string of 1 to #{WebFetch.max_url_bytes()} bytes"}
  end

  test "max_bytes is an integer from 1 to the bound, and the default is the bound" do
    stub(200, "text/plain", "abcdef")
    head = "http://docs.example/ (200, text/plain)\n"

    assert run(%{"url" => url(), "max_bytes" => 3}) == {:ok, head <> "abc\n[… cut …]"}
    assert run(%{"url" => url(), "max_bytes" => WebFetch.max_bytes()}) == {:ok, head <> "abcdef"}
    assert run(%{"url" => url()}) == {:ok, head <> "abcdef"}

    for bad <- [0, -1, WebFetch.max_bytes() + 1] do
      assert run(%{"url" => url(), "max_bytes" => bad}) ==
               {:error, "max_bytes must be an integer from 1 to #{WebFetch.max_bytes()}"},
             inspect(bad)
    end

    for bad <- [1.0, "3", true] do
      assert run(%{"url" => url(), "max_bytes" => bad}) ==
               {:error, "max_bytes must be an integer"},
             inspect(bad)
    end
  end

  test "a text over the default is cut at the bound with the marker" do
    body = String.duplicate("a", WebFetch.max_bytes() + 10)
    stub(200, "text/plain", body)

    assert {:ok, text} = run(%{"url" => url()})
    assert String.ends_with?(text, "\n[… cut …]")

    assert byte_size(text) ==
             byte_size("http://docs.example/ (200, text/plain)\n") + WebFetch.max_bytes() +
               byte_size("\n[… cut …]")
  end

  test "the cut of max_bytes keeps a character that it does not split" do
    stub(200, "text/plain", "aéé")
    head = "http://docs.example/ (200, text/plain)\n"

    # Four bytes of "aéé" split the second "é", so it is dropped.
    assert run(%{"url" => url(), "max_bytes" => 4}) == {:ok, head <> "aé\n[… cut …]"}
    assert run(%{"url" => url(), "max_bytes" => 5}) == {:ok, head <> "aéé"}
  end

  test "an argument that the schema does not name is an error result" do
    stub(200, "text/plain", "ok")
    assert run(%{"url" => url(), "bytes" => 3}) == {:error, "bytes is not an argument"}
  end

  test "a url that is not http or https, and one that does not parse, are error results" do
    stub(200, "text/plain", "ok")

    for bad <- [
          "ftp://docs.example/x",
          "file:///etc/passwd",
          "javascript:alert(1)",
          "//docs.example/x"
        ] do
      assert run(%{"url" => bad}) == {:error, "url must be an http or https URL"}, bad
    end

    for bad <- ["not a url", "http://exa mple.com/"] do
      assert run(%{"url" => bad}) == {:error, "url is not a valid URL"}, bad
    end

    assert run(%{"url" => "http://"}) == {:error, "url has no host"}
  end

  test "a url with a port outside 1..65_535 is an error result" do
    stub(200, "text/plain", "ok")

    for bad <- [
          "https://docs.example:99999/",
          "http://docs.example:0/",
          "http://docs.example:65536/"
        ] do
      assert run(%{"url" => bad}) == {:error, "url has an invalid port"}, bad
    end
  end

  test "a loopback, private, link-local, unique-local, or unspecified address is refused" do
    cases = [
      {[{127, 0, 0, 1}], []},
      {[{10, 1, 2, 3}], []},
      {[{172, 16, 0, 1}], []},
      {[{172, 31, 255, 255}], []},
      {[{192, 168, 1, 1}], []},
      {[{169, 254, 169, 254}], []},
      {[{0, 0, 0, 0}], []},
      {[{100, 64, 0, 1}], []},
      {[{100, 127, 255, 255}], []},
      {[{192, 0, 0, 1}], []},
      {[{198, 18, 0, 1}], []},
      {[{224, 0, 0, 1}], []},
      {[{255, 255, 255, 255}], []},
      # 127.0.0.1 in the NAT64 and the 6to4 form, local-use NAT64, Teredo, site-local, and multicast
      {[], [{0x64, 0xFF9B, 0, 0, 0, 0, 0x7F00, 0x0001}]},
      {[], [{0x64, 0xFF9B, 1, 0, 0, 0, 0, 1}]},
      {[], [{0x2002, 0x7F00, 0x0001, 0, 0, 0, 0, 1}]},
      {[], [{0x2001, 0, 0, 0, 0, 0, 0, 1}]},
      {[], [{0xFF02, 0, 0, 0, 0, 0, 0, 1}]},
      {[], [{0, 0, 0, 0, 0, 0, 0, 1}]},
      {[], [{0, 0, 0, 0, 0, 0, 0, 0}]},
      {[], [{0xFE80, 0, 0, 0, 0, 0, 0, 1}]},
      {[], [{0xFE80, 0, 0, 0, 0, 0xFFFF, 0xFE00, 0x0001}]},
      {[], [{0xFEC0, 0, 0, 0, 0, 0, 0, 1}]},
      {[], [{0xFEFF, 0, 0, 0, 0, 0, 0, 1}]},
      {[], [{0xFC00, 0, 0, 0, 0, 0, 0, 1}]},
      {[], [{0xFDFF, 0, 0, 0, 0, 0, 0, 1}]},
      # 127.0.0.1 and 10.0.0.1 in the IPv4-mapped form
      {[], [{0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001}]},
      {[], [{0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001}]},
      # one private address among the answers is enough
      {[{93, 184, 216, 34}], [{0, 0, 0, 0, 0, 0xFFFF, 0xC0A8, 0x0001}]}
    ]

    for {ipv4, ipv6} <- cases do
      only_resolver(resolver(ipv4, ipv6))

      assert run(%{"url" => url()}) == {:error, "the address is not public"},
             inspect({ipv4, ipv6})
    end
  end

  test "a public address in either family is fetched" do
    stub(200, "text/plain", "ok")
    assert {:ok, _text} = run(%{"url" => url()})

    stub(
      200,
      "text/plain",
      "ok",
      resolver([], [{0x2606, 0x2800, 0x0220, 1, 0x0248, 0x1893, 0x25C8, 0x1946}])
    )

    assert {:ok, _text} = run(%{"url" => url()})
  end

  test "a url whose host is a refused address literal is refused, whatever the resolver says" do
    only_resolver(public_resolver())

    for host <- [
          "127.0.0.1",
          "[::1]",
          "169.254.169.254",
          "10.0.0.1",
          "0.0.0.0",
          "[fe80::1]",
          "[fec0::1]",
          "[64:ff9b:1::1]",
          "[2001::1]"
        ] do
      assert run(%{"url" => "http://" <> host <> "/"}) == {:error, "the address is not public"},
             host
    end
  end

  test "a host that does not resolve is an error result" do
    only_resolver(fn _host, _family -> {:error, :nxdomain} end)

    assert run(%{"url" => url()}) == {:error, "the host did not resolve: docs.example"}
  end

  test "a redirect is followed to its page, and the first line names the final url" do
    plug = fn conn ->
      case conn.request_path do
        "/old" ->
          conn
          |> Plug.Conn.put_resp_header("location", "/new")
          |> Plug.Conn.send_resp(302, "")

        "/new" ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "text/plain")
          |> Plug.Conn.send_resp(200, "here")
      end
    end

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      plug: plug,
      resolver: public_resolver()
    )

    assert run(%{"url" => url("/old")}) ==
             {:ok, "http://docs.example/new (200, text/plain)\nhere"}
  end

  test "a redirect to a private address, and one to another scheme, are refused" do
    resolver = fn
      "docs.example", :inet -> {:ok, @public}
      "internal.example", :inet -> {:ok, [{10, 1, 2, 3}]}
      _host, _family -> {:ok, []}
    end

    for {location, error} <- [
          {"http://internal.example/secret", "the address is not public"},
          {"file:///etc/passwd", "url must be an http or https URL"}
        ] do
      plug = fn conn ->
        conn |> Plug.Conn.put_resp_header("location", location) |> Plug.Conn.send_resp(302, "")
      end

      Application.put_env(:helyx_plugins, :web_fetch_req_options,
        plug: plug,
        resolver: resolver
      )

      assert run(%{"url" => url()}) == {:error, error}, location
    end
  end

  test "a redirect to a port outside 1..65_535 is refused" do
    for location <- [
          "https://docs.example:99999/next",
          "http://docs.example:0/next"
        ] do
      plug = fn conn ->
        conn |> Plug.Conn.put_resp_header("location", location) |> Plug.Conn.send_resp(302, "")
      end

      Application.put_env(:helyx_plugins, :web_fetch_req_options,
        plug: plug,
        resolver: public_resolver()
      )

      assert run(%{"url" => url()}) == {:error, "url has an invalid port"}, location
    end
  end

  test "at most the bound of redirects is followed" do
    counter = counter()

    plug = fn conn ->
      bump(counter)

      conn
      |> Plug.Conn.put_resp_header("location", "/again")
      |> Plug.Conn.send_resp(302, "")
    end

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      plug: plug,
      resolver: public_resolver()
    )

    assert {:error, text} = run(%{"url" => url()})
    assert text =~ "redirects more than #{WebFetch.max_redirects()} times"
    assert :counters.get(counter, 1) == WebFetch.max_redirects() + 1
  end

  test "the bound of redirects that ends in a page is followed" do
    counter = counter()

    plug = fn conn ->
      if bump(counter) <= WebFetch.max_redirects() do
        conn
        |> Plug.Conn.put_resp_header("location", "/again")
        |> Plug.Conn.send_resp(302, "")
      else
        conn
        |> Plug.Conn.put_resp_header("content-type", "text/plain")
        |> Plug.Conn.send_resp(200, "end")
      end
    end

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      plug: plug,
      resolver: public_resolver()
    )

    assert {:ok, text} = run(%{"url" => url()})
    assert String.ends_with?(text, "(200, text/plain)\nend")
  end

  test "a redirect with no location is an error result" do
    stub(301, "text/plain", "")
    assert run(%{"url" => url()}) == {:error, "the 301 response has no location"}
  end

  test "a body of the download bound is read whole, and one byte more is cut at the bound" do
    stub(200, "text/plain", String.duplicate("a", WebFetch.download_bytes()))

    assert {:ok, at_bound} = run(%{"url" => url()})
    refute at_bound =~ "download bound"
    assert String.ends_with?(at_bound, "a\n[… cut …]")

    stub(200, "text/plain", String.duplicate("a", WebFetch.download_bytes() + 1))
    assert {:ok, over} = run(%{"url" => url()})
    assert over =~ "[the body is over the #{WebFetch.download_bytes()}-byte download bound]"
  end

  test "html becomes text, and a text, json, or xml body is returned as it is" do
    stub(200, "text/html; charset=utf-8", "<h1>Title</h1><p>Body</p>")

    assert run(%{"url" => url()}) ==
             {:ok, "http://docs.example/ (200, text/html)\nTitle\n\nBody"}

    for {type, body} <- [
          {"text/plain", "plain"},
          {"text/markdown", "# md"},
          {"application/json", "{\"a\":1}"},
          {"application/xml", "<x/>"},
          {"application/ld+json", "{}"},
          {"image/svg+xml", "<svg/>"}
        ] do
      stub(200, type, body)
      assert {:ok, text} = run(%{"url" => url()})
      assert String.ends_with?(text, "\n" <> body), type
    end
  end

  test "another content type is an error result that names it" do
    stub(200, "application/octet-stream", <<0, 1, 2>>)

    assert run(%{"url" => url()}) ==
             {:error,
              "the content type is application/octet-stream, which the tool does not read"}

    stub(200, "image/png", "png")

    assert run(%{"url" => url()}) ==
             {:error, "the content type is image/png, which the tool does not read"}
  end

  test "a response with no content type is an error result" do
    stub(200, nil, "x")
    assert run(%{"url" => url()}) == {:error, "the response has no content type"}
  end

  test "the charset decides the decode: utf-8, latin1, and iso-8859-1" do
    stub(200, "text/plain; charset=utf-8", "héllo")
    assert {:ok, text} = run(%{"url" => url()})
    assert String.ends_with?(text, "\nhéllo")

    stub(200, "text/plain; charset=ISO-8859-1", "h" <> <<0xE9>> <> "llo")
    assert {:ok, text} = run(%{"url" => url()})
    assert String.ends_with?(text, "\nhéllo")

    stub(200, "text/plain; charset=latin1", <<0xE9>>)
    assert {:ok, text} = run(%{"url" => url()})
    assert String.ends_with?(text, "\né")
  end

  test "another charset, and a body that is not valid utf-8, are error results" do
    stub(200, "text/plain; charset=windows-1252", "x")
    assert run(%{"url" => url()}) == {:error, "the charset windows-1252 is not supported"}

    stub(200, "text/plain; charset=utf-8", <<0xFF, 0xFE>>)
    assert run(%{"url" => url()}) == {:error, "the page is not valid UTF-8"}
  end

  test "a character that the download bound splits is dropped, not an error" do
    body = String.duplicate("é", div(WebFetch.download_bytes(), 2)) <> "é"
    stub(200, "text/plain", body)

    assert {:ok, text} = run(%{"url" => url()})
    assert text =~ "download bound"
  end

  test "a status of 400 or more is an error result with the status and the text" do
    stub(404, "text/html", "<h1>Not found</h1><p>no page</p>")

    assert run(%{"url" => url()}) ==
             {:error, "http://docs.example/ (404, text/html)\nNot found\n\nno page"}
  end

  test "the text of an error status is cut at the error bound" do
    body = String.duplicate("x", WebFetch.max_error_bytes() + 100)
    stub(500, "text/plain", body)

    assert {:error, text} = run(%{"url" => url()})

    assert byte_size(text) ==
             byte_size("http://docs.example/ (500, text/plain)\n") + WebFetch.max_error_bytes()
  end

  test "the deadline is the time limit of the request" do
    _table = :ets.new(:web_fetch_spy, [:named_table, :public])

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      adapter: Spy,
      resolver: public_resolver()
    )

    assert {:ok, text} = run(%{"url" => url()})
    assert text == "http://docs.example/ (200, text/plain)\n"

    assert [{:limits, connect, receive, request}] = :ets.lookup(:web_fetch_spy, :limits)
    # A connect option would start one pool for each value: the pool is the
    # default one, and the kill of the call bounds the connect.
    assert connect == nil
    assert receive in 1..WebFetch.deadline_ms()
    assert request in 1..WebFetch.deadline_ms()
  end

  test "dns rebinding cannot redirect a validated request to a private ip" do
    _table = :ets.new(:web_fetch_capture, [:named_table, :public, :bag])

    :ets.insert(
      :web_fetch_capture,
      {:responder,
       fn _request ->
         Req.Response.new(status: 200) |> Req.Response.put_header("content-type", "text/plain")
       end}
    )

    lookups = counter()

    rebinding_resolver = fn
      "rebind.example", :inet ->
        if bump(lookups) == 1, do: {:ok, @public}, else: {:ok, [{127, 0, 0, 1}]}

      _host, _family ->
        {:ok, []}
    end

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      adapter: Capture,
      resolver: rebinding_resolver
    )

    assert run(%{"url" => "https://rebind.example/page"}) ==
             {:ok, "https://rebind.example/page (200, text/plain)\n"}

    # The resolver was queried once for :inet, and the outgoing request pinned
    # the validated IP directly with Host set to rebind.example.
    assert :counters.get(lookups, 1) == 1

    assert [{:request, _, entry}] = :ets.lookup(:web_fetch_capture, :request)
    assert entry.url == "https://93.184.216.34/page"
    assert entry.host == ["rebind.example"]
  end

  test "non-default ports, ipv6 addresses, and redirect hops each pin their checked ip" do
    _table = :ets.new(:web_fetch_capture, [:named_table, :public, :bag])
    ipv6 = {0x2606, 0x2800, 0x0220, 1, 0x0248, 0x1893, 0x25C8, 0x1946}

    :ets.insert(
      :web_fetch_capture,
      {:responder,
       fn request ->
         case request.url.path do
           "/start" ->
             Req.Response.new(status: 302)
             |> Req.Response.put_header("location", "https://ipv6.example:8443/final")

           "/final" ->
             Req.Response.new(status: 200)
             |> Req.Response.put_header("content-type", "text/plain")
         end
       end}
    )

    resolver = fn
      "start.example", :inet -> {:ok, @public}
      "ipv6.example", :inet6 -> {:ok, [ipv6]}
      _host, _family -> {:ok, []}
    end

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      adapter: Capture,
      resolver: resolver
    )

    assert run(%{"url" => "https://start.example:9443/start"}) ==
             {:ok, "https://ipv6.example:8443/final (200, text/plain)\n"}

    requests =
      :web_fetch_capture
      |> :ets.lookup(:request)
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.map(&elem(&1, 2))

    assert requests == [
             %{
               url: "https://93.184.216.34:9443/start",
               host: ["start.example:9443"]
             },
             %{
               url: "https://[2606:2800:220:1:248:1893:25c8:1946]:8443/final",
               host: ["ipv6.example:8443"]
             }
           ]
  end

  test "multi-address fallback tries the next validated address on connect failure, not HTTP errors" do
    _table = :ets.new(:web_fetch_capture, [:named_table, :public, :bag])
    addr1 = {93, 184, 216, 34}
    addr2 = {93, 184, 216, 35}

    :ets.insert(
      :web_fetch_capture,
      {:responder,
       fn request ->
         if request.url.host == "93.184.216.34" do
           %Req.TransportError{reason: :econnrefused}
         else
           Req.Response.new(status: 200)
           |> Req.Response.put_header("content-type", "text/plain")
         end
       end}
    )

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      adapter: Capture,
      resolver: resolver([addr1, addr2])
    )

    assert run(%{"url" => "https://multi.example/ok"}) ==
             {:ok, "https://multi.example/ok (200, text/plain)\n"}

    urls =
      :web_fetch_capture
      |> :ets.lookup(:request)
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.map(&elem(&1, 2).url)

    assert urls == ["https://93.184.216.34/ok", "https://93.184.216.35/ok"]

    # An HTTP 500 response from the first address does not retry the second.
    :ets.delete_all_objects(:web_fetch_capture)

    :ets.insert(
      :web_fetch_capture,
      {:responder,
       fn _request ->
         Req.Response.new(status: 500)
         |> Req.Response.put_header("content-type", "text/plain")
       end}
    )

    assert run(%{"url" => "https://multi.example/fail"}) ==
             {:error, "https://multi.example/fail (500, text/plain)\n"}

    assert length(:ets.lookup(:web_fetch_capture, :request)) == 1
  end

  test "mint transport falls back across validated addresses, enforces download cap, and handles ipv6" do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    parent = self()

    server =
      start_supervised!({Task, fn -> serve_tcp(listen, parent, 2) end}, restart: :temporary)

    on_exit(fn ->
      :gen_tcp.close(listen)
      _ = server
    end)

    deadline = System.monotonic_time(:millisecond) + 5_000
    target = URI.new!("http://fallback.example:#{port}/hello?x=1")

    # ::1 fails to connect on this IPv4-only listener, so Mint falls back to 127.0.0.1.
    assert {:ok, %{status: 200, headers: headers}, {"ok-body", false}} =
             WebFetch.mint_request(
               target,
               [{0, 0, 0, 0, 0, 0, 0, 1}, {127, 0, 0, 1}],
               [],
               deadline
             )

    assert headers["content-type"] == ["text/plain"]
    assert_receive {:tcp_request, raw}
    assert raw =~ "GET /hello?x=1 HTTP/1.1\r\n"
    assert raw =~ "host: fallback.example:#{port}\r\n"

    # Body over the download bound is cut cleanly without reading forever.
    over_url = URI.new!("http://fallback.example:#{port}/over")

    assert {:ok, %{status: 200}, {body, true}} =
             WebFetch.mint_request(over_url, [{127, 0, 0, 1}], [], deadline)

    assert_receive {:tcp_request, _over_raw}
    assert byte_size(body) == WebFetch.download_bytes()

    # IPv6 listener: verifies inet6 connection and bracketed Host header for IPv6 literal.
    case :gen_tcp.listen(0, [
           :binary,
           :inet6,
           ip: {0, 0, 0, 0, 0, 0, 0, 1},
           active: false,
           reuseaddr: true
         ]) do
      {:ok, v6_listen} ->
        {:ok, v6_port} = :inet.port(v6_listen)
        v6_server = Task.async(fn -> serve_tcp(v6_listen, parent, 1) end)

        try do
          v6_url = URI.new!("http://[::1]:#{v6_port}/v6")

          assert {:ok, %{status: 200}, {"ok-body", false}} =
                   WebFetch.mint_request(v6_url, [{0, 0, 0, 0, 0, 0, 0, 1}], [], deadline)

          assert_receive {:tcp_request, v6_raw}
          assert v6_raw =~ "host: [::1]:#{v6_port}\r\n"
        after
          :gen_tcp.close(v6_listen)
          Task.shutdown(v6_server, :brutal_kill)
        end

      {:error, _reason} ->
        :ok
    end
  end

  test "mint transport preserves configured headers without overriding host" do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    parent = self()

    server =
      start_supervised!({Task, fn -> serve_tcp(listen, parent, 2) end}, restart: :temporary)

    on_exit(fn ->
      :gen_tcp.close(listen)
      _ = server
    end)

    deadline = System.monotonic_time(:millisecond) + 5_000
    target = URI.new!("http://headers.example:#{port}/check")

    list_opts = [
      headers: [
        {"X-Test", "from-list"},
        {"Host", "spoof.example"},
        {"Accept-Encoding", "gzip"},
        {"Accept", "text/plain"}
      ]
    ]

    assert {:ok, %{status: 200}, {"ok-body", false}} =
             WebFetch.mint_request(target, [{127, 0, 0, 1}], list_opts, deadline)

    assert_receive {:tcp_request, list_raw}
    assert list_raw =~ "host: headers.example:#{port}\r\n"
    refute list_raw =~ "spoof.example"
    assert list_raw =~ "accept-encoding: identity\r\n"
    refute list_raw =~ "gzip"
    assert list_raw =~ "x-test: from-list\r\n"
    assert list_raw =~ "accept: text/plain\r\n"
    refute list_raw =~ "text/markdown"

    map_opts = [
      headers: %{"X-Map" => "from-map", "host" => "evil.example", user_agent: "helyx-test"}
    ]

    assert {:ok, %{status: 200}, {"ok-body", false}} =
             WebFetch.mint_request(target, [{127, 0, 0, 1}], map_opts, deadline)

    assert_receive {:tcp_request, map_raw}
    assert map_raw =~ "host: headers.example:#{port}\r\n"
    refute map_raw =~ "evil.example"
    assert map_raw =~ "x-map: from-map\r\n"
    assert map_raw =~ "user-agent: helyx-test\r\n"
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

    {:ok, port} = :ssl.sockname(listen) |> then(fn {:ok, {_ip, p}} -> {:ok, p} end)
    parent = self()

    _server =
      start_supervised!({Task, fn -> serve_tls_loop(listen, parent) end}, restart: :temporary)

    on_exit(fn -> :ssl.close(listen) end)

    deadline = System.monotonic_time(:millisecond) + 10_000
    opts = [connect_options: [transport_opts: [cacertfile: ca_path]]]

    # Valid hostname matching cert SAN succeeds even though we dial 127.0.0.1.
    ok_url = URI.new!("https://tls.example:#{port}/secure?k=v")

    assert {:ok, %{status: 200, headers: headers}, {"tls-ok", false}} =
             WebFetch.mint_request(ok_url, [{127, 0, 0, 1}], opts, deadline)

    assert headers["content-type"] == ["text/plain"]
    assert_receive {:tls_request, ~c"tls.example", raw}
    assert raw =~ "GET /secure?k=v HTTP/1.1\r\n"
    assert raw =~ "host: tls.example:#{port}\r\n"

    # Wrong hostname fails TLS verification.
    bad_url = URI.new!("https://wrong.example:#{port}/")

    assert {:error, "the request failed: " <> _} =
             WebFetch.mint_request(bad_url, [{127, 0, 0, 1}], opts, deadline)

    # Warm up once, then hit 20 distinct HTTPS hostnames: zero Finch pools, zero atom growth.
    warm_url = URI.new!("https://host-0.multi.example:#{port}/")

    assert {:ok, %{status: 200}, {"tls-ok", false}} =
             WebFetch.mint_request(warm_url, [{127, 0, 0, 1}], opts, deadline)

    assert_receive {:tls_request, ~c"host-0.multi.example", _}

    assert Process.whereis(Req.FinchSupervisor) != nil
    finch_before = finch_children()
    atoms_before = :erlang.system_info(:atom_count)

    for i <- 1..20 do
      host = "host-#{i}.multi.example"
      target = URI.new!("https://#{host}:#{port}/")

      assert {:ok, %{status: 200}, {"tls-ok", false}} =
               WebFetch.mint_request(target, [{127, 0, 0, 1}], opts, deadline)

      expected_sni = String.to_charlist(host)
      assert_receive {:tls_request, ^expected_sni, _}
    end

    assert finch_children() == finch_before
    assert :erlang.system_info(:atom_count) == atoms_before
  end

  defp finch_children do
    if Process.whereis(Req.FinchSupervisor),
      do: DynamicSupervisor.which_children(Req.FinchSupervisor),
      else: []
  end

  defp serve_tcp(_listen, _parent, 0), do: :ok

  defp serve_tcp(listen, parent, remaining) do
    case :gen_tcp.accept(listen, 5_000) do
      {:ok, socket} ->
        raw = read_http_head(:gen_tcp, socket, "")
        send(parent, {:tcp_request, raw})

        body =
          if raw =~ "GET /over ",
            do: String.duplicate("a", WebFetch.download_bytes() + 1024),
            else: "ok-body"

        resp =
          "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
            body

        _ = :gen_tcp.send(socket, resp)
        :gen_tcp.close(socket)
        serve_tcp(listen, parent, remaining - 1)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve_tls_loop(listen, parent) do
    case :ssl.transport_accept(listen, 5_000) do
      {:ok, transport_socket} ->
        case :ssl.handshake(transport_socket, 5_000) do
          {:ok, socket} ->
            {:ok, [{:sni_hostname, sni}]} = :ssl.connection_information(socket, [:sni_hostname])
            raw = read_http_head(:ssl, socket, "")
            send(parent, {:tls_request, sni, raw})

            resp =
              "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 6\r\nconnection: close\r\n\r\ntls-ok"

            _ = :ssl.send(socket, resp)
            :ssl.close(socket)

          {:error, _reason} ->
            :ssl.close(transport_socket)
        end

        serve_tls_loop(listen, parent)

      {:error, _reason} ->
        :ok
    end
  end

  defp read_http_head(mod, socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      case mod.recv(socket, 0, 5_000) do
        {:ok, chunk} -> read_http_head(mod, socket, acc <> chunk)
        {:error, _reason} -> acc
      end
    end
  end

  defp generate_test_cert!(dir) do
    ca_key = Path.join(dir, "ca.key")
    ca_cert = Path.join(dir, "ca.pem")
    ca_cnf = Path.join(dir, "ca.cnf")
    srv_key = Path.join(dir, "server.key")
    srv_csr = Path.join(dir, "server.csr")
    srv_cert = Path.join(dir, "server.pem")
    srv_cnf = Path.join(dir, "server.cnf")

    File.write!(ca_cnf, """
    [req]
    distinguished_name = dn
    x509_extensions = v3_ca
    prompt = no

    [dn]
    CN = Helyx Test CA

    [v3_ca]
    basicConstraints = critical, CA:TRUE
    keyUsage = critical, keyCertSign, cRLSign
    """)

    File.write!(srv_cnf, """
    [req]
    distinguished_name = dn
    req_extensions = v3_req
    prompt = no

    [dn]
    CN = tls.example

    [v3_req]
    basicConstraints = critical, CA:FALSE
    subjectAltName = DNS:tls.example, DNS:*.multi.example
    """)

    {_, 0} =
      System.cmd(
        "openssl",
        [
          "req",
          "-x509",
          "-newkey",
          "ec",
          "-pkeyopt",
          "ec_paramgen_curve:prime256v1",
          "-nodes",
          "-days",
          "1",
          "-keyout",
          ca_key,
          "-out",
          ca_cert,
          "-config",
          ca_cnf
        ],
        stderr_to_stdout: true
      )

    {_, 0} =
      System.cmd(
        "openssl",
        [
          "req",
          "-new",
          "-newkey",
          "ec",
          "-pkeyopt",
          "ec_paramgen_curve:prime256v1",
          "-nodes",
          "-keyout",
          srv_key,
          "-out",
          srv_csr,
          "-config",
          srv_cnf
        ],
        stderr_to_stdout: true
      )

    {_, 0} =
      System.cmd(
        "openssl",
        [
          "x509",
          "-req",
          "-in",
          srv_csr,
          "-CA",
          ca_cert,
          "-CAkey",
          ca_key,
          "-CAcreateserial",
          "-days",
          "1",
          "-out",
          srv_cert,
          "-extensions",
          "v3_req",
          "-extfile",
          srv_cnf
        ],
        stderr_to_stdout: true
      )

    {ca_cert, srv_cert, srv_key}
  end

  test "a redirect hop re-resolves and refuses when dns rebinds to a private ip" do
    _table = :ets.new(:web_fetch_capture, [:named_table, :public, :bag])

    :ets.insert(
      :web_fetch_capture,
      {:responder,
       fn _request ->
         Req.Response.new(status: 302) |> Req.Response.put_header("location", "/next")
       end}
    )

    lookups = counter()

    rebinding_resolver = fn
      "rebind.example", :inet ->
        if bump(lookups) == 1, do: {:ok, @public}, else: {:ok, [{169, 254, 169, 254}]}

      _host, _family ->
        {:ok, []}
    end

    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      adapter: Capture,
      resolver: rebinding_resolver
    )

    assert run(%{"url" => "https://rebind.example/first"}) ==
             {:error, "the address is not public"}

    assert length(:ets.lookup(:web_fetch_capture, :request)) == 1
  end

  test "a transport error is an error result with its reason" do
    Application.put_env(:helyx_plugins, :web_fetch_req_options,
      adapter: Refused,
      resolver: public_resolver()
    )

    assert run(%{"url" => url()}) == {:error, "the request failed: connection refused"}
  end

  test "a web_fetch options value that is not a keyword list with a resolver is an error result" do
    for bad <- [%{}, [:a], [resolver: :nope], "nope"] do
      Application.put_env(:helyx_plugins, :web_fetch_req_options, bad)
      assert {:error, text} = run(%{"url" => url()})
      assert text =~ "web_fetch options", inspect(bad)
    end
  end
end
