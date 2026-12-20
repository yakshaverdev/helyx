defmodule CodingAgent.Tool.PreviewTest do
  # The tool at its boundary: the loopback rule, the fetch report, and the
  # screenshot with a fake browser. `Req.Test` stubs the server, so no test
  # opens a socket.
  use ExUnit.Case, async: true

  alias CodingAgent.Tool.Preview

  @non_loopback [
    "https://example.com",
    "file:///etc/passwd",
    "http://169.254.169.254/latest/meta-data",
    "ftp://localhost/",
    "http://localhost.example.com/",
    "http://localhost@evil.example/"
  ]

  defp run(args, opts \\ []), do: Preview.run(args, System.tmp_dir!(), opts)

  defp stub(fun) do
    name = {__MODULE__, make_ref()}
    Req.Test.stub(name, fun)
    [req_options: [plug: {Req.Test, name}]]
  end

  # A fake browser that writes a PNG header to the path of `--screenshot=`.
  defp fake_browser(dir, body \\ nil) do
    path = Path.join(dir, "fake-chrome")

    script =
      body ||
        """
        #!/bin/sh
        for arg in "$@"; do
          case "$arg" in
            --screenshot=*) printf '\\211PNG\\r\\n\\032\\nfake' > "${arg#--screenshot=}" ;;
          esac
        done
        """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end

  describe "status" do
    test "reports a browser that is present" do
      browser = System.find_executable("sh")
      assert {:ok, text} = run(%{"action" => "status"}, browser: browser)
      assert text =~ "screenshots: available (#{browser})"
      assert text =~ "fetch: available"
    end

    test "explains how to install a browser when none is present" do
      assert {:ok, text} = run(%{"action" => "status"}, browser: "/nonexistent/chrome")
      assert text =~ "screenshots: unavailable"
      assert text =~ "Install Chromium"
      assert text =~ "fetch: available"
    end
  end

  describe "fetch" do
    test "reports the status, content type, title, and body of a loopback page" do
      opts =
        stub(fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/html")
          |> Plug.Conn.send_resp(200, "<html><head><title>\n  My  App </title></head>hi</html>")
        end)

      for url <- ["http://localhost:4000/", "http://127.0.0.1:4000/x", "http://[::1]:4000/"] do
        assert {:ok, text} = run(%{"action" => "fetch", "url" => url}, opts)
        assert text =~ "GET #{url}"
        assert text =~ "status: 200"
        assert text =~ "content-type: text/html"
        assert text =~ "title: My App"
        assert text =~ "hi</html>"
      end
    end

    test "reports a non-2xx status without a title for a non-HTML body" do
      opts =
        stub(fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(404, "<title>no</title>")
        end)

      assert {:ok, text} = run(%{"action" => "fetch", "url" => "http://localhost/"}, opts)
      assert text =~ "status: 404"
      refute text =~ "title:"
    end

    test "caps a large body at 16 KiB" do
      body = String.duplicate("a", 40_000)
      opts = stub(&Plug.Conn.send_resp(&1, 200, body))

      assert {:ok, text} = run(%{"action" => "fetch", "url" => "http://localhost/"}, opts)
      assert text =~ "body (first 16384 of 40000 bytes):"
      [_, excerpt] = String.split(text, "bytes):\n", parts: 2)
      assert excerpt == String.duplicate("a", 16_384)
    end

    test "rejects URLs that are not loopback http(s)" do
      opts = stub(fn _conn -> flunk("the tool must not send a request") end)

      for url <- @non_loopback do
        assert {:error, text} = run(%{"action" => "fetch", "url" => url}, opts)
        assert text =~ "only http(s) URLs on localhost"
      end
    end

    test "needs a url" do
      assert {:error, text} = run(%{"action" => "fetch"})
      assert text =~ "needs a \"url\""
    end
  end

  describe "screenshot" do
    @describetag :tmp_dir

    test "returns a media block of the PNG the browser wrote", %{tmp_dir: dir} do
      opts = [browser: fake_browser(dir), output_dir: Path.join(dir, "out")]
      args = %{"action" => "screenshot", "url" => "http://localhost:3000/", "width" => 640}

      assert {:ok, text, [block]} = run(args, opts)
      assert {:ok, ^block} = Helyx.UIBlock.check(block)

      assert %{
               "kind" => "media",
               "mime" => "image/png",
               "path" => path,
               "alt" => "http://localhost:3000/",
               "width" => 640,
               "height" => 800
             } = block

      assert Path.dirname(path) == Path.join(dir, "out")
      assert <<137, 80, 78, 71, _::binary>> = File.read!(path)
      assert text =~ path
    end

    test "fails cleanly when the browser writes no PNG", %{tmp_dir: dir} do
      opts = [browser: fake_browser(dir, "#!/bin/sh\necho boom\nexit 3\n"), output_dir: dir]
      args = %{"action" => "screenshot", "url" => "http://localhost:3000/"}

      assert {:error, text} = run(args, opts)
      assert text =~ "status 3"
      assert text =~ "boom"
    end

    test "rejects URLs that are not loopback http(s)", %{tmp_dir: dir} do
      opts = [browser: fake_browser(dir), output_dir: dir]

      for url <- @non_loopback do
        assert {:error, text} = run(%{"action" => "screenshot", "url" => url}, opts)
        assert text =~ "only http(s) URLs on localhost"
      end

      assert File.ls!(dir) == ["fake-chrome"]
    end

    test "explains how to install a browser when none is present", %{tmp_dir: dir} do
      opts = [browser: Path.join(dir, "missing-chrome"), output_dir: dir]
      args = %{"action" => "screenshot", "url" => "http://localhost:3000/"}

      assert {:error, text} = run(args, opts)
      assert text =~ "no headless browser found"
      assert text =~ "Install Chromium or Google Chrome"
    end

    test "caps retained screenshots and keeps the newest files", %{tmp_dir: dir} do
      out = Path.join(dir, "out")
      File.mkdir_p!(out)
      other = Path.join(out, "keep-me.txt")
      File.write!(other, "unrelated")

      old =
        for i <- 1..5 do
          path = Path.join(out, "preview-000000000000000#{i}.png")
          File.write!(path, <<137, 80, 78, 71, 13, 10, 26, 10>>)
          File.touch!(path, 1_700_000_000 + i * 10)
          path
        end

      opts = [browser: fake_browser(dir), output_dir: out, max_screenshots: 3]
      args = %{"action" => "screenshot", "url" => "http://localhost:3000/"}

      assert {:ok, _text, [%{"path" => newest}]} = run(args, opts)

      remaining = out |> File.ls!() |> Enum.sort()

      expected =
        Enum.sort([
          "keep-me.txt",
          Path.basename(newest) | Enum.map(Enum.slice(old, 3..4), &Path.basename/1)
        ])

      assert remaining == expected
      assert File.exists?(other)
      assert File.exists?(newest)
    end

    test "retains the newest screenshots deterministically within the same second",
         %{tmp_dir: dir} do
      out = Path.join(dir, "same_sec")
      opts = [browser: fake_browser(dir), output_dir: out, max_screenshots: 3]
      args = %{"action" => "screenshot", "url" => "http://localhost:3000/"}
      fixed_mtime = 1_700_000_000

      created =
        for _ <- 1..6 do
          assert {:ok, _text, [%{"path" => path}]} = run(args, opts)
          # Force identical POSIX second mtime so creation order must come from the filename.
          File.touch!(path, fixed_mtime)
          path
        end

      # One final capture prunes against all files sharing the same mtime second.
      assert {:ok, _text, [%{"path" => last}]} = run(args, opts)
      File.touch!(last, fixed_mtime)

      remaining = out |> File.ls!() |> Enum.sort()
      expected = created |> Enum.take(-2) |> Kernel.++([last]) |> Enum.map(&Path.basename/1)

      assert remaining == Enum.sort(expected)
    end

    test "handles concurrent screenshot capture and pruning cleanly", %{tmp_dir: dir} do
      out = Path.join(dir, "concurrent")
      opts = [browser: fake_browser(dir), output_dir: out, max_screenshots: 3]
      args = %{"action" => "screenshot", "url" => "http://localhost:3000/"}

      paths =
        1..6
        |> Enum.map(fn _ -> Task.async(fn -> run(args, opts) end) end)
        |> Task.await_many(10_000)
        |> Enum.map(fn {:ok, _text, [%{"path" => path}]} -> path end)

      assert length(Enum.uniq(paths)) == 6

      # One settled capture enforces the cap deterministically to the newest 3 files.
      assert {:ok, _text, [%{"path" => newest}]} = run(args, opts)
      remaining = File.ls!(out)
      assert length(remaining) == 3
      assert Path.basename(newest) in remaining
    end
  end
end
