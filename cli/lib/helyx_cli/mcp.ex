defmodule HelyxCLI.MCP do
  @moduledoc """
  Thin 2-tool progressive stdio MCP (Model Context Protocol) server bridging
  external AI clients (Claude Code, Codex, Cursor, Claude Desktop) to Helyx
  scaffolding and any running Helyx product's loopback `POST /control` endpoint.

  Exposes a constant 2-tool surface (`helyx_discover` + `helyx_run`) so new
  CLI actions and live-reloaded product `wire_extensions` ops are immediately
  discoverable and callable without bloating client tool schemas.
  """

  alias HelyxCLI.{Catalog, ControlClient, Scaffold}

  @default_protocol "2025-06-18"
  @supported_protocols ["2024-11-05", "2025-06-18", "2025-11-25"]
  @discover_allowed_keys ~w(query product data_dir)
  @run_allowed_keys ~w(action params)
  @target_allowed_keys ~w(product data_dir)
  @new_allowed_keys ~w(name dir platforms plugins intent helyx_path helyx_ref db custom_ui)

  @pairing_guide %{
    "command" => "helyx dev --public",
    "remote_flag" => "--public-address <host:port>",
    "port_flag" => "--public-port <port>",
    "instructions" =>
      "Start the product with `helyx dev --public` (or `--public-address <tailscale-or-lan-host:port>`), " <>
        "then open Desktop → Settings → Servers & Devices → Create pairing QR and scan it in Helyx Mobile. " <>
        "Declarative Helyx.UI screens appear immediately on Mobile without an Expo build."
  }

  @doc "Runs the newline-delimited JSON-RPC 2.0 loop over raw UTF-8 stdin/stdout until EOF."
  @spec serve(keyword()) :: non_neg_integer()
  def serve(opts \\ []) do
    if not Keyword.has_key?(opts, :read_line) or not Keyword.has_key?(opts, :write_line) do
      _ = :io.setopts(:standard_io, encoding: :latin1)
    end

    read_line = Keyword.get(opts, :read_line, fn -> IO.binread(:stdio, :line) end)

    write_line =
      Keyword.get(opts, :write_line, fn line -> IO.binwrite(:stdio, [line, "\n"]) end)

    loop(read_line, write_line, opts)
    0
  end

  @doc "Handles a single decoded JSON-RPC message. Returns `{:reply, map}` or `:noreply`."
  @spec handle_message(term(), keyword()) :: {:reply, map()} | :noreply
  def handle_message(%{"method" => "initialize", "id" => id} = req, _opts) do
    case Map.get(req, "params", %{}) do
      params when is_map(params) ->
        requested = Map.get(params, "protocolVersion")
        version = if requested in @supported_protocols, do: requested, else: @default_protocol

        {:reply,
         ok_reply(id, %{
           "protocolVersion" => version,
           "capabilities" => %{"tools" => %{}},
           "serverInfo" => %{
             "name" => "helyx",
             "version" => Catalog.generator_version()
           }
         })}

      _invalid ->
        {:reply, error_reply(id, -32_602, "invalid params: expected object")}
    end
  end

  def handle_message(%{"method" => "notifications/" <> _}, _opts), do: :noreply

  def handle_message(%{"method" => "ping", "id" => id}, _opts),
    do: {:reply, ok_reply(id, %{})}

  def handle_message(%{"method" => "tools/list", "id" => id}, _opts),
    do: {:reply, ok_reply(id, %{"tools" => tool_definitions()})}

  def handle_message(%{"method" => "tools/call", "id" => id, "params" => params}, opts)
      when is_map(params) do
    with name when is_binary(name) <- Map.get(params, "name"),
         {:ok, args} <- extract_arguments(params) do
      {:reply, ok_reply(id, call_tool(name, args, opts))}
    else
      _ ->
        {:reply, error_reply(id, -32_602, "invalid params: expected tool name and arguments map")}
    end
  end

  def handle_message(%{"method" => "tools/call", "id" => id}, _opts) do
    {:reply, error_reply(id, -32_602, "invalid params: expected object")}
  end

  def handle_message(%{"method" => method, "id" => id}, _opts) do
    {:reply, error_reply(id, -32_601, "method not found: #{inspect(method)}")}
  end

  # Notifications (messages without an id) and JSON-RPC responses never receive a reply.
  def handle_message(%{"method" => _method}, _opts), do: :noreply
  def handle_message(%{"id" => _id, "result" => _result}, _opts), do: :noreply
  def handle_message(%{"id" => _id, "error" => _error}, _opts), do: :noreply

  def handle_message(_other, _opts) do
    {:reply, error_reply(nil, -32_600, "invalid JSON-RPC request")}
  end

  @doc "Returns the 2 progressive MCP tool definitions (`helyx_discover` and `helyx_run`)."
  @spec tool_definitions() :: [map()]
  def tool_definitions do
    [
      %{
        "name" => "helyx_discover",
        "description" =>
          "Discover Helyx actions (with parameter schemas), running products on this machine, " <>
            "and a running product's live custom wire_extensions operations.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "query" => %{
              "type" => "string",
              "description" =>
                "Optional substring filter over action and product op names/descriptions"
            },
            "product" => %{
              "type" => "string",
              "description" => "Optional product app name to inspect live ops for"
            },
            "data_dir" => %{
              "type" => "string",
              "description" => "Optional explicit product data directory to inspect live ops for"
            }
          },
          "additionalProperties" => false
        }
      },
      %{
        "name" => "helyx_run",
        "description" =>
          "Run any Helyx action from helyx_discover: new (scaffold a product), products, " <>
            "status, guide, reload, safe_mode, or op (invoke a live product wire_extensions op).",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "action" => %{
              "type" => "string",
              "enum" => ~w(new products status guide reload safe_mode op),
              "description" => "Action name (see helyx_discover for parameter schemas)"
            },
            "params" => %{
              "type" => "object",
              "description" => "Action parameters (optional, defaults to {})"
            }
          },
          "required" => ["action"],
          "additionalProperties" => false
        }
      }
    ]
  end

  @doc "Returns the catalog of built-in actions exposed through `helyx_discover` and `helyx_run`."
  @spec action_catalog() :: [map()]
  def action_catalog do
    target_doc = %{"product" => "optional string", "data_dir" => "optional string"}
    all_plugins = Enum.map_join(Catalog.plugins(), ", ", & &1.id)
    default_plugins = Enum.join(Catalog.default_plugins(), ", ")

    [
      %{
        "name" => "new",
        "description" =>
          "Scaffold a new standalone Helyx product repository (defaults to cross-platform Helyx.UI screens for Desktop and Mobile).",
        "params" => %{
          "name" => "required string (snake_case OTP app name)",
          "dir" => "optional string (target directory, default ./<name>)",
          "platforms" =>
            "optional string or array of server|desktop|mobile (default: server,desktop,mobile; server is always included automatically)",
          "plugins" =>
            "optional string or array of plugin ids (valid: #{all_plugins}; default: #{default_plugins})",
          "intent" => "optional one-sentence app description",
          "db" =>
            "optional boolean (default true; set false to skip default SQLite DB and data_query/data_write)",
          "custom_ui" =>
            "optional boolean (default false; set true to also generate custom clients/desktop/ TSX and clients/mobile/ RN templates)",
          "helyx_ref" => "optional git tag or commit SHA on yakshaverdev/helyx",
          "helyx_path" => "optional local Helyx checkout path (exclusive with helyx_ref)"
        }
      },
      %{
        "name" => "products",
        "description" => "Discover Helyx products on this machine and check running status.",
        "params" => %{}
      },
      %{
        "name" => "status",
        "description" =>
          "Inspect a running product (mode, running, reloading, plugins, wire_extensions, children, source_dir, can_reload, versions, last_error).",
        "params" => target_doc
      },
      %{
        "name" => "guide",
        "description" =>
          "Read a version-matched Helyx guide (with live BEAM API reference) or an allowlisted Helyx.* API module before modifying product code.",
        "params" =>
          Map.put(
            target_doc,
            "topic",
            "required: guide topic (see guide_topics, e.g. extend | ui_screens | reload_and_safety) or allowlisted Helyx.* API module (see api_modules, e.g. Helyx.UI | Helyx.UI.Screen | Helyx.UI.Extension)"
          )
      },
      %{
        "name" => "reload",
        "description" =>
          "Compile and atomically hot-reload Elixir product modules, plugins, children, wire_extensions, and/or Desktop UI.",
        "params" => Map.put(target_doc, "scope", "optional: all (default) | server | ui")
      },
      %{
        "name" => "safe_mode",
        "description" =>
          "Enter safe mode (stops product code, keeps bare server up) or exit safe mode (restarts full mode).",
        "params" => Map.put(target_doc, "mode", "required: enter | exit")
      },
      %{
        "name" => "op",
        "description" =>
          "Invoke a live product-owned wire_extensions operation discovered via helyx_discover.",
        "params" =>
          Map.merge(target_doc, %{
            "op" => "required string (operation name, e.g. \"items.list\")",
            "params" => "optional object of operation parameters"
          })
      }
    ]
  end

  defp extract_arguments(params) do
    case Map.fetch(params, "arguments") do
      :error -> {:ok, %{}}
      {:ok, args} when is_map(args) -> {:ok, args}
      {:ok, _invalid} -> :error
    end
  end

  defp loop(read_line, write_line, opts) do
    case read_line.() do
      :eof ->
        :ok

      {:error, _reason} ->
        :ok

      line when is_binary(line) ->
        trimmed = String.trim(line)

        if trimmed != "" do
          process_line(trimmed, write_line, opts)
        end

        loop(read_line, write_line, opts)
    end
  end

  defp process_line(raw, write_line, opts) do
    reply =
      case decode_json(raw) do
        {:ok, msg} -> handle_message(msg, opts)
        :error -> {:reply, error_reply(nil, -32_700, "parse error: invalid JSON")}
      end

    case reply do
      {:reply, map} -> write_line.(JSON.encode!(map))
      :noreply -> :ok
    end
  end

  defp call_tool("helyx_discover", args, opts) do
    explicit_target? = Map.has_key?(args, "product") or Map.has_key?(args, "data_dir")

    with :ok <- check_allowed_keys(args, @discover_allowed_keys),
         {:ok, query} <- extract_optional_string(args, "query"),
         {:ok, target_opts} <- resolve_call_target_opts(opts, args),
         products = ControlClient.discover_products(target_opts),
         {:ok, {ops_target, ops_data_dir, product_ops, ops_error}} <-
           fetch_live_ops(target_opts, explicit_target?, products != []) do
      actions = filter_items(action_catalog(), query, ["name", "description"])
      filtered_ops = filter_items(product_ops, query, ["name", "access"])
      {guide_topics, api_modules} = extract_guide_metadata(products, ops_data_dir)

      payload =
        %{
          "actions" => actions,
          "products" => products,
          "product_ops" => filtered_ops,
          "ui_catalog" => Catalog.ui_catalog(),
          "ui_catalog_source" => "helyx_cli",
          "pairing" => @pairing_guide
        }
        |> maybe_put_map("ops_target", ops_target)
        |> maybe_put_map("ops_error", ops_error)
        |> maybe_put_map("guide_topics", guide_topics)
        |> maybe_put_map("api_modules", api_modules)

      tool_ok(JSON.encode!(payload))
    else
      {:error, msg} -> tool_error(msg)
    end
  end

  defp call_tool("helyx_run", args, opts) do
    with :ok <- check_allowed_keys(args, @run_allowed_keys),
         {:ok, action} <- extract_required_string(args, "action"),
         {:ok, params} <- extract_run_params(args) do
      run_action(action, params, opts)
    else
      {:error, msg} -> tool_error(msg)
    end
  end

  defp call_tool(name, _args, _opts), do: tool_error("unknown tool #{inspect(name)}")

  defp maybe_put_map(map, _key, nil), do: map
  defp maybe_put_map(map, key, val), do: Map.put(map, key, val)

  defp extract_guide_metadata(_products, nil), do: {nil, nil}

  defp extract_guide_metadata(products, ops_data_dir) do
    case Enum.find(products, &(&1["running"] == true and &1["data_dir"] == ops_data_dir)) do
      %{} = p -> {p["guide_topics"], p["api_modules"]}
      nil -> {nil, nil}
    end
  end

  defp extract_run_params(args) do
    case Map.fetch(args, "params") do
      :error -> {:ok, %{}}
      {:ok, params} when is_map(params) -> {:ok, params}
      {:ok, _invalid} -> {:error, ~s|invalid "params": expected object|}
    end
  end

  defp run_action("new", params, opts), do: run_new(params, opts)

  defp run_action("products", params, opts) do
    case check_allowed_keys(params, []) do
      :ok -> tool_ok(JSON.encode!(%{"products" => ControlClient.discover_products(opts)}))
      {:error, msg} -> tool_error(msg)
    end
  end

  defp run_action("status", params, opts) do
    case check_allowed_keys(params, @target_allowed_keys) do
      :ok -> with_target_opts(opts, params, &call_control("status", %{}, &1))
      {:error, msg} -> tool_error(msg)
    end
  end

  defp run_action("guide", params, opts) do
    with :ok <- check_allowed_keys(params, ["topic" | @target_allowed_keys]),
         {:ok, topic} <- extract_required_string(params, "topic") do
      with_target_opts(opts, params, &call_guide(topic, &1))
    else
      {:error, msg} -> tool_error(msg)
    end
  end

  defp run_action("reload", params, opts) do
    with :ok <- check_allowed_keys(params, ["scope" | @target_allowed_keys]),
         {:ok, action, reload_params} <- extract_reload_request(params) do
      with_target_opts(opts, params, &call_control(action, reload_params, &1))
    else
      {:error, msg} -> tool_error(msg)
    end
  end

  defp run_action("safe_mode", params, opts) do
    with :ok <- check_allowed_keys(params, ["mode", "action" | @target_allowed_keys]),
         {:ok, control_action} <- extract_safe_mode_action(params) do
      with_target_opts(opts, params, &call_control(control_action, %{}, &1))
    else
      {:error, msg} -> tool_error(msg)
    end
  end

  defp run_action("op", params, opts) do
    with :ok <- check_allowed_keys(params, ["op", "params" | @target_allowed_keys]),
         {:ok, op} <- extract_required_string(params, "op"),
         {:ok, op_params} <- extract_optional_map(params, "params") do
      with_target_opts(
        opts,
        params,
        &call_control("invoke", %{"op" => op, "params" => op_params}, &1)
      )
    else
      {:error, msg} -> tool_error(msg)
    end
  end

  defp run_action(action, _params, _opts) do
    tool_error(
      "unknown action #{inspect(action)}; expected one of: new, products, status, guide, reload, safe_mode, op"
    )
  end

  defp call_guide(topic, target_opts) do
    case ControlClient.call("guide", %{"topic" => topic}, target_opts) do
      {:ok, %{"content" => content}} -> tool_ok(content)
      {:ok, other} -> tool_ok(JSON.encode!(other))
      {:error, msg} -> tool_error(msg)
    end
  end

  defp extract_reload_request(params) do
    case Map.fetch(params, "scope") do
      :error ->
        {:ok, "reload", %{}}

      {:ok, "all"} ->
        {:ok, "reload", %{}}

      {:ok, scope} when scope in ["server", "ui"] ->
        {:ok, "reload_scoped", %{"scope" => scope}}

      {:ok, other} ->
        {:error, "invalid \"scope\" #{inspect(other)}; expected one of: all, server, ui"}
    end
  end

  defp extract_safe_mode_action(params) do
    case {Map.fetch(params, "mode"), Map.fetch(params, "action")} do
      {{:ok, _}, {:ok, _}} -> {:error, ~s|pass either "mode" or "action", not both|}
      {{:ok, "enter"}, :error} -> {:ok, "enter_safe_mode"}
      {{:ok, "exit"}, :error} -> {:ok, "restart_full"}
      {:error, {:ok, "enter"}} -> {:ok, "enter_safe_mode"}
      {:error, {:ok, "exit"}} -> {:ok, "restart_full"}
      _ -> {:error, ~s|missing or invalid "mode"; expected "enter" or "exit"|}
    end
  end

  defp run_new(params, opts) do
    with :ok <- check_allowed_keys(params, @new_allowed_keys),
         {:ok, name} <- extract_required_string(params, "name"),
         {:ok, gen_opts} <- build_new_opts(params, opts),
         {:ok, %{spec: spec, files: files}} <- Scaffold.generate(name, gen_opts) do
      tool_ok(
        JSON.encode!(%{
          "app" => spec.app,
          "module" => spec.module,
          "dir" => spec.dir,
          "platforms" => spec.platforms,
          "plugins" => spec.plugins,
          "custom_ui" => spec.custom_ui,
          "files_count" => length(files),
          "next_steps" => Scaffold.next_steps(spec, relative?: false)
        })
      )
    else
      {:error, msg} -> tool_error(msg)
    end
  end

  defp build_new_opts(params, opts) do
    with {:ok, dir} <- extract_optional_non_empty_string(params, "dir"),
         {:ok, platforms} <- extract_optional_string_or_list(params, "platforms"),
         {:ok, plugins} <- extract_optional_string_or_list(params, "plugins"),
         {:ok, intent} <- extract_optional_string(params, "intent"),
         {:ok, helyx_path} <- extract_optional_non_empty_string(params, "helyx_path"),
         {:ok, helyx_ref} <- extract_optional_non_empty_string(params, "helyx_ref"),
         {:ok, db} <- extract_optional_boolean(params, "db", true),
         {:ok, custom_ui} <- extract_optional_boolean(params, "custom_ui", false) do
      detected = Catalog.detect_provider(opts)
      model = if detected, do: detected.model, else: "fake/echo"

      {:ok,
       [
         dir: dir,
         platforms: platforms,
         plugins: plugins,
         intent: intent || "",
         helyx_path: helyx_path,
         helyx_ref: helyx_ref,
         db: db,
         custom_ui: custom_ui,
         model: model
       ]}
    end
  end

  defp fetch_live_ops(target_opts, explicit_target?, has_products?) do
    case ControlClient.resolve_target(target_opts) do
      {:ok, target} ->
        call_opts = Keyword.put(target_opts, :timeout_ms, 2_000)

        case ControlClient.call_target(target, "ops", %{}, call_opts) do
          {:ok, %{"ops" => ops}} when is_list(ops) ->
            {:ok, {target.app, target.data_dir, ops, nil}}

          {:ok, _other} ->
            {:ok, {target.app, target.data_dir, [], nil}}

          {:error, msg} ->
            {:ok, {target.app, target.data_dir, [], msg}}
        end

      {:error, msg} when explicit_target? ->
        {:error, msg}

      {:error, msg} when has_products? ->
        {:ok, {nil, nil, [], msg}}

      {:error, _reason} ->
        {:ok, {nil, nil, [], nil}}
    end
  end

  defp filter_items(items, nil, _fields), do: items
  defp filter_items(items, "", _fields), do: items

  defp filter_items(items, query, fields) do
    needle = String.downcase(query)

    Enum.filter(items, fn item ->
      Enum.any?(fields, fn field ->
        val = Map.get(item, field)
        is_binary(val) and String.contains?(String.downcase(val), needle)
      end)
    end)
  end

  defp call_control(action, params, opts) do
    case ControlClient.call(action, params, opts) do
      {:ok, result} -> tool_ok(JSON.encode!(result))
      {:error, msg} -> tool_error(msg)
    end
  end

  defp with_target_opts(opts, args, fun) do
    case resolve_call_target_opts(opts, args) do
      {:ok, target_opts} -> fun.(target_opts)
      {:error, msg} -> tool_error(msg)
    end
  end

  # An explicit target argument in a tool call replaces BOTH startup target options
  # so `--data-dir A` never silently overrides `{"product": "B"}`, and invalid
  # explicit values (e.g. `product: false`, `data_dir: ""`) are rejected instead of
  # falling back to the startup target.
  defp resolve_call_target_opts(opts, args) do
    case {Map.fetch(args, "product"), Map.fetch(args, "data_dir")} do
      {{:ok, _}, {:ok, _}} ->
        {:error, ~s|pass either "product" or "data_dir", not both|}

      {{:ok, product}, :error} when is_binary(product) and product != "" ->
        {:ok, opts |> Keyword.delete(:data_dir) |> Keyword.put(:product, product)}

      {{:ok, _invalid}, :error} ->
        {:error, ~s|invalid "product": expected non-empty string|}

      {:error, {:ok, data_dir}} when is_binary(data_dir) and data_dir != "" ->
        {:ok, opts |> Keyword.delete(:product) |> Keyword.put(:data_dir, data_dir)}

      {:error, {:ok, _invalid}} ->
        {:error, ~s|invalid "data_dir": expected non-empty string|}

      {:error, :error} ->
        {:ok, opts}
    end
  end

  defp check_allowed_keys(map, allowed) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      unknown -> {:error, "unknown parameter(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp extract_required_string(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} when is_binary(val) and val != "" -> {:ok, val}
      _ -> {:error, ~s|missing or invalid "#{key}": expected non-empty string|}
    end
  end

  defp extract_optional_string(map, key) do
    case Map.fetch(map, key) do
      :error -> {:ok, nil}
      {:ok, val} when is_binary(val) -> {:ok, val}
      {:ok, _invalid} -> {:error, ~s|invalid "#{key}": expected string|}
    end
  end

  defp extract_optional_non_empty_string(map, key) do
    case Map.fetch(map, key) do
      :error -> {:ok, nil}
      {:ok, val} when is_binary(val) and val != "" -> {:ok, val}
      {:ok, _invalid} -> {:error, ~s|invalid "#{key}": expected non-empty string|}
    end
  end

  defp extract_optional_string_or_list(map, key) do
    case Map.fetch(map, key) do
      :error ->
        {:ok, nil}

      {:ok, val} when is_binary(val) ->
        {:ok, val}

      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: {:ok, list},
          else: {:error, ~s|invalid "#{key}": expected string or array of strings|}

      {:ok, _invalid} ->
        {:error, ~s|invalid "#{key}": expected string or array of strings|}
    end
  end

  defp extract_optional_boolean(map, key, default) do
    case Map.fetch(map, key) do
      :error -> {:ok, default}
      {:ok, val} when is_boolean(val) -> {:ok, val}
      {:ok, _invalid} -> {:error, ~s|invalid "#{key}": expected boolean|}
    end
  end

  defp extract_optional_map(map, key) do
    case Map.fetch(map, key) do
      :error -> {:ok, %{}}
      {:ok, val} when is_map(val) -> {:ok, val}
      {:ok, _invalid} -> {:error, ~s|invalid "#{key}": expected object|}
    end
  end

  defp tool_ok(text),
    do: %{"content" => [%{"type" => "text", "text" => text}], "isError" => false}

  defp tool_error(text),
    do: %{"content" => [%{"type" => "text", "text" => text}], "isError" => true}

  defp ok_reply(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp error_reply(id, code, message) do
    %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
  end

  defp decode_json(raw) do
    {:ok, JSON.decode!(raw)}
  rescue
    _ -> :error
  end
end
