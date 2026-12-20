defmodule CodingAgent.Tool.Preview do
  @moduledoc """
  The tool `preview`: verifies a local dev server. It has three actions:

    * `"status"` reports whether a headless browser is available for
      screenshots. A loopback HTTP fetch is always available.
    * `"fetch"` gets a loopback URL and returns the status code, the content
      type, the page `<title>` of an HTML page, and the start of the body.
    * `"screenshot"` captures a PNG of a loopback URL with headless Chromium
      under `Helyx.Watchdog` and returns a `media` UI block
      (`Helyx.UIBlocks.media/2`).

  Only `http` and `https` URLs on a loopback host (`localhost`,
  `127.0.0.0/8`, `[::1]`) are allowed, so the model cannot use the tool to
  reach other hosts.
  """

  @behaviour Helyx.Tool

  alias Helyx.Tool.Args
  alias Helyx.Watchdog.Group

  @browsers ~w(chromium google-chrome chromium-browser google-chrome-stable)
  @mac_chrome "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

  @body_max_bytes 16 * 1024
  @title_max_bytes 200
  @title_scan_bytes 256 * 1024
  @fetch_timeout_ms 10_000
  @screenshot_timeout_ms 15_000
  @output_max_bytes 64 * 1024
  @max_screenshots 50
  @png_magic <<137, 80, 78, 71, 13, 10, 26, 10>>

  @install "Install Chromium or Google Chrome so that one of " <>
             "chromium, google-chrome, or chromium-browser is on PATH " <>
             "(for example `apt install chromium` or `brew install --cask google-chrome`)."

  @impl true
  def name, do: "preview"

  @impl true
  def description do
    "Verify a local dev server. action \"status\" reports the screenshot browser; " <>
      "\"fetch\" gets a loopback URL (status, content type, title, body excerpt); " <>
      "\"screenshot\" captures a PNG of a loopback URL. Only http(s) URLs on " <>
      "localhost, 127.0.0.1, or [::1] are allowed."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{"type" => "string", "enum" => ["status", "fetch", "screenshot"]},
        "url" => %{
          "type" => "string",
          "description" =>
            "A loopback URL such as http://localhost:4000/, for fetch and screenshot"
        },
        "width" => %{"type" => "integer", "minimum" => 1, "maximum" => 4096, "default" => 1280},
        "height" => %{"type" => "integer", "minimum" => 1, "maximum" => 4096, "default" => 800}
      },
      "required" => ["action"]
    }
  end

  @impl true
  def run(args, cwd), do: run(args, cwd, [])

  @doc """
  Runs the tool. Options: `:req_options`, merged into the `Req` request of
  `"fetch"`; `:browser`, the browser executable (default: the first one found
  on PATH); `:output_dir`, the directory of the screenshots (default: a
  `helyx-preview` directory in the system temporary directory);
  `:max_screenshots`, the maximum number of retained screenshots in
  `:output_dir` (default #{@max_screenshots}); and `:timeout_ms` of the
  screenshot (default 15_000).
  """
  @spec run(map(), String.t(), keyword()) ::
          {:ok, String.t()} | {:ok, String.t(), [Helyx.UIBlock.t()]} | {:error, String.t()}
  def run(args, _cwd, opts) do
    case Args.check(args, parameters()) do
      {:ok, args} -> action(args, opts)
      {:error, text} -> {:error, "preview: " <> text}
    end
  end

  defp action(%{"action" => "status"}, opts) do
    browser =
      case browser(opts) do
        {:ok, path} -> "screenshots: available (#{path})"
        :error -> "screenshots: unavailable, no headless browser found. " <> @install
      end

    {:ok, browser <> "\nfetch: available (loopback HTTP is always available)"}
  end

  defp action(%{"action" => action} = args, opts) do
    with {:ok, url} <- url(args["url"]) do
      if action == "fetch", do: fetch(url, opts), else: screenshot(url, args, opts)
    end
  end

  # The URL comes from the model: allow only http(s) on a loopback host.
  defp url(nil), do: {:error, "preview: the action needs a \"url\""}

  defp url(text) do
    with {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] <-
           URI.new(text),
         true <- loopback?(host) do
      {:ok, text}
    else
      _ ->
        {:error,
         "preview: only http(s) URLs on localhost, 127.0.0.1, or [::1] are allowed, " <>
           "not #{inspect(text)}"}
    end
  end

  defp loopback?(host) when is_binary(host) do
    case String.downcase(host) do
      "localhost" ->
        true

      host ->
        case :inet.parse_strict_address(String.to_charlist(host)) do
          {:ok, {127, _, _, _}} -> true
          {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
          _ -> false
        end
    end
  end

  defp loopback?(_host), do: false

  # No redirects: a loopback server must not lead the tool to another host.
  defp fetch(url, opts) do
    request =
      Req.new(
        url: url,
        redirect: false,
        retry: false,
        decode_body: false,
        receive_timeout: @fetch_timeout_ms
      )
      |> Req.merge(Keyword.get(opts, :req_options, []))

    case Req.request(request) do
      {:ok, %Req.Response{status: status, body: body} = response} ->
        type = response |> Req.Response.get_header("content-type") |> List.first()
        {:ok, report(url, status, type, IO.iodata_to_binary(body))}

      {:error, exception} ->
        {:error, "preview: could not fetch #{url}: #{Exception.message(exception)}"}
    end
  end

  defp report(url, status, type, body) do
    excerpt = Helyx.Text.cap(body, @body_max_bytes, :head)

    heading =
      if byte_size(body) > @body_max_bytes,
        do: "body (first #{@body_max_bytes} of #{byte_size(body)} bytes):",
        else: "body (#{byte_size(body)} bytes):"

    lines =
      ["GET #{url}", "status: #{status}", "content-type: #{type || "(none)"}"] ++
        title(type, body) ++ [heading, excerpt]

    Enum.join(lines, "\n")
  end

  defp title(type, body) when is_binary(type) do
    with true <- String.contains?(String.downcase(type), "html"),
         scan = Helyx.Text.cap(body, @title_scan_bytes, :head),
         [_, title] <- Regex.run(~r/<title[^>]*>(.*?)<\/title>/is, scan) do
      title = title |> String.split() |> Enum.join(" ")
      ["title: " <> Helyx.Text.cap(title, @title_max_bytes, :head)]
    else
      _ -> []
    end
  end

  defp title(_type, _body), do: []

  defp screenshot(url, %{"width" => width, "height" => height}, opts) do
    with {:ok, browser} <- screenshot_browser(opts),
         {:ok, dir} <- output_dir(opts) do
      tmp_id = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      tmp_path = Path.join(dir, ".preview-#{tmp_id}.png")
      profile = Path.join(System.tmp_dir!(), "helyx-preview-profile-#{tmp_id}")

      argv = [
        browser,
        "--headless=new",
        "--disable-gpu",
        "--hide-scrollbars",
        "--user-data-dir=#{profile}",
        "--screenshot=#{tmp_path}",
        "--window-size=#{width},#{height}",
        url
      ]

      try do
        with :ok <- command(argv, Keyword.get(opts, :timeout_ms, @screenshot_timeout_ms)),
             :ok <- png(tmp_path),
             path = Path.join(dir, "preview-#{screenshot_id()}.png"),
             :ok <- rename_screenshot(tmp_path, path) do
          prune_screenshots(
            dir,
            Keyword.get(opts, :max_screenshots, @max_screenshots),
            Path.basename(path)
          )

          block =
            Helyx.UIBlocks.media("image/png", path: path, alt: url, width: width, height: height)

          {:ok, "Screenshot of #{url} (#{width}x#{height}) saved to #{path}", [block]}
        else
          {:error, reason} ->
            {:error, "preview: the screenshot of #{url} failed: #{reason}"}
        end
      after
        File.rm(tmp_path)
        File.rm_rf(profile)
      end
    end
  end

  defp rename_screenshot(src, dest) do
    case File.rename(src, dest) do
      :ok -> :ok
      {:error, reason} -> {:error, "could not save screenshot: #{:file.format_error(reason)}"}
    end
  end

  defp screenshot_browser(opts) do
    case browser(opts) do
      {:ok, path} -> {:ok, path}
      :error -> {:error, "preview: no headless browser found for screenshots. " <> @install}
    end
  end

  defp browser(opts) do
    candidates =
      case Keyword.fetch(opts, :browser) do
        {:ok, path} -> [path]
        :error -> Enum.map(@browsers, &System.find_executable/1) ++ [@mac_chrome]
      end

    case Enum.find(candidates, &executable?/1) do
      nil -> :error
      path -> {:ok, path}
    end
  end

  defp executable?(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp executable?(_path), do: false

  defp output_dir(opts) do
    dir =
      Keyword.get_lazy(opts, :output_dir, fn -> Path.join(System.tmp_dir!(), "helyx-preview") end)

    case File.mkdir_p(dir) do
      :ok -> {:ok, dir}
      {:error, reason} -> {:error, "preview: cannot create #{dir}: #{:file.format_error(reason)}"}
    end
  end

  defp screenshot_id do
    ts = System.system_time(:microsecond) |> Integer.to_string() |> String.pad_leading(16, "0")

    seq =
      System.unique_integer([:monotonic, :positive])
      |> Integer.to_string()
      |> String.pad_leading(12, "0")

    rand = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    "#{ts}-#{seq}-#{rand}"
  end

  defp prune_screenshots(dir, keep, newest) do
    with {:ok, names} <- File.ls(dir) do
      names
      |> Enum.filter(&(String.starts_with?(&1, "preview-") and String.ends_with?(&1, ".png")))
      |> Enum.reject(&(&1 == newest))
      |> Enum.map(&screenshot_order(dir, &1))
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.drop(max(keep - 1, 0))
      |> Enum.each(fn {_order, full} -> File.rm(full) end)
    end
  end

  defp screenshot_order(dir, name) do
    full = Path.join(dir, name)

    mtime =
      case File.stat(full, time: :posix) do
        {:ok, %File.Stat{mtime: mtime}} -> mtime
        _ -> 0
      end

    {{mtime, name}, full}
  end

  defp png(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, byte_size(@png_magic))) do
      {:ok, @png_magic} -> :ok
      _ -> {:error, "the browser wrote no PNG"}
    end
  end

  # The browser runs in its own process group under the watchdog, with no
  # tool hands, and its group is released when it ends or times out.
  defp command(argv, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case Helyx.Watchdog.start(argv, System.tmp_dir!(), nil, deadline: deadline, hold: false) do
      {:error, reason} ->
        {:error, "the browser did not start: #{reason}"}

      {:started, port, pre, handles} ->
        case read(port, pre, deadline) do
          {:exit, _out, 0} ->
            release(handles, :deliver)

          {:exit, out, status} ->
            release(handles, :deliver)

            {:error,
             "the browser exited with status #{status}: #{Helyx.Text.cap(out, 2_000, :tail)}"}

          {:stop, reason} ->
            release(handles, :cancel)
            Helyx.Watchdog.close(port)
            {:error, reason}
        end
    end
  end

  # Check the deadline before receiving so queued port messages cannot starve the timeout.
  defp read(port, out, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left <= 0 ->
        {:stop, "the browser timed out"}

      left ->
        receive do
          {^port, {:data, data}} ->
            read(port, Helyx.Text.cap(out <> data, @output_max_bytes, :tail), deadline)

          {^port, {:exit_status, status}} ->
            {:exit, out, status}
        after
          left -> {:stop, "the browser timed out"}
        end
    end
  end

  defp release(handles, mode) do
    _held =
      Group.release(handles, mode, System.monotonic_time(:millisecond) + Group.max_cancel_ms())

    :ok
  end
end
