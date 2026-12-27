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

    cond do
      is_binary(opts[:data_dir]) and opts[:data_dir] != "" ->
        dir = Path.expand(opts[:data_dir])
        {:ok, %{app: Path.basename(dir), data_dir: dir}}

      is_binary(opts[:product]) and opts[:product] != "" ->
        with {:ok, app} <- validate_product_name(opts[:product]) do
          {:ok, %{app: app, data_dir: Path.join(products_root, app)}}
        end

      is_binary(env_dir = get_env.("HELYX_DATA_DIR")) and env_dir != "" ->
        dir = Path.expand(env_dir)
        {:ok, %{app: Path.basename(dir), data_dir: dir}}

      match?({:ok, _}, find_checkout_app(cwd)) ->
        {:ok, app} = find_checkout_app(cwd)
        {:ok, %{app: app, data_dir: Path.join(products_root, app)}}

      true ->
        resolve_from_products_root(products_root)
    end
  end

  @doc "Lists products discovered under `~/.helyx/products` (and current checkout) with live status."
  @spec discover_products(keyword()) :: [map()]
  def discover_products(opts \\ []) do
    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
    root = products_root(opts)

    from_root =
      root
      |> list_subdirs()
      |> Enum.map(fn {name, dir} -> %{app: name, data_dir: dir} end)

    from_checkout =
      case find_checkout_app(cwd) do
        {:ok, app} -> [%{app: app, data_dir: Path.join(root, app)}]
        :none -> []
      end

    (from_checkout ++ from_root)
    |> Enum.uniq_by(& &1.data_dir)
    |> Enum.map(&probe_product(&1, opts))
  end

  @doc "Sends a control action (`status`, `guide`, `reload`, `enter_safe_mode`, `restart_full`)."
  @spec call(String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def call(action, params \\ %{}, opts \\ []) when is_binary(action) and is_map(params) do
    with {:ok, target} <- resolve_target(opts) do
      call_target(target, action, params, opts)
    end
  end

  @doc "Sends a control action to a resolved target."
  @spec call_target(target(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def call_target(target, action, params \\ %{}, opts \\ []) do
    with {:ok, server} <- read_server_file(target),
         {:ok, url} <- control_url(server),
         headers <- auth_headers(server.token),
         body <- JSON.encode!(Map.put(params, "action", action)),
         timeout <- timeout_for(action, opts) do
      post_control(target, url, headers, body, timeout, opts)
    end
  end

  defp probe_product(target, opts) do
    case call_target(target, "status", %{}, Keyword.put(opts, :timeout_ms, 2_000)) do
      {:ok, status} ->
        %{
          "app" => status["app"] || target.app,
          "data_dir" => target.data_dir,
          "running" => true,
          "mode" => status["mode"],
          "can_reload" => status["can_reload"],
          "source_dir" => status["source_dir"]
        }

      {:error, _reason} ->
        %{
          "app" => target.app,
          "data_dir" => target.data_dir,
          "running" => false
        }
    end
  end

  defp post_control(target, url, headers, body, timeout_ms, opts) do
    http_post = Keyword.get(opts, :http_post, &default_http_post/4)

    case http_post.(url, headers, body, timeout_ms) do
      {:ok, status, resp_body} ->
        parse_response(status, resp_body)

      {:error, :econnrefused} ->
        {:error, "product #{target.app} is not running (start it with `mix run --no-halt`)"}

      {:error, :timeout} ->
        {:error, "control request to #{target.app} timed out after #{timeout_ms}ms"}

      {:error, reason} ->
        {:error, "could not reach #{target.app}: #{format_transport_error(reason)}"}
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

  defp default_http_post(url, headers, body, timeout_ms) do
    _ = Application.ensure_all_started(:inets)
    _ = Application.ensure_all_started(:crypto)

    char_headers =
      Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    request = {String.to_charlist(url), char_headers, ~c"application/json", body}
    http_opts = [timeout: timeout_ms, connect_timeout: @connect_timeout_ms, autoredirect: false]

    case :httpc.request(:post, request, http_opts, body_format: :binary) do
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
      {:inet, _opts, :econnrefused} -> true
      _ -> false
    end)
  end

  defp connect_refused?(_), do: false

  defp read_server_file(%{app: app, data_dir: data_dir}) do
    path = Path.join(data_dir, "server.json")

    with {:ok, raw} <- File.read(path),
         {:ok, %{"address" => addr, "port" => port} = data}
         when is_binary(addr) and is_integer(port) and port in 1..65_535 <- decode_json(raw) do
      token = Map.get(data, "token")
      {:ok, %{address: addr, port: port, token: if(is_binary(token) and token != "", do: token)}}
    else
      {:error, :enoent} ->
        {:error, "product #{app} is not running (no #{path}; start it with `mix run --no-halt`)"}

      _ ->
        {:error, "invalid server discovery file at #{path}"}
    end
  end

  defp control_url(%{address: addr, port: port}) do
    if loopback_host?(addr) do
      host = if String.contains?(addr, ":"), do: "[#{addr}]", else: addr
      {:ok, "http://#{host}:#{port}/control"}
    else
      {:error, "refusing non-loopback server address #{inspect(addr)} in server.json"}
    end
  end

  defp loopback_host?("localhost"), do: true
  defp loopback_host?("::1"), do: true

  defp loopback_host?(addr) when is_binary(addr) do
    case :inet.parse_address(String.to_charlist(addr)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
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
    Keyword.get(
      opts,
      :timeout_ms,
      if(action == "reload", do: @reload_timeout_ms, else: @default_timeout_ms)
    )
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
