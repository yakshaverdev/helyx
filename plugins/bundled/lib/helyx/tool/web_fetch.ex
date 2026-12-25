defmodule Helyx.Tool.WebFetch do
  @max_url_bytes 2_048
  @download_bytes 2 * 1_048_576
  @max_redirects 5
  @deadline_ms 30_000
  @max_type_bytes 200
  @max_error_bytes 2_000

  @max_bytes Helyx.Text.max_bytes()
  @cut_marker "\n[… cut …]"

  @head_bytes @max_url_bytes + @max_type_bytes + 32
  @note_bytes 96

  if @head_bytes + 1 + @note_bytes + @max_bytes + byte_size(@cut_marker) >
       Helyx.Message.max_result_bytes(),
     do: raise("the web_fetch result does not fit Helyx.Message.max_result_bytes/0")

  @accept "text/markdown, text/plain, text/html"
  @redirects [301, 302, 303, 307, 308]
  @utf8_error "the page is not valid UTF-8"
  @timeout_error "the fetch timed out after #{@deadline_ms} ms"
  @options_error "the web_fetch options are not a keyword list with a resolver of two arguments"

  @empty %{chunks: [], size: 0, cut?: false}

  @moduledoc """
  Fetches a URL and returns the page as text (`docs/features/web-fetch.md`).
  The arguments are `url`, an http or https URL, and `max_bytes`, the most
  bytes of text to return.

  The first line of the result is the final URL, the status, and the content
  type. HTML becomes text; another `text/*`, JSON, or XML type is returned
  as it is; another type is an error result that names it. The text is cut
  at `max_bytes` bytes on a character boundary with the marker `[… cut …]`.
  A status of 400 or more is an error result with the status and the first
  #{@max_error_bytes} bytes of the text.

  The addresses of the host are checked before each request, and the request
  connects directly to a checked address with the original `Host` header (and
  TLS hostname for `https`) to prevent DNS rebinding: a loopback, link-local,
  site-local, private, shared, unique-local, multicast, reserved, Teredo, or
  unspecified address is an error result, and so is a redirect to one. One call
  reads at most #{@download_bytes} bytes of a body, follows at most
  #{@max_redirects} redirects, and ends within #{@deadline_ms} ms with an error
  result.

  The application env key `:web_fetch_req_options` of `helyx_plugins` holds
  a keyword list of transport options. Its `:resolver` key is a function of
  the host and `:inet` or `:inet6` that replaces the host lookup. On the
  default Mint transport, `:headers` (a list or map of extra request headers;
  `Host` is always pinned to the URL host) and
  `connect_options: [transport_opts: ...]` are applied; when `:adapter` or
  `:plug` is set for testing, the remaining options are passed through to
  `Req`.
  """

  @behaviour Helyx.Tool

  import Bitwise

  alias Helyx.Tool.Args
  alias Helyx.Tool.WebFetch.Text

  @doc "The byte bound of the `url` argument."
  @spec max_url_bytes() :: pos_integer()
  def max_url_bytes, do: @max_url_bytes

  @doc "The byte bound of a body that one call reads."
  @spec download_bytes() :: pos_integer()
  def download_bytes, do: @download_bytes

  @doc "The most redirects that one call follows."
  @spec max_redirects() :: non_neg_integer()
  def max_redirects, do: @max_redirects

  @doc "The time limit of one call, in ms, for the host lookup and every hop."
  @spec deadline_ms() :: pos_integer()
  def deadline_ms, do: @deadline_ms

  @doc "The byte bound of the content type in the result."
  @spec max_type_bytes() :: pos_integer()
  def max_type_bytes, do: @max_type_bytes

  @doc "The byte bound of the text of a status of 400 or more."
  @spec max_error_bytes() :: pos_integer()
  def max_error_bytes, do: @max_error_bytes

  @doc "The default and the most of the `max_bytes` argument."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @impl true
  def name, do: "web_fetch"

  @impl true
  def concurrent?, do: true

  @impl true
  def description do
    "Fetch a URL and return the page as text: HTML becomes its text, and a " <>
      "text, JSON, or XML body is returned as it is. The first line names the " <>
      "final URL, the status, and the content type; the text is at most " <>
      "#{@max_bytes} bytes, and `max_bytes` lowers that. An address that is " <>
      "not public (loopback, private, link-local) is refused."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "url" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => @max_url_bytes,
          "description" => "The http or https URL to fetch"
        },
        "max_bytes" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => @max_bytes,
          "default" => @max_bytes,
          "description" => "The most bytes of text to return"
        }
      },
      "required" => ["url"],
      "additionalProperties" => false
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         {:ok, url} <- url(args["url"]),
         {:ok, options} <- options() do
      deadline = now() + @deadline_ms
      task = Task.async(fn -> hop(url, args["max_bytes"], options, @max_redirects, deadline) end)

      # Hard outer deadline because per-hop Req timeouts don't cover TCP connect.
      case Task.yield(task, @deadline_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        nil -> {:error, @timeout_error}
      end
    end
  end

  defp options do
    options =
      Helyx.PluginConfig.get(Helyx.PluginConfig.current_core(), :web_fetch_req_options, [])

    if is_list(options) and Keyword.keyword?(options) and
         is_function(Keyword.get(options, :resolver, &default_resolver/2), 2),
       do: {:ok, options},
       else: {:error, @options_error}
  end

  defp resolver(options), do: Keyword.get(options, :resolver, &default_resolver/2)

  defp req_options(options), do: Keyword.delete(options, :resolver)

  defp default_resolver(host, family), do: :inet.getaddrs(String.to_charlist(host), family)

  # Re-enforce `@max_url_bytes` here because redirect `Location` targets bypass schema validation.
  defp url(text) when byte_size(text) > @max_url_bytes,
    do: {:error, "url must be a string of 1 to #{@max_url_bytes} bytes"}

  defp url(text) do
    case URI.new(text) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and host in [nil, ""] ->
        {:error, "url has no host"}

      {:ok, %URI{scheme: scheme, port: port}}
      when scheme in ["http", "https"] and not is_nil(port) and port not in 1..65_535 ->
        {:error, "url has an invalid port"}

      {:ok, %URI{scheme: scheme} = uri} when scheme in ["http", "https"] ->
        {:ok, uri}

      {:ok, _uri} ->
        {:error, "url must be an http or https URL"}

      {:error, _part} ->
        {:error, "url is not a valid URL"}
    end
  end

  defp hop(url, max_bytes, options, redirects, deadline) do
    with {:ok, addresses} <- public(url, resolver(options), deadline),
         {:ok, response, body} <- request(url, addresses, req_options(options), deadline) do
      follow_or_answer(url, response, body, max_bytes, options, redirects, deadline)
    end
  end

  defp follow_or_answer(url, response, body, max_bytes, options, redirects, deadline) do
    case location(response) do
      :none ->
        answer(url, response, body, max_bytes)

      {:error, text} ->
        {:error, text}

      {:ok, _location} when redirects == 0 ->
        {:error, "the page redirects more than #{@max_redirects} times"}

      {:ok, location} ->
        follow(url, location, max_bytes, options, redirects, deadline)
    end
  end

  defp follow(url, location, max_bytes, options, redirects, deadline) do
    with {:ok, rel} <- parse_location(location),
         {:ok, next} <- url(URI.merge(url, rel) |> URI.to_string()) do
      hop(next, max_bytes, options, redirects - 1, deadline)
    end
  end

  # Parse redirect Location with URI.new/1 before URI.merge/2 so Elixir 1.20.5+'s
  # URI.parse/1 cannot silently drop ports > 65_535 as nil.
  defp parse_location(location) when byte_size(location) > @max_url_bytes,
    do: {:error, "url must be a string of 1 to #{@max_url_bytes} bytes"}

  defp parse_location(location) do
    with true <- String.valid?(location),
         {:ok, %URI{} = uri} <- URI.new(location) do
      {:ok, uri}
    else
      _ -> {:error, "url is not a valid URL"}
    end
  end

  defp location(%{status: status} = response) when status in @redirects do
    case response.headers["location"] do
      [location | _] -> {:ok, location}
      _other -> {:error, "the #{status} response has no location"}
    end
  end

  defp location(_response), do: :none

  # Direct Mint transport entry for loopback TCP/TLS tests (bypasses `public?/1`).
  @doc false
  def mint_request(url, addresses, options, deadline),
    do: request(url, addresses, options, deadline)

  defp request(url, [address | rest], options, deadline) do
    with {:ok, left} <- left(deadline) do
      custom? = Keyword.has_key?(options, :adapter) or Keyword.has_key?(options, :plug)

      mandatory =
        [
          method: :get,
          url: pinned_url(url, address),
          into: &collect/2,
          compressed: false,
          redirect: false,
          retry: false,
          http_errors: :return,
          decode_body: false,
          auth: nil,
          receive_timeout: left,
          request_timeout: left
        ] ++ if(custom?, do: [], else: [adapter: __MODULE__.MintAdapter])

      request =
        [headers: [{"accept", @accept}, {"connection", "close"}]]
        |> Req.new()
        |> Req.merge(options)
        |> Req.merge(mandatory)
        |> Req.Request.delete_option(:follow_redirects)
        |> Req.Request.put_header("host", host_header(url))
        |> Req.Request.put_header("accept-encoding", "identity")
        |> Req.Request.put_private(:web_fetch_mint, %{
          host: url.host,
          address: address,
          deadline: deadline
        })

      case Req.request(request) do
        {:ok, response} -> {:ok, response, body(response)}
        {:error, exception} -> handle_request_error(exception, url, rest, options, deadline)
      end
    end
  end

  defp handle_request_error(exception, url, rest, options, deadline) do
    cond do
      deadline <= now() -> {:error, @timeout_error}
      retryable_connect?(exception) and rest != [] -> request(url, rest, options, deadline)
      true -> {:error, "the request failed: " <> Helyx.Reason.text(exception)}
    end
  end

  defp retryable_connect?(%Req.TransportError{}), do: true
  defp retryable_connect?(%Mint.TransportError{}), do: true
  defp retryable_connect?(_other), do: false

  defmodule MintAdapter do
    @moduledoc false
    def run(request), do: Helyx.Tool.WebFetch.mint_adapter(request)
  end

  # Connect directly to each validated IP with Mint instead of Req.Finch so
  # per-hostname TLS verification never creates permanent Finch pools or atoms.
  @doc false
  def mint_adapter(request) do
    %{host: host, address: address, deadline: deadline} = request.private.web_fetch_mint
    scheme = if request.url.scheme == "https", do: :https, else: :http
    port = request.url.port || URI.default_port(request.url.scheme)
    extra = extra_transport_opts(request.options)

    with {:ok, left} <- left(deadline),
         {:ok, conn} <- mint_connect(scheme, address, host, port, extra, left) do
      try do
        fetch_mint(conn, request, deadline)
      after
        Mint.HTTP.close(conn)
      end
    else
      {:error, reason} -> {request, mint_error(reason)}
    end
  end

  defp mint_connect(scheme, address, host, port, extra, left) do
    ip_opts = if tuple_size(address) == 8, do: [inet6: true, inet4: false], else: []

    opts = [
      protocols: [:http1],
      mode: :passive,
      hostname: host,
      transport_opts: Keyword.merge(extra, [timeout: left] ++ ip_opts)
    ]

    Mint.HTTP.connect(scheme, address, port, opts)
  end

  defp extra_transport_opts(options) do
    case Map.get(options, :connect_options) do
      opts when is_list(opts) -> Keyword.get(opts, :transport_opts, [])
      _other -> []
    end
  end

  defp fetch_mint(conn, request, deadline) do
    headers = for {name, values} <- request.headers, value <- values, do: {name, value}

    case Mint.HTTP.request(conn, "GET", request_target(request.url), headers, nil) do
      {:ok, conn, ref} ->
        recv_mint(conn, ref, request, %{status: nil, headers: %{}, body: @empty}, deadline)

      {:error, _conn, reason} ->
        {request, RuntimeError.exception(Helyx.Reason.text(reason))}
    end
  end

  defp recv_mint(conn, ref, request, state, deadline) do
    case left(deadline) do
      {:ok, left} ->
        conn |> Mint.HTTP.recv(0, left) |> handle_mint(ref, request, state, deadline)

      {:error, reason} ->
        {request, RuntimeError.exception(reason)}
    end
  end

  defp handle_mint({:ok, conn, responses}, ref, request, state, deadline) do
    case apply_mint(responses, ref, state) do
      {:cont, state} -> recv_mint(conn, ref, request, state, deadline)
      {:done, state} -> {request, mint_response(state)}
      {:error, reason} -> {request, RuntimeError.exception(Helyx.Reason.text(reason))}
    end
  end

  defp handle_mint({:error, _conn, reason, responses}, ref, request, state, _deadline) do
    case apply_mint(responses, ref, state) do
      {:done, state} -> {request, mint_response(state)}
      _other -> {request, RuntimeError.exception(Helyx.Reason.text(reason))}
    end
  end

  defp apply_mint([], _ref, state), do: {:cont, state}

  defp apply_mint([{:status, ref, status} | rest], ref, state),
    do: apply_mint(rest, ref, %{state | status: status, headers: %{}})

  defp apply_mint([{:headers, ref, headers} | rest], ref, state) do
    merged =
      Enum.reduce(headers, state.headers, fn {name, value}, acc ->
        Map.update(acc, String.downcase(name), [value], &(&1 ++ [value]))
      end)

    apply_mint(rest, ref, %{state | headers: merged})
  end

  defp apply_mint([{:data, ref, data} | rest], ref, state) do
    case append_body(state.body, data) do
      {:cont, body} -> apply_mint(rest, ref, %{state | body: body})
      {:halt, body} -> {:done, %{state | body: body}}
    end
  end

  defp apply_mint([{:done, ref} | _rest], ref, state), do: {:done, state}
  defp apply_mint([{:error, ref, reason} | _rest], ref, _state), do: {:error, reason}
  defp apply_mint([_other | rest], ref, state), do: apply_mint(rest, ref, state)

  defp mint_response(%{status: status, headers: headers, body: body_state}) do
    %Req.Response{status: status, headers: headers, private: %{web_fetch_body: body_state}}
  end

  defp mint_error(%_{__exception__: true} = exception), do: exception
  defp mint_error(reason), do: RuntimeError.exception(Helyx.Reason.text(reason))

  defp request_target(%URI{path: path, query: query}) do
    base = if path in [nil, ""], do: "/", else: path
    if query, do: base <> "?" <> query, else: base
  end

  defp pinned_url(url, address) do
    %{url | host: address |> :inet.ntoa() |> List.to_string(), userinfo: nil}
    |> URI.to_string()
  end

  defp host_header(%URI{scheme: scheme, host: host, port: port}) do
    formatted = if String.contains?(host, ":"), do: "[#{host}]", else: host

    if default_port?(scheme, port),
      do: formatted,
      else: "#{formatted}:#{port}"
  end

  defp default_port?("http", port), do: port in [nil, 80]
  defp default_port?("https", port), do: port in [nil, 443]

  defp left(deadline) do
    case deadline - now() do
      left when left > 0 -> {:ok, left}
      _past -> {:error, @timeout_error}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp collect({:data, data}, {request, response}) do
    state = Map.get(response.private, :web_fetch_body, @empty)

    case append_body(state, data) do
      {:cont, state} -> {:cont, {request, put_in(response.private[:web_fetch_body], state)}}
      {:halt, state} -> {:halt, {request, put_in(response.private[:web_fetch_body], state)}}
    end
  end

  defp append_body(state, data) do
    room = @download_bytes - state.size

    if byte_size(data) <= room do
      {:cont, %{state | chunks: [data | state.chunks], size: state.size + byte_size(data)}}
    else
      kept = binary_part(data, 0, room)
      {:halt, %{state | chunks: [kept | state.chunks], size: @download_bytes, cut?: true}}
    end
  end

  defp body(response) do
    state = Map.get(response.private, :web_fetch_body, @empty)
    {state.chunks |> Enum.reverse() |> IO.iodata_to_binary(), state.cut?}
  end

  defp answer(url, response, {bytes, cut?}, max_bytes) do
    status = response.status

    with {:ok, type, charset} <- content_type(response),
         {:ok, text} <- decode(type, bytes, charset, cut?) do
      head = "#{URI.to_string(url)} (#{status}, #{type})"

      if status >= 400 do
        {:error, head <> "\n" <> Helyx.Text.cap(text, @max_error_bytes, :head)}
      else
        {:ok, head <> "\n" <> cut(text, max_bytes) <> note(cut?)}
      end
    end
  end

  defp content_type(response) do
    case response.headers["content-type"] do
      [value | _] -> parse_type(value)
      _other -> {:error, "the response has no content type"}
    end
  end

  defp parse_type(value) do
    [essence | params] = String.split(value, ";")
    type = essence |> String.trim() |> String.downcase() |> Helyx.Text.cap(@max_type_bytes, :head)

    if type == "",
      do: {:error, "the response has no content type"},
      else: {:ok, type, charset(params)}
  end

  defp charset(params) do
    Enum.find_value(params, "utf-8", &charset_param/1)
  end

  defp charset_param(param) do
    case String.split(param, "=", parts: 2) do
      [name, value] -> if charset_name?(name), do: clean_charset(value)
      _other -> nil
    end
  end

  defp charset_name?(name), do: String.downcase(String.trim(name)) == "charset"

  defp clean_charset(value),
    do: value |> String.trim() |> String.trim("\"") |> String.downcase()

  defp decode(type, bytes, charset, cut?) do
    with :ok <- readable(type),
         {:ok, text} <- charset_text(bytes, charset, cut?) do
      if type == "text/html", do: {:ok, Text.to_text(text)}, else: {:ok, text}
    end
  end

  defp readable(type) do
    cond do
      String.starts_with?(type, "text/") -> :ok
      type in ["application/json", "application/xml"] -> :ok
      String.ends_with?(type, "+json") -> :ok
      String.ends_with?(type, "+xml") -> :ok
      true -> {:error, "the content type is #{type}, which the tool does not read"}
    end
  end

  defp charset_text(bytes, "utf-8", cut?), do: utf8(bytes, cut?)

  defp charset_text(bytes, charset, _cut?) when charset in ["latin1", "iso-8859-1"] do
    text = :unicode.characters_to_binary(bytes, :latin1, :utf8)
    true = is_binary(text)
    {:ok, text}
  end

  defp charset_text(_bytes, charset, _cut?),
    do: {:error, "the charset #{charset} is not supported"}

  # Allow a trailing incomplete UTF-8 sequence only when the download cap truncated the body.
  defp utf8(bytes, true) do
    case :unicode.characters_to_binary(bytes, :utf8, :utf8) do
      text when is_binary(text) -> {:ok, text}
      {:incomplete, text, _rest} -> {:ok, text}
      {:error, _text, _rest} -> {:error, @utf8_error}
    end
  end

  defp utf8(bytes, false) do
    if String.valid?(bytes), do: {:ok, bytes}, else: {:error, @utf8_error}
  end

  defp cut(text, max) do
    if byte_size(text) <= max,
      do: text,
      else: Helyx.Text.cap(text, max, :head) <> @cut_marker
  end

  defp note(true), do: "\n[the body is over the #{@download_bytes}-byte download bound]"
  defp note(false), do: ""

  defp public(url, resolver, deadline) do
    with {:ok, addresses} <- resolve(url.host, resolver, deadline) do
      if Enum.all?(addresses, &public?/1),
        do: {:ok, addresses},
        else: {:error, "the address is not public"}
    end
  end

  defp resolve(host, resolver, deadline) do
    task = Task.async(fn -> lookup(host, resolver) end)
    wait = max(deadline - now(), 0)

    case Task.yield(task, wait) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, [_ | _] = addresses}} -> {:ok, addresses}
      _past -> {:error, "the host did not resolve: #{host}"}
    end
  end

  defp lookup(host, resolver) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} -> {:ok, [address]}
      {:error, _reason} -> getaddrs(host, resolver)
    end
  end

  defp getaddrs(host, resolver) do
    addresses =
      for family <- [:inet, :inet6],
          {:ok, answers} <- [resolver.(host, family)],
          address <- answers,
          do: address

    if addresses == [], do: {:error, :nxdomain}, else: {:ok, addresses}
  end

  defp public?({0, _, _, _}), do: false
  defp public?({127, _, _, _}), do: false
  defp public?({10, _, _, _}), do: false
  defp public?({172, second, _, _}) when second in 16..31, do: false
  defp public?({192, 168, _, _}), do: false
  defp public?({169, 254, _, _}), do: false
  # CGNAT / RFC 6598
  defp public?({100, second, _, _}) when second in 64..127, do: false
  defp public?({192, 0, 0, _}), do: false
  defp public?({198, second, _, _}) when second in 18..19, do: false
  # Multicast, reserved, broadcast
  defp public?({first, _, _, _}) when first >= 224, do: false
  defp public?({_, _, _, _}), do: true

  defp public?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp public?({0, 0, 0, 0, 0, 0, 0, 1}), do: false
  defp public?({0, 0, 0, 0, 0, 0xFFFF, high, low}), do: public?(ipv4(high, low))
  defp public?({0, 0, 0, 0, 0, 0, high, low}), do: public?(ipv4(high, low))
  # NAT64 (well-known and local-use), 6to4 embedded IPv4, and Teredo
  defp public?({0x64, 0xFF9B, 0, 0, 0, 0, high, low}), do: public?(ipv4(high, low))
  defp public?({0x64, 0xFF9B, 1, _, _, _, _, _}), do: false
  defp public?({0x2002, high, low, _, _, _, _, _}), do: public?(ipv4(high, low))
  defp public?({0x2001, 0, _, _, _, _, _, _}), do: false
  defp public?({first, _, _, _, _, _, _, _}) when first >= 0xFF00, do: false
  defp public?({first, _, _, _, _, _, _, _}) when first in 0xFE80..0xFEBF, do: false
  # Deprecated site-local (fec0::/10)
  defp public?({first, _, _, _, _, _, _, _}) when first in 0xFEC0..0xFEFF, do: false
  defp public?({first, _, _, _, _, _, _, _}) when first in 0xFC00..0xFDFF, do: false
  defp public?({_, _, _, _, _, _, _, _}), do: true

  defp ipv4(high, low), do: {high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF}
end
