defmodule CodingAgent.Tool.PreviewTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Tool.Preview

  @non_loopback ~w(
    https://example.com file:///etc/passwd http://169.254.169.254/latest/meta-data
    ftp://localhost/ http://localhost.example.com/ http://localhost@evil.example/
  )

  defp run(args, opts \\ []), do: Preview.run(args, System.tmp_dir!(), opts)

  defp stub(fun) do
    name = {__MODULE__, make_ref()}
    Req.Test.stub(name, fun)
    [req_options: [plug: {Req.Test, name}]]
  end

  defp resp(status, body, type \\ nil) do
    stub(fn conn ->
      conn = if type, do: Plug.Conn.put_resp_content_type(conn, type), else: conn
      Plug.Conn.send_resp(conn, status, body)
    end)
  end

  defp fake_browser(dir, name \\ "fake-chrome", body \\ nil) do
    path = Path.join(dir, name)

    script =
      body ||
        ~S"""
        #!/bin/sh
        for a in "$@"; do
          case "$a" in --screenshot=*) printf '\211PNG\r\n\032\n' >"${a#--screenshot=}" ;; esac
        done
        """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end

  test "status reports browser availability" do
    browser = System.find_executable("sh")
    assert {:ok, ok} = run(%{"action" => "status"}, browser: browser)
    assert ok =~ "screenshots: available (#{browser})" and ok =~ "fetch: available"

    assert {:ok, missing} = run(%{"action" => "status"}, browser: "/nonexistent/chrome")
    assert missing =~ "screenshots: unavailable" and missing =~ "Install Chromium"
    assert missing =~ "fetch: available"
  end

  test "fetch reports loopback HTML titles, non-HTML statuses, caps bodies, and blocks hosts" do
    html = resp(200, "<html><head><title>\n  My  App </title></head>hi</html>", "text/html")

    for url <- ~w(http://localhost:4000/ http://127.0.0.1:4000/x http://[::1]:4000/) do
      assert {:ok, text} = run(%{"action" => "fetch", "url" => url}, html)
      assert text =~ "GET #{url}\nstatus: 200\ncontent-type: text/html"
      assert text =~ "title: My App" and text =~ "hi</html>"
    end

    plain = resp(404, "<title>no</title>", "text/plain")
    assert {:ok, text} = run(%{"action" => "fetch", "url" => "http://localhost/"}, plain)
    assert text =~ "status: 404"
    refute text =~ "title:"

    big = resp(200, String.duplicate("a", 40_000))
    assert {:ok, text} = run(%{"action" => "fetch", "url" => "http://localhost/"}, big)
    assert text =~ "body (first 16384 of 40000 bytes):"
    [_, excerpt] = String.split(text, "bytes):\n", parts: 2)
    assert excerpt == String.duplicate("a", 16_384)

    blocked = stub(fn _conn -> flunk("the tool must not send a request") end)

    for url <- @non_loopback do
      assert {:error, err} = run(%{"action" => "fetch", "url" => url}, blocked)
      assert err =~ "only http(s) URLs on localhost", url
    end

    assert {:error, err} = run(%{"action" => "fetch"})
    assert err =~ "needs a \"url\""
  end

  @tag :tmp_dir
  test "screenshot returns a valid PNG media block and rejects bad URLs or failing browsers",
       %{tmp_dir: dir} do
    out = Path.join(dir, "out")
    browser = fake_browser(dir)
    url = "http://localhost:3000/"
    args = %{"action" => "screenshot", "url" => url, "width" => 640}

    assert {:ok, text, [block]} = run(args, browser: browser, output_dir: out)
    assert {:ok, ^block} = Helyx.UIBlock.check(block)
    assert %{"kind" => "media", "mime" => "image/png", "path" => path} = block
    assert {block["alt"], block["width"], block["height"]} == {url, 640, 800}
    assert Path.dirname(path) == out and text =~ path
    assert <<137, 80, 78, 71, _::binary>> = File.read!(path)

    blocked_dir = Path.join(dir, "blocked")
    File.mkdir_p!(blocked_dir)

    for bad <- @non_loopback do
      opts = [browser: browser, output_dir: blocked_dir]
      assert {:error, err} = run(%{"action" => "screenshot", "url" => bad}, opts)
      assert err =~ "only http(s) URLs on localhost", bad
    end

    assert File.ls!(blocked_dir) == []

    missing = [browser: Path.join(dir, "missing-chrome"), output_dir: dir]
    assert {:error, err} = run(%{"action" => "screenshot", "url" => url}, missing)
    assert err =~ "no headless browser found" and err =~ "Install Chromium or Google Chrome"

    fail = fake_browser(dir, "fail-chrome", "#!/bin/sh\necho boom\nexit 3\n")

    assert {:error, err} =
             run(%{"action" => "screenshot", "url" => url}, browser: fail, output_dir: dir)

    assert err =~ "status 3" and err =~ "boom"
  end

  @tag :tmp_dir
  test "screenshot prunes by mtime and filename tie-breaker", %{tmp_dir: dir} do
    out = Path.join(dir, "out")
    File.mkdir_p!(out)
    File.write!(Path.join(out, "keep-me.txt"), "unrelated")

    for i <- 1..5 do
      path = Path.join(out, "preview-zzzz00000000000#{i}.png")
      File.write!(path, <<137, 80, 78, 71, 13, 10, 26, 10>>)
      File.touch!(path, 1_700_000_000 - (6 - i) * 10)
    end

    opts = [browser: fake_browser(dir), output_dir: out, max_screenshots: 3]
    args = %{"action" => "screenshot", "url" => "http://localhost:3000/"}

    assert {:ok, _text, [%{"path" => first}]} = run(args, opts)
    # Single capture must bulk-prune 6 screenshots down to 3 (not just drop 1).
    assert length(File.ls!(out)) == 4
    File.touch!(first, 1_700_000_000)

    created =
      [first] ++
        for _ <- 1..3 do
          assert {:ok, _text, [%{"path" => path}]} = run(args, opts)
          File.touch!(path, 1_700_000_000)
          path
        end

    assert {:ok, _text, [%{"path" => last}]} = run(args, opts)
    kept = Enum.map(Enum.take(created, -2) ++ [last], &Path.basename/1)
    assert Enum.sort(File.ls!(out)) == Enum.sort(["keep-me.txt" | kept])
  end

  @tag :tmp_dir
  test "screenshot handles concurrent capture and pruning cleanly", %{tmp_dir: dir} do
    out = Path.join(dir, "concurrent")
    opts = [browser: fake_browser(dir), output_dir: out, max_screenshots: 1]
    args = %{"action" => "screenshot", "url" => "http://localhost:3000/"}

    paths =
      1..6
      |> Enum.map(fn _ -> Task.async(fn -> run(args, opts) end) end)
      |> Task.await_many(10_000)
      |> Enum.map(fn {:ok, _text, [%{"path" => path}]} -> path end)

    assert length(Enum.uniq(paths)) == 6
    assert [kept] = File.ls!(out)
    assert kept in Enum.map(paths, &Path.basename/1)
  end
end
