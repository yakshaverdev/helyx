defmodule Helyx.Transport.WebSocket do
  @moduledoc """
  The WebSocket server of the wire contract. A product starts it in its own
  supervision tree; it uses only the public session and server API.

      {Helyx.Transport.WebSocket, core: MyApp.Core, port: 4040, token: token}

  Options: `:core` and `:port` are required. `:ip` is the bind address,
  loopback by default; any other address needs a `:token`, and the start
  fails with `{:error, :token_required}` without one. With a token, the
  `hello` of every connection carries the proof of the key of the token for
  the `challenge` of that connection; no frame holds the token, and no plug
  option or process state of the transport holds the token or the key as a
  binary; `child_spec/1` gives `start_link/1` the token in a closure.
  `:authority`, `{module, arg}` with `module` a
  `Helyx.Transport.WebSocket.Authority`, takes the place of `:token`: it
  decides the credential of each `hello` and the access of each request and
  subscription; a start with both gives `{:error, :invalid_options}`, and an
  address that is not loopback needs one of the two. The authority closes a
  connection with `4401` (no credential) or `4503` (no answer at the `hello`). With no authority,
  an operation whose name starts with `hub.` and the records feed's
  `records.subscribe` answer `unknown_op`, and `records.unsubscribe` answers
  `unknown_sub` (no subscription exists). An authority may also export
  `webhook/3`: the server then answers `POST /hooks/<id>` with the status that
  the authority decides, after reading the body within 1,048,576 bytes; with
  no authority, or one without the callback, every path under `/hooks` answers
  404.
  The loopback listener also serves `/mcp` (`Helyx.MCPServer`), exposing
  Helyx tools to harness provider processes authenticated by a per-process
  bearer token, capped at `max_mcp_requests/0` (64) concurrent requests
  (HTTP 503 when full), and `/control` (`Helyx.ProductControl.Plug`),
  exposing HMAC-authenticated loopback product lifecycle actions (`16`
  concurrent requests; browser `Origin` and non-loopback peer IPs get 403);
  the public listener returns 404 for both. When `:product_tool` is
  configured on `:core`, `Helyx.ProductControl.Extension` (`"product_control"`)
  and `Helyx.Changes.Extension` (`"changes"`) are registered automatically,
  and live-reloadable product wire extensions managed by `Helyx.ProductSupervisor`
  are resolved dynamically per `:core`.
  `:push`, a `Helyx.Push` server, serves `push.register` and
  `push.unregister`; without it they answer `unavailable`.
  `:mobile_bundle`, a `Helyx.MobileBundle` server, mounts
  `Helyx.MobileBundle.Plug` on `/ota/manifest` and `/mobile/*` on both
  listeners and registers `Helyx.MobileBundle.Extension` (`"mobile_ota"`).
  `:extensions` lists `Helyx.Transport.WebSocket.Extension` modules or
  `{module, options}` pairs. The default is `[]`.

  `:origins` lists the allowed values of the `Origin` header, none by default:
  an upgrade with an `Origin` outside the list gets HTTP 403, and an upgrade
  over the `max_connections/0` (64) connections of its listener gets HTTP 503.
  The loopback listener admits `tcp_connections/0` (145) TCP connections (64
  WebSocket connections, 64 concurrent `/mcp` requests, 16 concurrent
  `/control` requests, and 1 extra for 503);
  the public listener admits `max_connections/0 + 1` (65).

  `:public` is a second listener of the same wire, with TLS on every
  interface: `[ip: ip, port: port, address: "host:port"]`, where `address` is
  the text a pairing link carries. It needs `:tls`, the value of
  `Helyx.Transport.WebSocket.TLS.ensure/1`, and `:pairing`, the Hub whose
  store holds the peers; the start fails with `{:error, :pairing_required}`
  without a Hub. The public listener accepts no server token: a `hello` there
  proves a pairing link or a paired key of a client, and a `hello`
  with the proof of the server token closes with `4401`. A paired client acts
  as the default owner of the Hub. The loopback listener serves `pair.create`,
  `pair.revoke`, and `pair.list`; without `:public` they answer
  `no_public_listener`.

  Shutdown takes at most 20,000 ms: a connection that has not finished its
  upgrade closes at once, and each WebSocket connection gets close `1000`.
  After a crash of the gate or of the listener, every connection stops within
  15,000 ms.
  """

  @behaviour Plug

  require Logger

  @protocol 1
  @schema_sha256 "a2fcd20b240b2e79b1368e9a797c99524e7cd116d5392f619cf9e3838ad64ab5"

  @max_connections Helyx.Transport.WebSocket.Bounds.get("connections")
  @max_mcp_requests 64
  @max_control_requests 16
  @max_webhooks 16
  @max_payload 1_048_576

  @doc "The most connections of the server, shared by both listeners."
  @spec max_connections() :: pos_integer()
  def max_connections, do: @max_connections

  @doc "The most concurrent `/mcp` requests served by the loopback listener."
  @spec max_mcp_requests() :: pos_integer()
  def max_mcp_requests, do: @max_mcp_requests

  @doc """
  The most TCP connections that the loopback listener admits: the WebSocket
  connections in the gate, the concurrent `/mcp` requests, and one extra
  connection that gets HTTP 503 when full.
  """
  @spec tcp_connections() :: pos_integer()
  def tcp_connections, do: @max_connections + @max_mcp_requests + @max_control_requests + 1

  @doc "The protocol number of the server."
  @spec protocol() :: pos_integer()
  def protocol, do: @protocol

  @doc "The SHA-256 of the wire schema of `protocol/0`, in lower-case hex."
  @spec schema_sha256() :: String.t()
  def schema_sha256, do: @schema_sha256

  # Wrap binary token in a closure so supervisor state and crash reports never print it.
  @doc false
  def child_spec(opts) do
    opts = hide(opts, :token)
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  defp hide(opts, key) do
    Keyword.replace_lazy(opts, key, fn
      closure when is_function(closure, 0) -> closure
      token -> fn -> token end
    end)
  end

  @doc "Starts the server; see the moduledoc for the options."
  @spec start_link(keyword()) ::
          Supervisor.on_start() | {:error, :token_required | :invalid_options | :pairing_required}
  def start_link(opts) do
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    token = token(Keyword.get(opts, :token))
    origins = Keyword.get(opts, :origins, [])
    authority = Keyword.get(opts, :authority)
    public = Keyword.get(opts, :public)
    tls = Keyword.get(opts, :tls)
    hub = Keyword.get(opts, :pairing)

    core = Keyword.fetch!(opts, :core)

    with :ok <- if(Keyword.has_key?(opts, :coding), do: {:error, :invalid_options}, else: :ok),
         :ok <- options(token, origins, authority, ip),
         :ok <- public_options(public, tls, hub),
         {:ok, mobile} <- mobile_option(Keyword.get(opts, :mobile_bundle)),
         {:ok, extensions} <-
           __MODULE__.Extension.index(
             opts
             |> Keyword.get(:extensions, [])
             |> with_mobile_extension(mobile)
             |> with_product_control_extension(core)
           ) do
      # Wrap hashed key in a closure so `inspect/1` and logs never leak it.
      key = token && :crypto.hash(:sha256, token)

      if tls, do: {:ok, _apps} = Application.ensure_all_started(:ssl)

      config = %{
        core: core,
        key: key && fn -> key end,
        origins: origins,
        authority: authority,
        listener: :loopback,
        pairing: nil,
        push: Keyword.get(opts, :push),
        mobile: mobile,
        extensions: extensions,
        gate: nil
      }

      start(config, ip, Keyword.fetch!(opts, :port), public, tls, hub)
    end
  end

  # Supervise `Helyx.MCPServer` as a `:one_for_one` sibling before the `max_restarts: 0`
  # transport supervisor: an MCPServer crash restarts only MCPServer (preserving its
  # supervisor-owned ETS grant table), a transport failure ends the whole supervisor, and
  # shutdown stops `:transport` (including Drain) before `MCPServer`.
  defp start(config, ip, port, public, tls, hub) do
    {:ok, top_sup} = Helyx.Transport.WebSocket.Supervisor.start_link(config.core)

    # The supervisor that created the ETS grant table owns `Helyx.MCPServer`.
    mcp_started? = List.keymember?(Supervisor.which_children(top_sup), Helyx.MCPServer, 0)

    inner_spec = %{
      id: :transport,
      start: {__MODULE__, :start_inner, [config, ip, port, public, tls, hub]},
      type: :supervisor,
      restart: :temporary,
      significant: true
    }

    case Supervisor.start_child(top_sup, inner_spec) do
      {:ok, inner_sup} ->
        {:listener, bandit, :supervisor, _} =
          List.keyfind(Supervisor.which_children(inner_sup), :listener, 0)

        if mcp_started?, do: Helyx.MCPServer.set_url(config.core, mcp_url(ip, bandit))
        warn_non_loopback_plain(ip, bandit)

        {:ok, top_sup}

      {:error, {reason, _child}} ->
        Supervisor.stop(top_sup)
        {:error, reason}

      {:error, _reason} = error ->
        Supervisor.stop(top_sup)
        error
    end
  end

  # Start Drain last so it stops first on shutdown.
  @doc false
  def start_inner(config, ip, port, public, tls, hub) do
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_all, max_restarts: 0)

    limits = %{
      loopback: @max_connections,
      public: @max_connections,
      webhook: @max_webhooks,
      mcp: @max_mcp_requests,
      control: @max_control_requests
    }

    started =
      with {:ok, pairing} <- start_pairing(sup, config, public, tls, hub),
           {:ok, gate} <- Supervisor.start_child(sup, {Helyx.Transport.WebSocket.Gate, limits}),
           config = %{config | gate: gate, pairing: pairing},
           {:ok, bandit} <- Supervisor.start_child(sup, listener(config, ip, port, :listener)),
           {:ok, public_listeners} <- start_public(sup, config, public, tls) do
        {:ok, gate, public_listeners ++ [{bandit, :loopback}]}
      end

    case started do
      {:ok, gate, listeners} ->
        Supervisor.start_child(
          sup,
          Supervisor.child_spec({Helyx.Transport.WebSocket.Drain, {listeners, gate}}, id: :drain)
        )

        {:ok, sup}

      error ->
        Supervisor.stop(sup)
        error
    end
  end

  defp warn_non_loopback_plain(ip, bandit) do
    if not loopback?(ip) do
      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

      host =
        case ip do
          {_, _, _, _} -> to_string(:inet.ntoa(ip))
          _ipv6 -> "[#{:inet.ntoa(ip)}]"
        end

      Logger.warning(
        "helyx: serving plain ws:// on non-loopback address #{host}:#{port}; " <>
          "traffic after the handshake is unencrypted — use the public TLS listener (or a TLS proxy) for remote access"
      )
    end
  end

  defp mcp_url(ip, bandit) do
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

    host =
      case ip do
        {0, 0, 0, 0} -> "127.0.0.1"
        {0, 0, 0, 0, 0, 0, 0, 0} -> "[::1]"
        {_, _, _, _} -> to_string(:inet.ntoa(ip))
        _ipv6 -> "[#{:inet.ntoa(ip)}]"
      end

    "http://#{host}:#{port}/mcp"
  end

  defp start_pairing(_sup, _config, nil, _tls, _hub), do: {:ok, nil}

  defp start_pairing(sup, _config, public, tls, hub) do
    Supervisor.start_child(
      sup,
      {Helyx.Transport.WebSocket.Pairing,
       hub: hub, address: public[:address], routes: Keyword.get(public, :routes, []), pin: tls.pin}
    )
  end

  # Separate gate bucket so public connections never exhaust loopback slots.
  defp start_public(_sup, _config, nil, _tls), do: {:ok, []}

  defp start_public(sup, config, public, tls) do
    with {:ok, bandit} <-
           Supervisor.start_child(
             sup,
             listener(
               %{config | listener: :public},
               public[:ip],
               public[:port],
               :public,
               tls
             )
           ) do
      {:ok, [{bandit, :public}]}
    end
  end

  defp listener(config, ip, port, id, tls \\ nil) do
    options = [
      plug: {__MODULE__, config},
      ip: ip,
      port: port,
      startup_log: false,
      http_1_options: [max_requests: 1],
      http_2_options: [enabled: false],
      http_options: [log_protocol_errors: false],
      thousand_island_options:
        [
          # Suppress crash reports that would log raw frame bytes.
          silent_terminate_on_error: true,
          # Single acceptor group keeps Thousand Island's sequential shutdown within one timeout.
          num_acceptors: 1,
          num_connections:
            if(config.listener == :loopback, do: tcp_connections(), else: @max_connections + 1),
          shutdown_timeout: 15_000
        ] ++ tls_options(tls, ip) ++ read_options(tls),
      websocket_options: [
        max_frame_size: Helyx.Transport.WebSocket.Frame.max_request() + 14,
        max_fragmented_message_size: Helyx.Transport.WebSocket.Frame.max_request(),
        # `Frame.decode/1` validates UTF-8 once and closes with 4400 on failure.
        validate_text_frames: false,
        log_protocol_errors: false
      ]
    ]

    Supervisor.child_spec({Bandit, options}, id: id)
  end

  defp tls_options(nil, _ip), do: []

  defp tls_options(tls, ip) do
    dual_stack = if tuple_size(ip) == 8, do: [ipv6_v6only: false], else: []

    [
      transport_module: Helyx.Transport.WebSocket.TLS.Transport,
      transport_options:
        [
          certfile: String.to_charlist(tls.certfile),
          keyfile: String.to_charlist(tls.keyfile),
          versions: [:"tlsv1.3"]
        ] ++ dual_stack
    ]
  end

  # Bound HTTP upgrade reads; upgraded WebSockets override timeout to `:infinity` and rely on ping/lease.
  defp read_options(nil), do: []

  defp read_options(_tls),
    do: [read_timeout: Helyx.Transport.WebSocket.TLS.request_ms()]

  @doc "The port of the public listener, for a start with port 0."
  @spec public_port(Supervisor.supervisor()) :: :inet.port_number()
  def public_port(transport), do: listener_port(transport, :public)

  @doc "The port that the loopback listener listens on, for a start with port 0."
  @spec port(Supervisor.supervisor()) :: :inet.port_number()
  def port(transport), do: listener_port(transport, :listener)

  defp listener_port(transport, id) do
    {:transport, inner, :supervisor, _} =
      List.keyfind(Supervisor.which_children(transport), :transport, 0)

    {^id, bandit, :supervisor, _} = List.keyfind(Supervisor.which_children(inner), id, 0)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    port
  end

  defp token(closure) when is_function(closure, 0), do: closure.()
  defp token(token), do: token

  defp options(token, origins, authority, ip) do
    cond do
      not valid?(token, origins, authority) ->
        {:error, :invalid_options}

      token == nil and authority == nil and not loopback?(ip) ->
        {:error, :token_required}

      true ->
        :ok
    end
  end

  defp public_options(nil, _tls, _hub), do: :ok

  defp public_options(_public, _tls, nil), do: {:error, :pairing_required}

  defp public_options(public, tls, _hub) when is_list(public) do
    with %{certfile: certfile, keyfile: keyfile, pin: pin} <- tls,
         true <- is_binary(certfile) and is_binary(keyfile) and is_binary(pin),
         true <- Keyword.keyword?(public) and valid_public?(public) do
      :ok
    else
      _bad -> {:error, :invalid_options}
    end
  end

  defp public_options(_public, _tls, _hub), do: {:error, :invalid_options}

  defp valid_public?(public) do
    ip = public[:ip]
    port = public[:port]
    address = public[:address]
    routes = Keyword.get(public, :routes, [])

    ip?(ip) and is_integer(port) and port in 0..65_535 and
      match?(
        {:ok, _},
        Helyx.Transport.WebSocket.PublicListener.parse_address(address, allow_zero_port: true)
      ) and valid_routes?(routes)
  end

  defp valid_routes?(routes) when is_list(routes) and length(routes) <= 8 do
    Enum.all?(routes, fn r ->
      match?({:ok, _}, Helyx.Transport.WebSocket.PublicListener.parse_address(r))
    end)
  end

  defp valid_routes?(_other), do: false

  defp ip?({_, _, _, _}), do: true
  defp ip?({_, _, _, _, _, _, _, _}), do: true
  defp ip?(_ip), do: false

  defp valid?(token, origins, authority),
    do:
      token?(token) and origins?(origins) and authority?(authority) and
        (token == nil or authority == nil)

  defp token?(token), do: token == nil or (is_binary(token) and token != "")
  defp origins?(origins), do: is_list(origins) and Enum.all?(origins, &is_binary/1)

  defp authority?(nil), do: true

  defp authority?({mod, _arg}) when is_atom(mod) do
    Code.ensure_loaded?(mod) and
      Helyx.Transport.WebSocket.Authority in List.flatten(
        Keyword.get_values(mod.module_info(:attributes), :behaviour)
      )
  end

  defp authority?(_authority), do: false

  defp mobile_option(nil), do: {:ok, nil}

  defp mobile_option(server)
       when is_pid(server) or (is_atom(server) and not is_boolean(server)),
       do: {:ok, %{server: server}}

  defp mobile_option(_server), do: {:error, :invalid_options}

  defp with_mobile_extension(extensions, nil), do: extensions

  defp with_mobile_extension(extensions, %{server: server}) when is_list(extensions) do
    already? =
      Enum.any?(extensions, fn
        Helyx.MobileBundle.Extension -> true
        {Helyx.MobileBundle.Extension, _opts} -> true
        _ -> false
      end)

    if already?, do: extensions, else: extensions ++ [{Helyx.MobileBundle.Extension, server}]
  end

  defp with_mobile_extension(extensions, _mobile), do: extensions

  defp with_product_control_extension(extensions, core) when is_list(extensions) do
    if Helyx.ProductControl.configured?(core) do
      extensions
      |> append_if_missing(Helyx.ProductControl.Extension)
      |> append_if_missing(Helyx.Changes.Extension)
    else
      extensions
    end
  end

  defp with_product_control_extension(extensions, _core), do: extensions

  defp append_if_missing(extensions, target) do
    if has_extension?(extensions, target), do: extensions, else: extensions ++ [target]
  end

  defp has_extension?(extensions, target) do
    Enum.any?(extensions, fn
      ^target -> true
      {^target, _opts} -> true
      _ -> false
    end)
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_ip), do: false

  @impl Plug
  def init(config), do: config

  @impl Plug
  def call(%Plug.Conn{path_info: ["ota", "manifest"]} = conn, config), do: mobile(conn, config)
  def call(%Plug.Conn{path_info: ["mobile" | _]} = conn, config), do: mobile(conn, config)

  # Public listener never serves webhooks, `/mcp`, or `/control`.
  def call(conn, %{listener: :public} = config) do
    if webhook_path?(conn) or conn.path_info in [["mcp"], ["control"]] do
      conn |> Plug.Conn.send_resp(404, "") |> Plug.Conn.halt()
    else
      websocket(conn, config)
    end
  end

  def call(%Plug.Conn{path_info: ["mcp"]} = conn, config), do: mcp(conn, config)
  def call(%Plug.Conn{path_info: ["control"]} = conn, config), do: control(conn, config)

  def call(conn, config) do
    if webhook_path?(conn) do
      webhook(conn, config)
    else
      websocket(conn, config)
    end
  end

  defp mobile(conn, %{mobile: nil}),
    do: conn |> Plug.Conn.send_resp(404, "") |> Plug.Conn.halt()

  defp mobile(conn, %{mobile: mobile}), do: Helyx.MobileBundle.Plug.call(conn, mobile)

  defp mcp(conn, config) do
    case Helyx.Transport.WebSocket.Gate.enter(config.gate, :mcp) do
      :full ->
        conn |> Plug.Conn.send_resp(503, "") |> Plug.Conn.halt()

      :ok ->
        try do
          Helyx.MCPServer.call(conn, config.core)
        after
          Helyx.Transport.WebSocket.Gate.leave(config.gate, :mcp)
        end
    end
  end

  defp control(conn, config) do
    case Helyx.Transport.WebSocket.Gate.enter(config.gate, :control) do
      :full ->
        conn |> Plug.Conn.send_resp(503, "") |> Plug.Conn.halt()

      :ok ->
        try do
          Helyx.ProductControl.Plug.call(conn, config)
        after
          Helyx.Transport.WebSocket.Gate.leave(config.gate, :control)
        end
    end
  end

  defp webhook(conn, config) do
    with "POST" <- conn.method,
         ["hooks", id] <- conn.path_info,
         true <- byte_size(id) in 1..64,
         {:ok, authority} <- webhook_authority(config),
         :ok <- Helyx.Transport.WebSocket.Gate.enter(config.gate, :webhook) do
      try do
        answer(authority, id, read_body(conn))
      after
        Helyx.Transport.WebSocket.Gate.leave(config.gate, :webhook)
      end
    else
      :full ->
        conn |> Plug.Conn.send_resp(503, "") |> Plug.Conn.halt()

      _ ->
        conn |> Plug.Conn.send_resp(404, "") |> Plug.Conn.halt()
    end
  end

  defp webhook_path?(%Plug.Conn{path_info: ["hooks" | _]}), do: true
  defp webhook_path?(%Plug.Conn{}), do: false

  defp webhook_authority(%{authority: {mod, _arg} = authority}) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :webhook, 3),
      do: {:ok, authority},
      else: :error
  end

  defp webhook_authority(_config), do: :error

  defp read_body(conn) do
    case Plug.Conn.read_body(conn,
           length: @max_payload,
           read_length: @max_payload,
           read_timeout: 30_000
         ) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _partial, conn} -> {:over, conn}
      {:error, _reason} -> {:error, conn}
    end
  end

  defp answer({mod, arg}, id, {:ok, body, read}) do
    request = %{headers: read.req_headers, body: body}

    try do
      case mod.webhook(arg, id, request) do
        {:ok, status, text} when status in 200..599 -> respond(read, status, text)
        _other -> respond(read, 503, "")
      end
    catch
      :exit, _reason -> respond(read, 503, "")
    end
  end

  defp answer(_authority, _id, {:over, read}), do: respond(read, 413, "")
  defp answer(_authority, _id, {:error, read}), do: respond(read, 400, "")

  defp respond(conn, status, text) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, text)
    |> Plug.Conn.halt()
  end

  defp websocket(conn, config) do
    cond do
      not origin?(Plug.Conn.get_req_header(conn, "origin"), config.origins) ->
        conn |> Plug.Conn.send_resp(403, "") |> Plug.Conn.halt()

      Helyx.Transport.WebSocket.Gate.enter(config.gate, config.listener) != :ok ->
        conn |> Plug.Conn.send_resp(503, "") |> Plug.Conn.halt()

      true ->
        options =
          if config.listener == :public, do: [timeout: :infinity], else: []

        conn
        |> Plug.Conn.upgrade_adapter(
          :websocket,
          {Helyx.Transport.WebSocket.Connection, config, options}
        )
        |> Plug.Conn.halt()
    end
  end

  defp origin?([], _origins), do: true
  defp origin?([origin], origins), do: origin in origins
  defp origin?(_two_or_more, _origins), do: false
end
