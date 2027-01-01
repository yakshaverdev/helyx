defmodule Helyx.Transport.WebSocket.PublicListener do
  @moduledoc """
  Resolves and persists the optional public TLS listener configuration for
  remote pairing (`helyx dev --public`, `HELYX_PUBLIC_LISTEN`,
  `HELYX_PUBLIC_ADDRESS`, and `HELYX_PUBLIC_PORT`).

  When enabled without an explicit port, allocates a high TCP port once and
  persists it in `<data_dir>/tls/public_port` (`0o600`) so restarts reuse the
  same port and existing mobile/desktop pairings remain valid. Auto-detects
  non-virtual LAN IPv4 and Tailscale (`100.64.0.0/10`) routes so generated QR
  links carry primary and fallback routes automatically.
  """

  alias Helyx.Transport.WebSocket.TLS

  @tls_dir "tls"
  @port_file "public_port"
  @max_port_file_bytes 16
  @max_fallback_routes 4
  @ignored_if_prefixes ~w(
    lo docker br- veth virbr cni flannel podman kube vxlan awdl llw anpi bridge
    lxdbr lxcbr vmnet vboxnet
  )
  @tunnel_if_prefixes ~w(utun tun tap wg)

  @type resolved :: %{
          public: keyword(),
          tls: TLS.t(),
          address: String.t(),
          routes: [String.t()],
          port: :inet.port_number()
        }

  @doc """
  Resolves public TLS listener options for `data_dir` from environment variables
  (or explicit overrides in `opts`).

  Returns `{:ok, :disabled}` when no public listener env/option is set,
  `{:ok, {:enabled, resolved}}` when ready for `Helyx.Transport.WebSocket.start_link/1`,
  or `{:error, reason}` on invalid configuration, missing LAN route, or TLS/port errors.
  """
  @spec resolve(Path.t(), keyword()) ::
          {:ok, :disabled | {:enabled, resolved()}} | {:error, term()}
  def resolve(data_dir, opts \\ []) when is_binary(data_dir) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    listen = normalize_env(Keyword.get(opts, :public_listen, get_env.("HELYX_PUBLIC_LISTEN")))
    address = normalize_env(Keyword.get(opts, :public_address, get_env.("HELYX_PUBLIC_ADDRESS")))
    port_raw = normalize_env(Keyword.get(opts, :public_port, get_env.("HELYX_PUBLIC_PORT")))

    if disabled?(listen, address, port_raw) do
      {:ok, :disabled}
    else
      resolve_enabled(data_dir, listen, address, port_raw, opts)
    end
  end

  @doc """
  Parses an advertised `host:port` or `[ipv6]:port` address. Rejects wildcards
  (`0.0.0.0`, `::`), empty hosts, IPv6 zone IDs, and ports outside `1..65_535`
  (or `0..65_535` when `allow_zero_port: true`).
  """
  @spec parse_address(String.t(), keyword()) ::
          {:ok, %{host: String.t(), port: :inet.port_number(), address: String.t()}}
          | {:error, :invalid_address}
  def parse_address(value, opts \\ [])

  def parse_address(value, opts) when is_binary(value) do
    trimmed = String.trim(value)
    allow_zero_port? = Keyword.get(opts, :allow_zero_port, false)

    case Regex.run(~r/\A(?:\[([^\]]+)\]|([A-Za-z0-9.-]+)):(\d+)\z/, trimmed) do
      [_, bracket, "", port_str] ->
        validate_parsed_address(bracket, port_str, true, allow_zero_port?)

      [_, "", host, port_str] ->
        validate_parsed_address(host, port_str, false, allow_zero_port?)

      _other ->
        {:error, :invalid_address}
    end
  end

  def parse_address(_other, _opts), do: {:error, :invalid_address}

  @doc "Parses a TCP port (`1..65_535`) from an integer or decimal string."
  @spec parse_port(integer() | String.t()) :: {:ok, :inet.port_number()} | {:error, :invalid_port}
  def parse_port(port) when is_integer(port) and port in 1..65_535, do: {:ok, port}

  def parse_port(str) when is_binary(str) do
    case Integer.parse(String.trim(str)) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _other -> {:error, :invalid_port}
    end
  end

  def parse_port(_other), do: {:error, :invalid_port}

  @doc "Returns the default wildcard bind IP (dual-stack `::` when IPv6 is available, else `0.0.0.0`)."
  @spec default_bind_ip() :: :inet.ip_address()
  def default_bind_ip do
    case :gen_udp.open(0, [:inet6]) do
      {:ok, sock} ->
        :gen_udp.close(sock)
        {0, 0, 0, 0, 0, 0, 0, 0}

      {:error, _no_ipv6} ->
        {0, 0, 0, 0}
    end
  end

  @doc "Formats a host/IP and port as `host:port` (bracketing IPv6 literals)."
  @spec format_host_port(String.t() | :inet.ip_address(), :inet.port_number()) :: String.t()
  def format_host_port(ip, port) when is_tuple(ip) do
    host = ip |> :inet.ntoa() |> List.to_string()
    if tuple_size(ip) == 8, do: "[#{host}]:#{port}", else: "#{host}:#{port}"
  end

  def format_host_port(host, port) when is_binary(host) do
    if String.contains?(host, ":"), do: "[#{host}]:#{port}", else: "#{host}:#{port}"
  end

  @doc """
  Reads or allocates and persists a stable public TLS port under `<data_dir>/tls/public_port`.
  """
  @spec ensure_port(Path.t(), keyword()) :: {:ok, :inet.port_number()} | {:error, term()}
  def ensure_port(data_dir, opts \\ []) when is_binary(data_dir) do
    dir = Path.join(data_dir, @tls_dir)
    path = Path.join(dir, @port_file)

    with :ok <- ensure_tls_dir(dir) do
      case File.lstat(path) do
        {:ok, %File.Stat{type: :regular}} ->
          read_persisted_port(path)

        {:ok, %File.Stat{type: type}} ->
          {:error, {:public_port_file, path, {:not_regular, type}}}

        {:error, :enoent} ->
          allocate_and_persist_port(path, opts)

        {:error, reason} ->
          {:error, {:public_port_file, path, reason}}
      end
    end
  end

  @doc """
  Detects usable non-virtual LAN and Tailscale (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`)
  host addresses, returning `{:ok, primary_host, fallback_hosts}` or `{:error, :no_public_address}`.
  """
  @spec detect_addresses(keyword()) ::
          {:ok, String.t(), [String.t()]} | {:error, :no_public_address}
  def detect_addresses(opts \\ []) do
    ifaddrs_fun = Keyword.get(opts, :ifaddrs_fun, &:inet.getifaddrs/0)
    default_ip_fun = Keyword.get(opts, :default_route_ip_fun, &detect_default_route_ip/0)
    family = Keyword.get(opts, :family, :dual)

    case ifaddrs_fun.() do
      {:ok, ifaddrs} ->
        default_ip = default_ip_fun.()
        candidates = collect_candidates(ifaddrs, default_ip, family)

        case select_routes(candidates) do
          [primary | rest] -> {:ok, primary, rest}
          [] -> {:error, :no_public_address}
        end

      {:error, _reason} ->
        {:error, :no_public_address}
    end
  end

  @doc "Formats a public listener error into an actionable message."
  @spec format_error(term()) :: String.t()
  def format_error(:no_public_address) do
    "could not detect a usable LAN or Tailscale IP address; pass --public-address host:port (or set HELYX_PUBLIC_ADDRESS)"
  end

  def format_error(:invalid_address) do
    "invalid public address; expected non-wildcard host:port or [ipv6]:port (port 1..65535)"
  end

  def format_error(:invalid_port) do
    "invalid public port; expected an integer between 1 and 65535"
  end

  def format_error({:invalid_public_listen, value}) do
    "invalid HELYX_PUBLIC_LISTEN #{inspect(value)}; expected auto, ip, or ip:port"
  end

  def format_error({:public_port_file, path, reason}) do
    "public port file #{path} is unreadable or invalid (#{inspect(reason)})"
  end

  def format_error({:tls_folder, :symlink}) do
    "tls directory must not be a symbolic link"
  end

  def format_error({:tls_folder, {:not_directory, type}}) do
    "tls path is not a directory (#{inspect(type)})"
  end

  def format_error({:tls_folder, reason}) do
    "could not prepare tls directory: #{:file.format_error(reason)}"
  end

  def format_error({:tls_file, path, reason}) do
    "invalid TLS file #{path}: #{inspect(reason)}"
  end

  def format_error(reason), do: inspect(reason)

  # -- Resolution internals --

  defp resolve_enabled(data_dir, listen, address_raw, port_raw, opts) do
    with {:ok, bind_ip, listen_port, listen_host} <- parse_listen(listen),
         {:ok, explicit_addr} <- parse_optional_address(address_raw),
         {:ok, explicit_port} <- parse_optional_port(port_raw),
         :ok <- ensure_tls_dir(Path.join(data_dir, @tls_dir)),
         {:ok, port} <- resolve_port(data_dir, explicit_port, listen_port, explicit_addr, opts),
         {:ok, address, routes} <-
           resolve_advertised(explicit_addr, listen_host, bind_ip, port, opts),
         {:ok, tls} <- TLS.ensure(data_dir) do
      public = [ip: bind_ip, port: port, address: address, routes: routes]

      {:ok,
       {:enabled,
        %{
          public: public,
          tls: tls,
          address: address,
          routes: routes,
          port: port
        }}}
    end
  end

  defp disabled?(nil, nil, nil), do: true

  defp disabled?(val, _address, _port) when is_binary(val),
    do: String.downcase(val) in ["0", "false", "no", "off"]

  defp disabled?(_listen, _address, _port), do: false

  defp normalize_env(nil), do: nil

  defp normalize_env(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_env(val) when is_integer(val), do: Integer.to_string(val)
  defp normalize_env(true), do: "auto"
  defp normalize_env(false), do: nil
  defp normalize_env(other), do: to_string(other)

  defp parse_listen(nil), do: {:ok, default_bind_ip(), nil, nil}

  defp parse_listen(val) when is_binary(val) do
    if String.downcase(val) in ["auto", "1", "true", "yes", "on"] do
      {:ok, default_bind_ip(), nil, nil}
    else
      parse_explicit_listen(val)
    end
  end

  defp parse_explicit_listen(val) do
    case split_bind_ip_port(val) do
      {:ok, ip, port} ->
        host = if wildcard_ip?(ip), do: nil, else: ip |> :inet.ntoa() |> List.to_string()
        {:ok, ip, port, host}

      :error ->
        {:error, {:invalid_public_listen, val}}
    end
  end

  defp split_bind_ip_port(val) do
    case parse_ip(val) do
      {:ok, ip} ->
        {:ok, ip, nil}

      :error ->
        case Regex.run(~r/\A(?:\[([^\]]+)\]|([^:]+)):(\d+)\z/, val) do
          [_, bracket, "", port_str] -> parse_ip_and_port(bracket, port_str)
          [_, "", host, port_str] -> parse_ip_and_port(host, port_str)
          _other -> :error
        end
    end
  end

  defp parse_ip_and_port(host, port_str) do
    with {:ok, ip} <- parse_ip(host),
         {:ok, port} <- parse_port(port_str) do
      {:ok, ip, port}
    else
      _ -> :error
    end
  end

  defp parse_optional_address(nil), do: {:ok, nil}
  defp parse_optional_address(raw), do: parse_address(raw)

  defp parse_optional_port(nil), do: {:ok, nil}
  defp parse_optional_port(raw), do: parse_port(raw)

  defp resolve_port(_data_dir, port, _listen_port, _addr, _opts) when is_integer(port),
    do: {:ok, port}

  defp resolve_port(_data_dir, nil, port, _addr, _opts) when is_integer(port), do: {:ok, port}

  defp resolve_port(_data_dir, nil, nil, %{port: port}, _opts), do: {:ok, port}

  defp resolve_port(data_dir, nil, nil, nil, opts), do: ensure_port(data_dir, opts)

  defp resolve_advertised(%{address: address}, _listen_host, _bind_ip, _port, _opts),
    do: {:ok, address, []}

  defp resolve_advertised(nil, listen_host, _bind_ip, port, _opts) when is_binary(listen_host),
    do: {:ok, format_host_port(listen_host, port), []}

  defp resolve_advertised(nil, nil, bind_ip, port, opts) do
    family = if tuple_size(bind_ip) == 4, do: :inet, else: :dual

    with {:ok, primary, fallbacks} <- detect_addresses(Keyword.put(opts, :family, family)) do
      address = format_host_port(primary, port)
      routes = Enum.map(fallbacks, &format_host_port(&1, port))
      {:ok, address, routes}
    end
  end

  # -- Address & port validation --

  defp validate_parsed_address(host, port_str, true, allow_zero_port?) do
    with {:ok, ip} <- parse_ipv6(host),
         true <- valid_advertised_ip?(ip),
         {:ok, port} <- parse_port_bound(port_str, allow_zero_port?) do
      canonical = ip |> :inet.ntoa() |> List.to_string()
      {:ok, %{host: canonical, port: port, address: "[#{canonical}]:#{port}"}}
    else
      _ -> {:error, :invalid_address}
    end
  end

  defp validate_parsed_address(host, port_str, false, allow_zero_port?) do
    with {:ok, canonical} <- canonical_unbracketed_host(host),
         {:ok, port} <- parse_port_bound(port_str, allow_zero_port?) do
      {:ok, %{host: canonical, port: port, address: "#{canonical}:#{port}"}}
    else
      _ -> {:error, :invalid_address}
    end
  end

  defp parse_port_bound(str, false), do: parse_port(str)

  defp parse_port_bound(str, true) when is_binary(str) do
    case Integer.parse(String.trim(str)) do
      {port, ""} when port in 0..65_535 -> {:ok, port}
      _other -> {:error, :invalid_port}
    end
  end

  defp canonical_unbracketed_host(host) when byte_size(host) in 1..253 do
    case parse_ipv4(host) do
      {:ok, ip} ->
        if valid_advertised_ip?(ip) do
          {:ok, ip |> :inet.ntoa() |> List.to_string()}
        else
          :error
        end

      :error ->
        if valid_dns_host?(host), do: {:ok, String.downcase(host)}, else: :error
    end
  end

  defp canonical_unbracketed_host(_host), do: :error

  defp valid_dns_host?(host) do
    if host =~ ~r/\A[A-Za-z0-9.-]+\z/ do
      labels = String.split(host, ".")
      valid_labels?(labels) and not numeric_pseudo_ip?(labels)
    else
      false
    end
  end

  defp valid_labels?(labels) do
    Enum.all?(labels, fn label ->
      byte_size(label) in 1..63 and
        not String.starts_with?(label, "-") and
        not String.ends_with?(label, "-")
    end)
  end

  defp numeric_pseudo_ip?(labels) do
    last_digits? = List.last(labels) =~ ~r/\A\d+\z/

    all_num_or_hex? =
      Enum.all?(labels, fn label ->
        label =~ ~r/\A(?:\d+|0[xX][0-9a-fA-F]+)\z/
      end)

    last_digits? or all_num_or_hex?
  end

  defp parse_ip(host) when is_binary(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  defp parse_ipv4(host) when is_binary(host) do
    case :inet.parse_ipv4strict_address(String.to_charlist(host)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  defp parse_ipv6(host) when is_binary(host) do
    if String.contains?(host, "%") do
      :error
    else
      case :inet.parse_ipv6strict_address(String.to_charlist(host)) do
        {:ok, ip} -> {:ok, ip}
        {:error, _} -> :error
      end
    end
  end

  defp valid_advertised_ip?(ip), do: not wildcard_ip?(ip) and not multicast_ip?(ip)

  defp wildcard_ip?({0, 0, 0, 0}), do: true
  defp wildcard_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  defp wildcard_ip?({0, 0, 0, 0, 0, 0xFFFF, 0, 0}), do: true
  defp wildcard_ip?(_ip), do: false

  defp multicast_ip?({a, _, _, _}) when a in 224..239, do: true

  defp multicast_ip?({0, 0, 0, 0, 0, 0xFFFF, hi, _})
       when Bitwise.bsr(hi, 8) in 224..239,
       do: true

  defp multicast_ip?({a, _, _, _, _, _, _, _}) when Bitwise.band(a, 0xFF00) == 0xFF00, do: true
  defp multicast_ip?(_ip), do: false

  # -- Port persistence --

  defp ensure_tls_dir(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        chmod_tls_dir(dir)

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, {:tls_folder, :symlink}}

      {:ok, %File.Stat{type: type}} ->
        {:error, {:tls_folder, {:not_directory, type}}}

      {:error, :enoent} ->
        case File.mkdir_p(dir) do
          :ok -> chmod_tls_dir(dir)
          {:error, reason} -> {:error, {:tls_folder, reason}}
        end

      {:error, reason} ->
        {:error, {:tls_folder, reason}}
    end
  end

  defp chmod_tls_dir(dir) do
    case File.chmod(dir, 0o700) do
      :ok -> :ok
      {:error, reason} -> {:error, {:tls_folder, reason}}
    end
  end

  defp read_persisted_port(path) do
    with {:ok, %File.Stat{type: :regular, size: size, mode: mode}}
         when size <= @max_port_file_bytes <-
           File.lstat(path),
         :ok <- enforce_port_file_mode(path, mode),
         {:ok, raw} <- read_bounded(path, @max_port_file_bytes),
         {:ok, port} <- parse_strict_port_file(raw) do
      {:ok, port}
    else
      {:ok, %File.Stat{type: :regular, size: size}} ->
        {:error, {:public_port_file, path, {:too_large, size}}}

      {:ok, %File.Stat{type: type}} ->
        {:error, {:public_port_file, path, {:not_regular, type}}}

      {:error, reason} ->
        {:error, {:public_port_file, path, reason}}
    end
  end

  defp enforce_port_file_mode(path, mode) do
    if Bitwise.band(mode, 0o777) == 0o600 do
      :ok
    else
      File.chmod(path, 0o600)
    end
  end

  defp read_bounded(path, max_bytes) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        try do
          case :file.read(fd, max_bytes + 1) do
            {:ok, data} when byte_size(data) <= max_bytes -> {:ok, data}
            {:ok, _oversized} -> {:error, :too_large}
            :eof -> {:error, :empty}
            {:error, reason} -> {:error, reason}
          end
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_strict_port_file(raw) when is_binary(raw) do
    case Regex.run(~r/\A([1-9]\d{0,4})\r?\n?\z/, raw) do
      [_, digits] -> parse_port(digits)
      _other -> {:error, :invalid_port}
    end
  end

  defp allocate_and_persist_port(path, opts) do
    allocator = Keyword.get(opts, :allocate_port_fun, &pick_ephemeral_port/0)

    with {:ok, port} <- allocator.() do
      publish_port_file(path, port)
    end
  end

  defp pick_ephemeral_port do
    case :gen_tcp.listen(0, [:binary, ip: {0, 0, 0, 0}, active: false, reuseaddr: true]) do
      {:ok, socket} ->
        try do
          :inet.port(socket)
        after
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Atomic non-overwriting publication: if two callers race on first boot,
  # exactly one wins and losers read back the winning port.
  defp publish_port_file(path, port) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}.#{nonce}"
    content = "#{port}\n"

    try do
      with :ok <- write_private_tmp(tmp, content) do
        link_or_fallback(tmp, path, content, port)
      end
    after
      _ = File.rm(tmp)
    end
  end

  defp write_private_tmp(tmp, content) do
    case :file.open(tmp, [:write, :exclusive, :binary, :raw]) do
      {:ok, fd} ->
        try do
          with :ok <- File.chmod(tmp, 0o600) do
            :file.write(fd, content)
          end
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, {:public_port_file, tmp, reason}}
    end
  end

  defp link_or_fallback(tmp, path, content, port) do
    case :file.make_link(tmp, path) do
      :ok ->
        {:ok, port}

      {:error, :eexist} ->
        read_persisted_port(path)

      {:error, reason} when reason in [:enotsup, :exdev, :eperm] ->
        write_exclusive_direct(path, content, port)

      {:error, reason} ->
        {:error, {:public_port_file, path, reason}}
    end
  end

  defp write_exclusive_direct(path, content, port) do
    case :file.open(path, [:write, :exclusive, :binary, :raw]) do
      {:ok, fd} ->
        try do
          with :ok <- File.chmod(path, 0o600),
               :ok <- :file.write(fd, content) do
            {:ok, port}
          else
            {:error, reason} -> {:error, {:public_port_file, path, reason}}
          end
        after
          :file.close(fd)
        end

      {:error, :eexist} ->
        read_persisted_port(path)

      {:error, reason} ->
        {:error, {:public_port_file, path, reason}}
    end
  end

  # -- Interface & route discovery --

  defp collect_candidates(ifaddrs, default_ip, family) do
    ifaddrs
    |> Enum.flat_map(&interface_candidates(&1, family))
    |> Enum.sort_by(fn {priority, ip, _host} ->
      default_rank = if ip == default_ip and not tailscale_ip?(ip), do: 0, else: 1
      {default_rank, priority, ip}
    end)
    |> Enum.uniq_by(fn {_priority, _ip, host} -> host end)
  end

  defp select_routes(candidates) do
    limit = 1 + @max_fallback_routes
    {top, rest} = Enum.split(candidates, limit)

    chosen =
      if Enum.any?(top, &tailscale_candidate?/1) do
        top
      else
        case Enum.find(rest, &tailscale_candidate?/1) do
          nil -> top
          ts -> List.replace_at(top, -1, ts)
        end
      end

    Enum.map(chosen, fn {_priority, _ip, host} -> host end)
  end

  defp tailscale_candidate?({_priority, ip, _host}), do: tailscale_ip?(ip)

  defp tailscale_ip?({100, b, _, _}) when b in 64..127, do: true
  defp tailscale_ip?({0xFD7A, 0x115C, 0xA1E0, _, _, _, _, _}), do: true
  defp tailscale_ip?(_ip), do: false

  defp interface_candidates({name_chars, props}, family) do
    name = List.to_string(name_chars)
    flags = Keyword.get(props, :flags, [])

    if usable_interface?(name, flags) do
      tunnel? = tunnel_interface?(name)

      for {:addr, ip} <- props,
          family_match?(ip, family),
          priority = classify_ip(ip, tunnel?),
          priority != nil do
        {priority, ip, ip |> :inet.ntoa() |> List.to_string()}
      end
    else
      []
    end
  end

  defp family_match?(ip, :inet), do: is_tuple(ip) and tuple_size(ip) == 4
  defp family_match?(ip, :inet6), do: is_tuple(ip) and tuple_size(ip) == 8
  defp family_match?(ip, :dual), do: is_tuple(ip) and tuple_size(ip) in [4, 8]

  defp usable_interface?(name, flags) do
    down = String.downcase(name)

    :up in flags and :running in flags and :loopback not in flags and
      not Enum.any?(@ignored_if_prefixes, &String.starts_with?(down, &1))
  end

  defp tunnel_interface?(name) do
    down = String.downcase(name)
    Enum.any?(@tunnel_if_prefixes, &String.starts_with?(down, &1))
  end

  # Priority: 1 = RFC1918 LAN IPv4, 2 = other non-tunnel IPv4, 3 = Tailscale IPv4,
  # 4 = Tailscale IPv6, 5 = other global IPv6.
  defp classify_ip({127, _, _, _}, _tunnel?), do: nil
  defp classify_ip({0, 0, 0, 0}, _tunnel?), do: nil
  defp classify_ip({169, 254, _, _}, _tunnel?), do: nil
  defp classify_ip({a, _, _, _}, _tunnel?) when a >= 224, do: nil
  defp classify_ip({100, b, _, _}, _tunnel?) when b in 64..127, do: 3
  defp classify_ip({_a, _b, _c, _d}, true), do: nil
  defp classify_ip({192, 168, _, _}, false), do: 1
  defp classify_ip({10, _, _, _}, false), do: 1
  defp classify_ip({172, b, _, _}, false) when b in 16..31, do: 1
  defp classify_ip({_a, _b, _c, _d}, false), do: 2

  defp classify_ip({0, 0, 0, 0, 0, 0, 0, 0}, _tunnel?), do: nil
  defp classify_ip({0, 0, 0, 0, 0, 0, 0, 1}, _tunnel?), do: nil

  defp classify_ip({a, _, _, _, _, _, _, _}, _tunnel?) when Bitwise.band(a, 0xFFC0) == 0xFE80,
    do: nil

  defp classify_ip({a, _, _, _, _, _, _, _}, _tunnel?) when Bitwise.band(a, 0xFF00) == 0xFF00,
    do: nil

  # Tailscale IPv6 (fd7a:115c:a1e0::/48) is allowed even on utun/tailscale interfaces.
  defp classify_ip({0xFD7A, 0x115C, 0xA1E0, _, _, _, _, _}, _tunnel?), do: 4
  defp classify_ip({_a, _b, _c, _d, _e, _f, _g, _h}, true), do: nil
  defp classify_ip({_a, _b, _c, _d, _e, _f, _g, _h}, false), do: 5
  defp classify_ip(_other, _tunnel?), do: nil

  # Non-sending UDP connect queries the OS routing table for the default outbound IPv4.
  defp detect_default_route_ip do
    case :gen_udp.open(0, [:binary, :inet]) do
      {:ok, sock} ->
        try do
          with :ok <- :gen_udp.connect(sock, {192, 0, 2, 1}, 80),
               {:ok, {ip, _port}} <- :inet.sockname(sock) do
            ip
          else
            _ -> nil
          end
        after
          :gen_udp.close(sock)
        end

      {:error, _} ->
        nil
    end
  end
end
