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
  @guide_topics ["extend", "ui_screens", "reload_and_safety"]
  @new_allowed_keys ~w(name dir platforms plugins intent helyx_path helyx_ref)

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

    [
      %{
        "name" => "new",
        "description" => "Scaffold a new standalone Helyx product repository.",
        "params" => %{
          "name" => "required string (snake_case OTP app name)",
          "dir" => "optional string (target directory, default ./<name>)",
          "platforms" => "optional string or array of server|desktop|mobile",
          "plugins" => "optional string or array of starter plugin ids",
          "intent" => "optional one-sentence app description",
          "helyx_ref" => "optional git ref (branch/tag/SHA) on yakshaverdev/helyx",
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
          "Read a version-matched Helyx guide from the running product before modifying product code.",
        "params" =>
          Map.put(target_doc, "topic", "required: extend | ui_screens | reload_and_safety")
      },
      %{
        "name" => "reload",
        "description" =>
          "Compile and atomically hot-reload Elixir product modules, plugins, children, and wire_extensions.",
        "params" => target_doc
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
    with {:ok, query} <- extract_optional_string(args, "query"),
         {:ok, target_opts} <- resolve_call_target_opts(opts, args) do
      products = ControlClient.discover_products(target_opts)
      product_ops = fetch_live_ops(args, target_opts, products)
      actions = filter_items(action_catalog(), query, ["name", "description"])
      filtered_ops = filter_items(product_ops, query, ["name", "access"])

      tool_ok(
        JSON.encode!(%{
          "actions" => actions,
          "products" => products,
          "product_ops" => filtered_ops
        })
      )
    else
      {:error, msg} -> tool_error(msg)
    end
  end

  defp call_tool("helyx_run", %{"action" => action} = args, opts) when is_binary(action) do
    case extract_run_params(args) do
      {:ok, params} -> run_action(action, params, opts)
      {:error, msg} -> tool_error(msg)
    end
  end

  defp call_tool("helyx_run", _args, _opts),
    do: tool_error(~s|missing required string argument "action"|)

  defp call_tool(name, _args, _opts), do: tool_error("unknown tool #{inspect(name)}")

  defp extract_run_params(args) do
    case Map.fetch(args, "params") do
      :error -> {:ok, %{}}
      {:ok, params} when is_map(params) -> {:ok, params}
      {:ok, _invalid} -> {:error, ~s|invalid "params": expected object|}
    end
  end

  defp run_action("new", params, opts), do: run_new(params, opts)

  defp run_action("products", _params, opts) do
    tool_ok(JSON.encode!(%{"products" => ControlClient.discover_products(opts)}))
  end

  defp run_action("status", params, opts) do
    with_target_opts(opts, params, &call_control("status", %{}, &1))
  end

  defp run_action("guide", %{"topic" => topic} = params, opts) when is_binary(topic) do
    with_target_opts(opts, params, fn target_opts ->
      case ControlClient.call("guide", %{"topic" => topic}, target_opts) do
        {:ok, %{"content" => content}} -> tool_ok(content)
        {:ok, other} -> tool_ok(JSON.encode!(other))
        {:error, msg} -> tool_error(msg)
      end
    end)
  end

  defp run_action("guide", _params, _opts) do
    tool_error(~s|missing required "topic" (#{Enum.join(@guide_topics, ", ")}) in params|)
  end

  defp run_action("reload", params, opts) do
    with_target_opts(opts, params, &call_control("reload", %{}, &1))
  end

  defp run_action("safe_mode", params, opts) do
    mode = Map.get(params, "mode") || Map.get(params, "action")

    case mode do
      "enter" -> with_target_opts(opts, params, &call_control("enter_safe_mode", %{}, &1))
      "exit" -> with_target_opts(opts, params, &call_control("restart_full", %{}, &1))
      _ -> tool_error(~s|missing or invalid "mode"; expected "enter" or "exit"|)
    end
  end

  defp run_action("op", params, opts) do
    with {:ok, op} <- extract_required_string(params, "op"),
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
          "files_count" => length(files),
          "next_steps" => [
            "cd #{spec.dir}",
            "mix deps.get",
            "mix test",
            "mix run --no-halt"
          ]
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
         {:ok, helyx_ref} <- extract_optional_non_empty_string(params, "helyx_ref") do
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
         model: model
       ]}
    end
  end

  defp fetch_live_ops(args, target_opts, products) do
    case resolve_ops_target(args, target_opts, products) do
      nil -> []
      call_opts -> read_ops_list(call_opts)
    end
  end

  defp resolve_ops_target(args, target_opts, products) do
    if explicit_target?(args, target_opts) do
      Keyword.put(target_opts, :timeout_ms, 2_000)
    else
      single_running_target(target_opts, products)
    end
  end

  defp explicit_target?(args, target_opts) do
    Map.has_key?(args, "product") or Map.has_key?(args, "data_dir") or
      Keyword.has_key?(target_opts, :product) or Keyword.has_key?(target_opts, :data_dir)
  end

  defp single_running_target(target_opts, products) do
    case Enum.filter(products, &(&1["running"] == true)) do
      [%{"data_dir" => dir}] ->
        target_opts |> Keyword.put(:data_dir, dir) |> Keyword.put(:timeout_ms, 2_000)

      _ ->
        nil
    end
  end

  defp read_ops_list(call_opts) do
    case ControlClient.call("ops", %{}, call_opts) do
      {:ok, %{"ops" => ops}} when is_list(ops) -> ops
      _ -> []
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
