defmodule HelyxCLI.ControlClient do
  @moduledoc """
  Zero-dependency client for a running Helyx product's loopback `POST /control`
  endpoint. Uses OTP `:httpc` and `:crypto` (so `helyx_cli` stays zero-dep) and
  authenticates with HMAC-SHA256 proof derived from `server.json` without ever
  transmitting the raw server token.
  """

  @default_timeout_ms 15_000
  @reload_timeout_ms 180_000
  @connect_timeout_ms 3_000
  @max_manifest_bytes 16_384

  @type target :: %{app: String.t(), data_dir: Path.t()}

  @doc "Resolves which product data directory to target from flags, env, manifest, or discovery."
  @spec resolve_target(keyword()) :: {:ok, target()} | {:error, String.t()}
  def resolve_target(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
    products_root = products_root(opts)

    case {Keyword.fetch(opts, :data_dir), Keyword.fetch(opts, :product)} do
      {{:ok, _}, {:ok, _}} ->
        {:error, "pass either `--product` or `--data-dir`, not both"}

      {{:ok, dir}, :error} when is_binary(dir) and dir != "" ->
        {:ok, dir_target(dir)}

      {{:ok, _invalid}, :error} ->
        {:error, "invalid `--data-dir`: expected non-empty directory path"}

      {:error, {:ok, name}} when is_binary(name) and name != "" ->
        resolve_named_product(name, products_root)

      {:error, {:ok, _invalid}} ->
        {:error, "invalid `--product`: expected non-empty product name"}

      {:error, :error} ->
        resolve_fallback_target(get_env, cwd, products_root)
    end
  end

  @doc "Lists products discovered under `~/.helyx/products` (plus explicit/env/checkout targets) with live status."
  @spec discover_products(keyword()) :: [map()]
  def discover_products(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
    root = products_root(opts)

    targets =
      (explicit_targets(opts, get_env, root) ++
         checkout_targets(cwd, root) ++
         root_targets(root))
      |> Enum.uniq_by(& &1.data_dir)

    targets
    |> Task.async_stream(&probe_product(&1, opts),
      max_concurrency: 8,
      timeout: 2_500,
      on_timeout: :kill_task
    )
    |> Enum.zip(targets)
    |> Enum.map(&collect_probe_result/1)
  end

  defp resolve_named_product(name, products_root) do
    with {:ok, app} <- validate_product_name(name) do
      {:ok, %{app: app, data_dir: Path.join(products_root, app)}}
    end
  end

  defp resolve_fallback_target(get_env, cwd, products_root) do
    env_dir = get_env.("HELYX_DATA_DIR")

    cond do
      present?(env_dir) ->
        {:ok, dir_target(env_dir)}

      match?({:ok, _}, find_checkout_app(cwd)) ->
        {:ok, app} = find_checkout_app(cwd)
        {:ok, %{app: app, data_dir: Path.join(products_root, app)}}

      true ->
        resolve_from_products_root(products_root)
    end
  end

  defp explicit_targets(opts, get_env, root) do
    [
      if(present?(opts[:data_dir]), do: dir_target(opts[:data_dir])),
      optional_named_target(opts[:product], root),
      optional_dir_target(get_env.("HELYX_DATA_DIR"))
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp optional_named_target(name, root) do
    if present?(name) do
      case validate_product_name(name) do
        {:ok, valid} -> %{app: valid, data_dir: Path.join(root, valid)}
        _ -> nil
      end
    end
  end

  defp optional_dir_target(dir), do: if(present?(dir), do: dir_target(dir))

  defp checkout_targets(cwd, root) do
    case find_checkout_app(cwd) do
      {:ok, app} -> [%{app: app, data_dir: Path.join(root, app)}]
      :none -> []
    end
  end

  defp root_targets(root) do
    root
    |> list_subdirs()
    |> Enum.map(fn {name, dir} -> %{app: name, data_dir: dir} end)
  end

  defp collect_probe_result({{:ok, result}, _target}), do: result

  defp collect_probe_result({{:exit, _reason}, target}) do
    %{
      "app" => target.app,
      "data_dir" => target.data_dir,
      "running" => "unknown",
      "error" => "status probe timed out (product may be busy compiling)"
    }
  end

  defp present?(val), do: is_binary(val) and val != ""

  @doc "Sends a control action (`status`, `guide`, `reload`, `enter_safe_mode`, `restart_full`)."
  @spec call(String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def call(action, params \\ %{}, opts \\ []) when is_binary(action) and is_map(params) do
    with {:ok, target} <- resolve_target(opts) do
      call_target(target, action, params, opts)
    end
  end

  defp dir_target(dir) do
    expanded = Path.expand(dir)
    %{app: Path.basename(expanded), data_dir: expanded}
  end

  defp probe_product(target, opts) do
    case call_target_raw(target, "status", %{}, Keyword.put(opts, :timeout_ms, 2_000)) do
      {:ok, status} ->
        %{
          "app" => status["app"] || target.app,
          "data_dir" => target.data_dir,
          "running" => true,
          "mode" => status["mode"],
          "can_reload" => status["can_reload"],
          "source_dir" => status["source_dir"]
        }
        |> maybe_put_list("guide_topics", status["guide_topics"])
        |> maybe_put_list("api_modules", status["api_modules"])

      {:error, :not_running, _msg} ->
        %{
          "app" => target.app,
          "data_dir" => target.data_dir,
          "running" => false
        }

      {:error, _kind, msg} ->
        %{
          "app" => target.app,
          "data_dir" => target.data_dir,
          "running" => "unknown",
          "error" => msg
        }
    end
  end

  defp maybe_put_list(map, key, val) when is_list(val) and val != [], do: Map.put(map, key, val)
  defp maybe_put_list(map, _key, _other), do: map

  defp call_target_raw(target, action, params, opts) do
    with {:ok, server} <- read_server_file_raw(target) do
      call_server_raw(target, server, action, params, opts)
    end
  end

  defp call_server_raw(target, server, action, params, opts) do
    with {:ok, url, ipv6?} <- control_url(server),
         headers <- auth_headers(server.token),
         body <- JSON.encode!(Map.put(params, "action", action)),
         timeout <- timeout_for(action, opts) do
      post_control_raw(target, url, ipv6?, headers, body, timeout, opts)
    end
  end

  @doc "Sends a control action to a resolved target."
  @spec call_target(target(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def call_target(target, action, params \\ %{}, opts \\ []) do
    case call_target_raw(target, action, params, opts) do
      {:ok, result} -> {:ok, result}
      {:error, _kind, msg} -> {:error, msg}
    end
  end

  @doc false
  @spec read_server(Path.t()) :: {:ok, map()} | {:error, String.t()}
  def read_server(data_dir) when is_binary(data_dir) do
    target = dir_target(data_dir)

    case read_server_file_raw(target) do
      {:ok, server} -> {:ok, Map.put(server, :target, target)}
      {:error, _kind, msg} -> {:error, msg}
    end
  end

  @doc false
  @spec call_server(map(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def call_server(%{target: target} = server, action, params \\ %{}, opts \\ [])
      when is_binary(action) and is_map(params) do
    case call_server_raw(target, server, action, params, opts) do
      {:ok, result} -> {:ok, result}
      {:error, _kind, msg} -> {:error, msg}
    end
  end

  defp post_control_raw(target, url, ipv6?, headers, body, timeout_ms, opts) do
    http_post = Keyword.get(opts, :http_post)

    result =
      if is_function(http_post, 4) do
        http_post.(url, headers, body, timeout_ms)
      else
        default_http_post(url, headers, body, timeout_ms, ipv6?)
      end

    case result do
      {:ok, status, resp_body} ->
        case parse_response(status, resp_body) do
          {:ok, res} -> {:ok, res}
          {:error, msg} -> {:error, :server, msg}
        end

      {:error, :econnrefused} ->
        {:error, :not_running,
         "product #{target.app} is not running (start it with `mix run --no-halt`)"}

      {:error, :timeout} ->
        {:error, :timeout,
         "control request to #{target.app} timed out after #{timeout_ms}ms (note: an in-flight action may still complete on the server)"}

      {:error, reason} ->
        {:error, :transport, "could not reach #{target.app}: #{format_transport_error(reason)}"}
    end
  end

  defp parse_response(status, body) do
    case decode_json(body) do
      {:ok, %{"ok" => true, "result" => result}} when status in 200..299 ->
        {:ok, result}

      {:ok, %{"ok" => false, "error" => msg}} when is_binary(msg) ->
        {:error, msg}

      _ ->
        {:error, "server returned HTTP #{status}"}
    end
  end

  defp default_http_post(url, headers, body, timeout_ms, ipv6?) do
    _ = Application.ensure_all_started(:inets)
    _ = Application.ensure_all_started(:crypto)

    char_headers =
      Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    request = {String.to_charlist(url), char_headers, ~c"application/json", body}
    http_opts = [timeout: timeout_ms, connect_timeout: @connect_timeout_ms, autoredirect: false]
    opts = [body_format: :binary] ++ if(ipv6?, do: [socket_opts: [:inet6]], else: [])

    if ipv6?, do: :httpc.set_options(ipfamily: :inet6fb4)

    case :httpc.request(:post, request, http_opts, opts) do
      {:ok, {{_vsn, status, _reason}, _resp_headers, resp_body}} ->
        {:ok, status, resp_body}

      {:error, {:failed_connect, details}} ->
        if connect_refused?(details), do: {:error, :econnrefused}, else: {:error, details}

      {:error, :timeout} ->
        {:error, :timeout}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp connect_refused?(details) when is_list(details) do
    Enum.any?(details, fn
      {family, _opts, :econnrefused} when family in [:inet, :inet6] -> true
      _ -> false
    end)
  end

  defp connect_refused?(_), do: false

  defp read_server_file_raw(%{app: app, data_dir: data_dir}) do
    path = Path.join(data_dir, "server.json")

    with {:ok, raw} <- File.read(path),
         {:ok, %{"address" => addr, "port" => port} = data}
         when is_binary(addr) and is_integer(port) and port in 1..65_535 <- decode_json(raw) do
      token = Map.get(data, "token")

      {:ok,
       %{
         address: addr,
         port: port,
         token: if(is_binary(token) and token != "", do: token),
         fp: :crypto.hash(:sha256, raw)
       }}
    else
      {:error, :enoent} ->
        {:error, :not_running,
         "product #{app} is not running (no #{path}; start it with `mix run --no-halt`)"}

      _ ->
        {:error, :invalid, "invalid server discovery file at #{path}"}
    end
  end

  defp control_url(%{address: addr, port: port}) do
    case normalize_loopback_host(addr) do
      {:ok, host, ipv6?} ->
        formatted = if ipv6?, do: "[#{host}]", else: host
        {:ok, "http://#{formatted}:#{port}/control", ipv6?}

      :error ->
        {:error, :invalid, "refusing non-loopback server address #{inspect(addr)} in server.json"}
    end
  end

  defp normalize_loopback_host("localhost"), do: {:ok, "127.0.0.1", false}
  defp normalize_loopback_host("0.0.0.0"), do: {:ok, "127.0.0.1", false}
  defp normalize_loopback_host("::"), do: {:ok, "::1", true}
  defp normalize_loopback_host("::1"), do: {:ok, "::1", true}

  defp normalize_loopback_host(addr) when is_binary(addr) do
    case :inet.parse_address(String.to_charlist(addr)) do
      {:ok, {127, _, _, _}} -> {:ok, addr, false}
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> {:ok, "::1", true}
      _ -> :error
    end
  end

  defp auth_headers(nil), do: []

  defp auth_headers(token) when is_binary(token) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    key = :crypto.hash(:sha256, token)
    proof = Base.encode64(:crypto.mac(:hmac, :sha256, key, nonce))
    [{"x-helyx-nonce", nonce}, {"x-helyx-proof", proof}]
  end

  defp timeout_for(action, opts) do
    default =
      cond do
        action in ["reload", "reload_scoped", "enter_safe_mode", "restart_full"] ->
          @reload_timeout_ms

        action == "invoke" ->
          305_000

        true ->
          @default_timeout_ms
      end

    Keyword.get(opts, :timeout_ms, default)
  end

  defp resolve_from_products_root(root) do
    candidates =
      root
      |> list_subdirs()
      |> Enum.filter(fn {_name, dir} -> File.regular?(Path.join(dir, "server.json")) end)

    case candidates do
      [] ->
        {:error,
         "no running Helyx product found. Run `helyx new <app>` to create one, or start an existing product with `mix run --no-halt`."}

      [{app, dir}] ->
        {:ok, %{app: app, data_dir: dir}}

      many ->
        names = Enum.map_join(many, ", ", &elem(&1, 0))

        {:error,
         "multiple Helyx products found (#{names}); pass `--product <name>` or `--data-dir <dir>`"}
    end
  end

  defp list_subdirs(root) do
    if File.dir?(root) do
      root
      |> File.ls!()
      |> Enum.sort()
      |> Enum.map(&{&1, Path.join(root, &1)})
      |> Enum.filter(fn {_name, dir} -> File.dir?(dir) end)
    else
      []
    end
  end

  defp find_checkout_app(cwd) do
    cwd
    |> Path.expand()
    |> ancestors()
    |> Enum.find_value(:none, fn dir ->
      manifest = Path.join([dir, "priv", "helyx_manifest.json"])

      with {:ok, raw} <- read_bounded(manifest, @max_manifest_bytes),
           {:ok, %{"app" => app}} when is_binary(app) and app != "" <- decode_json(raw),
           {:ok, valid} <- validate_product_name(app) do
        {:ok, valid}
      else
        _ -> nil
      end
    end)
  end

  defp ancestors(dir) do
    parent = Path.dirname(dir)
    if parent == dir, do: [dir], else: [dir | ancestors(parent)]
  end

  defp validate_product_name(name) when is_binary(name) do
    if Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, name) do
      {:ok, name}
    else
      {:error, "invalid product name #{inspect(name)}"}
    end
  end

  defp products_root(opts) do
    Keyword.get_lazy(opts, :products_root, fn -> Path.expand("~/.helyx/products") end)
  end

  defp read_bounded(path, max_bytes) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= max_bytes -> File.read(path)
      _ -> :error
    end
  end

  defp decode_json(raw) do
    {:ok, JSON.decode!(raw)}
  rescue
    _ -> :error
  end

  defp format_transport_error(reason) when is_binary(reason), do: reason
  defp format_transport_error(reason), do: inspect(reason)
end
