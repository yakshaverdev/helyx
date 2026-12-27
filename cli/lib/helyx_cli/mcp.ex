defmodule HelyxCLI.MCP do
  @moduledoc """
  Thin stdio MCP (Model Context Protocol) server bridging external AI clients
  (Claude Code, Codex, Cursor, Claude Desktop) to a running Helyx product's
  loopback `POST /control` endpoint.

  Handles `initialize`, `ping`, and `tools/list` locally so the MCP handshake
  succeeds even before any Helyx product is running, and reads `server.json`
  fresh on every tool call so server restarts are transparent.
  """

  alias HelyxCLI.{Catalog, ControlClient}

  @default_protocol "2025-06-18"
  @supported_protocols ["2024-11-05", "2025-06-18", "2025-11-25"]
  @guide_topics ["extend", "ui_screens", "reload_and_safety"]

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

  defp extract_arguments(params) do
    case Map.fetch(params, "arguments") do
      :error -> {:ok, %{}}
      {:ok, args} when is_map(args) -> {:ok, args}
      {:ok, _invalid} -> :error
    end
  end

  @doc "Returns the static MCP tool catalog exposed by `helyx mcp`."
  @spec tool_definitions() :: [map()]
  def tool_definitions do
    target_props = %{
      "product" => %{
        "type" => "string",
        "description" => "Optional product app name (e.g. \"fieldnotes\")"
      },
      "data_dir" => %{
        "type" => "string",
        "description" => "Optional explicit product data directory path"
      }
    }

    [
      %{
        "name" => "helyx_products",
        "description" =>
          "Discover Helyx products on this machine and check which ones are currently running.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{},
          "additionalProperties" => false
        }
      },
      %{
        "name" => "helyx_status",
        "description" =>
          "Inspect a running Helyx product: mode (full/safe), active plugins, supervised children, source_dir, can_reload, versions, and last_error.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => target_props,
          "additionalProperties" => false
        }
      },
      %{
        "name" => "helyx_guide",
        "description" =>
          "Read a versioned Helyx guide from the running product before modifying product code.",
        "inputSchema" => %{
          "type" => "object",
          "properties" =>
            Map.put(target_props, "topic", %{
              "type" => "string",
              "enum" => @guide_topics,
              "description" => "Guide topic: extend, ui_screens, or reload_and_safety"
            }),
          "required" => ["topic"],
          "additionalProperties" => false
        }
      },
      %{
        "name" => "helyx_reload",
        "description" =>
          "Compile and atomically hot-reload Elixir product modules, plugins, and supervised children on the running Helyx product.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => target_props,
          "additionalProperties" => false
        }
      },
      %{
        "name" => "helyx_safe_mode",
        "description" =>
          "Enter safe mode (stops product plugins/children while keeping the server up) or exit safe mode (restarts full mode).",
        "inputSchema" => %{
          "type" => "object",
          "properties" =>
            Map.put(target_props, "action", %{
              "type" => "string",
              "enum" => ["enter", "exit"],
              "description" => "\"enter\" stops product code; \"exit\" restarts full mode"
            }),
          "required" => ["action"],
          "additionalProperties" => false
        }
      }
    ]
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

  defp call_tool("helyx_products", _args, opts) do
    products = ControlClient.discover_products(opts)
    tool_ok(JSON.encode!(%{"products" => products}))
  end

  defp call_tool("helyx_status", args, opts) do
    with_target_opts(opts, args, &call_control("status", %{}, &1))
  end

  defp call_tool("helyx_guide", %{"topic" => topic} = args, opts) when is_binary(topic) do
    with_target_opts(opts, args, fn target_opts ->
      case ControlClient.call("guide", %{"topic" => topic}, target_opts) do
        {:ok, %{"content" => content}} -> tool_ok(content)
        {:ok, other} -> tool_ok(JSON.encode!(other))
        {:error, msg} -> tool_error(msg)
      end
    end)
  end

  defp call_tool("helyx_guide", _args, _opts),
    do:
      tool_error(~s|missing required argument "topic" (extend, ui_screens, or reload_and_safety)|)

  defp call_tool("helyx_reload", args, opts) do
    with_target_opts(opts, args, &call_control("reload", %{}, &1))
  end

  defp call_tool("helyx_safe_mode", %{"action" => "enter"} = args, opts) do
    with_target_opts(opts, args, &call_control("enter_safe_mode", %{}, &1))
  end

  defp call_tool("helyx_safe_mode", %{"action" => "exit"} = args, opts) do
    with_target_opts(opts, args, &call_control("restart_full", %{}, &1))
  end

  defp call_tool("helyx_safe_mode", _args, _opts),
    do: tool_error(~s|missing or invalid "action"; expected "enter" or "exit"|)

  defp call_tool(name, _args, _opts), do: tool_error("unknown tool #{inspect(name)}")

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
