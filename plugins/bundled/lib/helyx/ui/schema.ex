defmodule Helyx.UI.Schema do
  @moduledoc """
  Strict bounded schema validator and normalizer for `Helyx.UI` trees,
  screen metadata, wire params, and typed `ui.action` outcomes.
  """

  alias Helyx.{Changes, UI}

  @catalog UI.catalog()
  @bounds @catalog["bounds"]
  @node_types MapSet.new(@catalog["node_types"])
  @display_block_types MapSet.new(@catalog["display_block_types"])
  @chart_kinds MapSet.new(@catalog["chart_kinds"])
  @field_types MapSet.new(@catalog["field_types"])
  @action_types MapSet.new(@catalog["action_types"])
  @tones MapSet.new(@catalog["tones"])
  @icons MapSet.new(@catalog["icons"])
  @workspaces MapSet.new(@catalog["workspaces"])

  @id_rule ~r/\A[a-zA-Z0-9][a-zA-Z0-9._:-]{0,63}\z/
  @op_rule ~r/\A[a-z][a-z0-9_]*(\.[a-z0-9_]+)+\z/
  @surface_entry_rule ~r/\Aclients\/web\/(?:[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\/)?index\.(?:tsx|ts|jsx|js)\z/
  @reserved_ids MapSet.new(~w(__proto__ prototype constructor))
  @reserved_surface_op_prefixes ~w(ui. product. changes. mobile. pair. hub. push. records. session. sessions.)
  @max_surface_ops 32
  @max_rev_bytes 128

  @max_depth @bounds["max_depth"]
  @max_nodes @bounds["max_nodes"]
  @max_render_bytes @bounds["max_render_bytes"]
  @max_params_bytes @bounds["max_params_bytes"]
  @max_params_keys @bounds["max_params_keys"]
  @max_params_depth @bounds["max_params_depth"]
  @max_surface_params_bytes 524_288
  @max_surface_params_keys 2_048
  @max_surface_params_depth 16
  @max_surface_params_list_items 2_048
  @max_topics @bounds["max_topics"]
  @max_list_items @bounds["max_list_items"]
  @max_table_columns @bounds["max_table_columns"]
  @max_table_rows @bounds["max_table_rows"]
  @max_chart_points @bounds["max_chart_points"]
  @max_form_fields @bounds["max_form_fields"]
  @max_actions @bounds["max_actions"]
  @max_request_id_bytes @bounds["max_request_id_bytes"]
  @max_title_bytes 256
  @max_badge_bytes 128
  @max_message_bytes 2_048
  @min_chart_height 120
  @max_chart_height 400
  @max_safe_int 9_007_199_254_740_991
  @max_chart_magnitude 1.0e15
  @max_cell_float 1.0e100

  @doc "Validates and normalizes a screen's `meta/0` map."
  @spec validate_meta(term()) :: {:ok, map()} | {:error, String.t()}
  def validate_meta(%_{}), do: {:error, "meta must be a plain map"}

  def validate_meta(meta) when is_map(meta) do
    norm = stringify_top_keys(meta)
    allowed = ~w(id title icon badge hidden topics default renderer entry ops chrome)

    with :ok <- check_allowed_keys(norm, allowed, "meta"),
         {:ok, id} <- validate_id(norm["id"], "meta.id"),
         {:ok, title} <- require_bounded_string(norm["title"], @max_title_bytes, "meta.title"),
         {:ok, icon} <- optional_icon(norm["icon"], "meta.icon"),
         {:ok, badge} <- optional_badge(norm["badge"], "meta.badge"),
         {:ok, hidden} <- optional_bool(norm["hidden"], false, "meta.hidden"),
         {:ok, default?} <- optional_bool(norm["default"], false, "meta.default"),
         {:ok, topics} <- optional_topics(norm["topics"], "meta.topics"),
         {:ok, renderer} <- optional_renderer(norm["renderer"], "meta.renderer"),
         {:ok, chrome} <- optional_chrome(norm["chrome"], "meta.chrome"),
         {:ok, entry} <- optional_surface_entry(norm["entry"], renderer, "meta.entry"),
         {:ok, ops} <- optional_surface_ops(norm["ops"], renderer, "meta.ops") do
      result =
        %{"id" => id, "title" => title, "hidden" => hidden, "topics" => topics}
        |> maybe_put("icon", icon)
        |> maybe_put("badge", badge)
        |> maybe_put("default", if(default?, do: true, else: nil))
        |> maybe_put("renderer", if(renderer == "web", do: "web", else: nil))
        |> maybe_put("entry", entry)
        |> maybe_put("ops", if(renderer == "web", do: ops, else: nil))
        |> maybe_put("chrome", if(chrome != "default", do: chrome, else: nil))

      {:ok, result}
    end
  end

  def validate_meta(_other), do: {:error, "meta must be a map"}

  @doc "Returns true when `op` is a valid product/data wire op permitted in a Web Surface allowlist."
  @spec allowed_surface_op?(term()) :: boolean()
  def allowed_surface_op?(op) when is_binary(op) and byte_size(op) <= 128 do
    Regex.match?(@op_rule, op) and
      not Enum.any?(@reserved_surface_op_prefixes, &String.starts_with?(op, &1)) and
      not Helyx.Transport.WebSocket.Ops.reserved?(op)
  end

  def allowed_surface_op?(_other), do: false

  @doc "Casts a Web Surface target wire op name."
  @spec cast_op(term()) :: {:ok, String.t()} | :error
  def cast_op(op) when is_binary(op) and byte_size(op) in 1..128 do
    if String.valid?(op) and not String.match?(op, ~r/[\x00-\x1f\x7f]/),
      do: {:ok, op},
      else: :error
  end

  def cast_op(_other), do: :error

  @doc "Casts an optional Web Surface revision (`have`) string."
  @spec cast_rev(term()) :: {:ok, String.t()} | :error
  def cast_rev(rev) when is_binary(rev) and byte_size(rev) in 1..@max_rev_bytes do
    if String.valid?(rev) and not String.match?(rev, ~r/[\x00-\x1f\x7f]/),
      do: {:ok, rev},
      else: :error
  end

  def cast_rev(_other), do: :error

  defp optional_renderer(nil, _path), do: {:ok, "declarative"}

  defp optional_renderer(val, path) when is_atom(val),
    do: optional_renderer(Atom.to_string(val), path)

  defp optional_renderer(val, _path) when val in ["declarative", "web"], do: {:ok, val}

  defp optional_renderer(other, path),
    do: {:error, "#{path} must be :declarative or :web, got #{inspect(other)}"}

  defp optional_chrome(nil, _path), do: {:ok, "default"}

  defp optional_chrome(val, path) when is_atom(val),
    do: optional_chrome(Atom.to_string(val), path)

  defp optional_chrome(val, _path) when val in ["default", "minimal", "none"], do: {:ok, val}

  defp optional_chrome(other, path),
    do: {:error, "#{path} must be :default, :minimal, or :none, got #{inspect(other)}"}

  defp optional_surface_entry(nil, _renderer, _path), do: {:ok, nil}

  defp optional_surface_entry(_entry, "declarative", path),
    do: {:error, "#{path} is only valid when renderer is :web"}

  defp optional_surface_entry(entry, "web", path) when is_binary(entry) do
    if Regex.match?(@surface_entry_rule, entry),
      do: {:ok, entry},
      else:
        {:error,
         "#{path} must match clients/web/[<name>/]index.{tsx,ts,jsx,js}, got #{inspect(entry)}"}
  end

  defp optional_surface_entry(_other, "web", path), do: {:error, "#{path} must be a string"}

  defp optional_surface_ops(nil, _renderer, _path), do: {:ok, []}

  defp optional_surface_ops([], "declarative", _path), do: {:ok, []}

  defp optional_surface_ops(_ops, "declarative", path),
    do: {:error, "#{path} is only valid when renderer is :web"}

  defp optional_surface_ops(ops, "web", path) when is_list(ops) do
    cond do
      length(ops) > @max_surface_ops ->
        {:error, "#{path} exceeds maximum of #{@max_surface_ops} ops"}

      Enum.all?(ops, &allowed_surface_op?/1) ->
        {:ok, Enum.uniq(ops)}

      true ->
        bad = Enum.find(ops, &(not allowed_surface_op?(&1)))
        {:error, "#{path} contains disallowed or invalid surface op #{inspect(bad)}"}
    end
  end

  defp optional_surface_ops(_other, "web", path),
    do: {:error, "#{path} must be a list of strings"}

  @doc "Validates workspace option (`:canvas` | `:threads` | string)."
  @spec validate_workspace(term()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_workspace(ws) when is_atom(ws) and not is_nil(ws),
    do: validate_workspace(Atom.to_string(ws))

  def validate_workspace(ws) when is_binary(ws) do
    if MapSet.member?(@workspaces, ws),
      do: {:ok, ws},
      else: {:error, "invalid workspace #{inspect(ws)}"}
  end

  def validate_workspace(_other), do: {:error, "invalid workspace"}

  @doc "Validates a declarative root `screen` tree and enforces node, depth, and byte limits."
  @spec validate_tree(term()) :: {:ok, map()} | {:error, atom(), String.t()}
  def validate_tree(%{"type" => "screen"} = tree) do
    case validate_node(tree, 0, 0, "root") do
      {:ok, clean, _count} ->
        case safe_json_size(clean) do
          {:ok, size} when size <= @max_render_bytes ->
            {:ok, clean}

          {:ok, size} ->
            {:error, :payload_too_large,
             "rendered tree is #{size} bytes (limit #{@max_render_bytes})"}

          {:error, reason} ->
            {:error, :invalid_ui, "rendered tree is not JSON-encodable: #{reason}"}
        end

      {:error, reason} ->
        {:error, :invalid_ui, reason}
    end
  end

  def validate_tree(_other) do
    {:error, :invalid_ui, "root node must be a map with \"type\" => \"screen\""}
  end

  @doc "Validates a display-only block for embedding inside a chat `Helyx.UIBlock`."
  @spec validate_chat_block(term()) :: {:ok, map()} | {:error, String.t()}
  def validate_chat_block(%{"type" => type} = block) when is_binary(type) do
    if MapSet.member?(@display_block_types, type) do
      with {:ok, clean, _count} <- validate_node(block, 0, 0, "block"),
           :ok <- check_display_only(clean, "block"),
           {:ok, size} <- safe_json_size(clean),
           :ok <- check_chat_block_size(size) do
        {:ok, clean}
      end
    else
      {:error, "block type #{inspect(type)} is not allowed in display-only chat UI blocks"}
    end
  end

  def validate_chat_block(_other) do
    {:error, "chat block must be a map with a string \"type\""}
  end

  defp check_chat_block_size(size) when size <= @max_render_bytes, do: :ok

  defp check_chat_block_size(size) do
    {:error, "chat block is #{size} bytes (limit #{@max_render_bytes})"}
  end

  defp check_display_only(%{"type" => type} = node, path) do
    cond do
      not MapSet.member?(@display_block_types, type) ->
        {:error, "interactive node #{inspect(type)} is not allowed in chat blocks at #{path}"}

      Map.has_key?(node, "actions") ->
        {:error, "actions are not allowed in display-only chat blocks at #{path}"}

      Map.has_key?(node, "detail_screen") ->
        {:error, "detail_screen is not allowed in display-only chat blocks at #{path}"}

      type == "section" ->
        check_display_children(node["children"], "#{path}.children")

      type == "table" ->
        check_display_table_rows(node["rows"], "#{path}.rows")

      true ->
        :ok
    end
  end

  defp check_display_children(children, path) do
    children
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {child, idx}, :ok ->
      case check_display_only(child, "#{path}[#{idx}]") do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp check_display_table_rows(rows, path) do
    rows
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {row, idx}, :ok ->
      cond do
        Map.has_key?(row, "actions") ->
          {:halt,
           {:error, "row actions are not allowed in display-only chat blocks at #{path}[#{idx}]"}}

        Map.has_key?(row, "params") ->
          {:halt,
           {:error, "row params are not allowed in display-only chat blocks at #{path}[#{idx}]"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  @doc "Casts a wire identifier (`screen` or `action`) using the schema identifier rules."
  @spec cast_id(term()) :: {:ok, String.t()} | :error
  def cast_id(id) do
    case validate_id(id, "id") do
      {:ok, valid} -> {:ok, valid}
      {:error, _} -> :error
    end
  end

  @doc "Casts wire params map with strict key, depth, JSON-value, and byte limits."
  @spec cast_params(term()) :: {:ok, map()} | :error
  def cast_params(params) when is_map(params) do
    cast_json_params(params, %{
      max_keys: @max_params_keys,
      max_depth: @max_params_depth,
      max_list: @max_list_items,
      max_bytes: @max_params_bytes
    })
  end

  def cast_params(_other), do: :error

  @doc "Casts `ui.surface_invoke` params with Web Surface limits (512 KiB, 2,048 keys/items, depth 16)."
  @spec cast_surface_params(term()) :: {:ok, map()} | :error
  def cast_surface_params(params) when is_map(params) do
    cast_json_params(params, %{
      max_keys: @max_surface_params_keys,
      max_depth: @max_surface_params_depth,
      max_list: @max_surface_params_list_items,
      max_bytes: @max_surface_params_bytes
    })
  end

  def cast_surface_params(_other), do: :error

  defp cast_json_params(params, limits) do
    with {:ok, _count} <- check_json_map(params, 0, 0, limits),
         {:ok, size} <- safe_json_size(params),
         true <- size <= limits.max_bytes do
      {:ok, params}
    else
      _ -> :error
    end
  end

  @doc "Casts optional `request_id` string for idempotent `ui.action` calls."
  @spec cast_request_id(term()) :: {:ok, String.t()} | :error
  def cast_request_id(id)
      when is_binary(id) and byte_size(id) > 0 and byte_size(id) <= @max_request_id_bytes do
    if String.valid?(id) and not String.match?(id, ~r/[\x00-\x1f\x7f]/),
      do: {:ok, id},
      else: :error
  end

  def cast_request_id(_other), do: :error

  @doc "Validates a `Screen.handle_action/3` outcome into a wire reply."
  @spec validate_action_outcome(term()) :: {:ok, map()} | {:error, String.t(), String.t()}
  def validate_action_outcome(:ok), do: {:ok, %{"status" => "ok"}}

  def validate_action_outcome({:ok, %_{}}),
    do: {:error, "invalid_outcome", "outcome must be a plain map"}

  def validate_action_outcome({:ok, map}) when is_map(map) do
    norm = stringify_top_keys(map)
    allowed = ~w(toast navigate close_sheet refresh data)

    with :ok <- check_allowed_keys(norm, allowed, "action outcome"),
         {:ok, toast} <-
           optional_bounded_string(norm["toast"], @max_message_bytes, "outcome.toast"),
         {:ok, navigate} <- optional_navigate(norm["navigate"], "outcome.navigate"),
         {:ok, close_sheet} <- optional_bool_nil(norm["close_sheet"], "outcome.close_sheet"),
         {:ok, refresh} <- optional_bool_nil(norm["refresh"], "outcome.refresh"),
         {:ok, data} <- optional_json_map(norm["data"], "outcome.data") do
      reply =
        %{"status" => "ok"}
        |> maybe_put("toast", toast)
        |> maybe_put("navigate", navigate)
        |> maybe_put("close_sheet", close_sheet)
        |> maybe_put("refresh", refresh)
        |> maybe_put("data", data)

      {:ok, reply}
    else
      {:error, msg} -> {:error, "invalid_outcome", msg}
    end
  end

  def validate_action_outcome({:invalid, %_{}}),
    do: {:error, "invalid_outcome", "invalid errors must be a plain map"}

  def validate_action_outcome({:invalid, errors}) when is_map(errors) do
    validate_action_outcome({:invalid, nil, errors})
  end

  def validate_action_outcome({:invalid, _message, %_{}}),
    do: {:error, "invalid_outcome", "invalid errors must be a plain map"}

  def validate_action_outcome({:invalid, message, errors}) when is_map(errors) do
    with {:ok, msg} <- optional_bounded_string(message, @max_message_bytes, "outcome.message"),
         {:ok, field_errors} <- validate_field_errors(errors) do
      reply =
        %{"status" => "invalid", "errors" => field_errors}
        |> maybe_put("message", msg)

      {:ok, reply}
    else
      {:error, err} -> {:error, "invalid_outcome", err}
    end
  end

  def validate_action_outcome({:conflict, message}) when is_binary(message) do
    case require_bounded_string(message, @max_message_bytes, "conflict.message") do
      {:ok, msg} -> {:ok, %{"status" => "conflict", "message" => msg}}
      {:error, err} -> {:error, "invalid_outcome", err}
    end
  end

  def validate_action_outcome({:conflict, %_{}}),
    do: {:error, "invalid_outcome", "conflict outcome must be a plain map"}

  def validate_action_outcome({:conflict, map}) when is_map(map) do
    norm = stringify_top_keys(map)

    with :ok <- check_allowed_keys(norm, ~w(message errors), "conflict outcome"),
         {:ok, msg} <-
           require_bounded_string(norm["message"], @max_message_bytes, "conflict.message"),
         {:ok, errors} <- optional_field_errors(norm["errors"]) do
      reply =
        %{"status" => "conflict", "message" => msg}
        |> maybe_put("errors", errors)

      {:ok, reply}
    else
      {:error, err} -> {:error, "invalid_outcome", err}
    end
  end

  def validate_action_outcome({:error, message}) when is_binary(message) do
    case require_bounded_string(message, @max_message_bytes, "error.message") do
      {:ok, msg} -> {:error, "action_failed", msg}
      {:error, err} -> {:error, "invalid_outcome", err}
    end
  end

  def validate_action_outcome(_other) do
    {:error, "invalid_outcome", "handle_action/3 returned an invalid outcome"}
  end

  @doc "Returns true iff `url` is a safe external URL (`https:`, `http:`, or `mailto:`)."
  @spec safe_external_url?(term()) :: boolean()
  def safe_external_url?(url) when is_binary(url) do
    byte_size(url) <= @max_message_bytes and
      String.valid?(url) and
      not String.match?(url, ~r/[\x00-\x1f\x7f]/) and
      valid_external_uri?(String.trim(url))
  end

  def safe_external_url?(_other), do: false

  defp valid_external_uri?(""), do: false

  defp valid_external_uri?(trimmed) do
    if String.match?(trimmed, ~r/\s/) do
      false
    else
      case URI.new(trimmed) do
        {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] ->
          is_binary(host) and byte_size(host) > 0

        {:ok, %URI{scheme: "mailto", path: path}} ->
          is_binary(path) and String.contains?(path, "@") and byte_size(path) >= 3

        _ ->
          false
      end
    end
  end

  # --- Node validation ---

  defp validate_node(_node, depth, _count, path) when depth > @max_depth do
    {:error, "maximum tree depth (#{@max_depth}) exceeded at #{path}"}
  end

  defp validate_node(_node, _depth, count, path) when count >= @max_nodes do
    {:error, "maximum node count (#{@max_nodes}) exceeded at #{path}"}
  end

  defp validate_node(%{"type" => type} = node, depth, count, path) when is_binary(type) do
    if MapSet.member?(@node_types, type) do
      validate_typed_node(type, node, depth, count + 1, path)
    else
      {:error, "unknown node type #{inspect(type)} at #{path}"}
    end
  end

  defp validate_node(_other, _depth, _count, path) do
    {:error, "node at #{path} must be a map with a string \"type\""}
  end

  defp validate_typed_node("screen", node, depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id title subtitle actions children), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, title} <- require_non_empty_string(node["title"], "#{path}.title"),
         {:ok, subtitle} <- optional_string(node["subtitle"], "#{path}.subtitle"),
         {:ok, actions, count} <-
           optional_actions(node["actions"], depth + 1, count, "#{path}.actions"),
         {:ok, children, count} <-
           validate_children(node["children"], depth + 1, count, "#{path}.children") do
      clean =
        %{"type" => "screen", "title" => title, "children" => children}
        |> maybe_put("id", id)
        |> maybe_put("subtitle", subtitle)
        |> maybe_put("actions", actions)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("section", node, depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id title subtitle actions children), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, title} <- require_non_empty_string(node["title"], "#{path}.title"),
         {:ok, subtitle} <- optional_string(node["subtitle"], "#{path}.subtitle"),
         {:ok, actions, count} <-
           optional_actions(node["actions"], depth + 1, count, "#{path}.actions"),
         {:ok, children, count} <-
           validate_children(node["children"], depth + 1, count, "#{path}.children") do
      clean =
        %{"type" => "section", "title" => title, "children" => children}
        |> maybe_put("id", id)
        |> maybe_put("subtitle", subtitle)
        |> maybe_put("actions", actions)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("list", node, depth, count, path) do
    allowed =
      ~w(type id items searchable search_query search_param detail_screen next empty_title empty_body actions)

    with :ok <- check_allowed_keys(node, allowed, path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, items, count} <-
           validate_list_items(node["items"], depth + 1, count, "#{path}.items"),
         {:ok, searchable} <- optional_bool_nil(node["searchable"], "#{path}.searchable"),
         {:ok, search_query} <- optional_string(node["search_query"], "#{path}.search_query"),
         {:ok, search_param} <- optional_id(node["search_param"], "#{path}.search_param"),
         {:ok, detail_screen} <- optional_id(node["detail_screen"], "#{path}.detail_screen"),
         {:ok, next_cursor} <- optional_string(node["next"], "#{path}.next"),
         {:ok, empty_title} <- optional_string(node["empty_title"], "#{path}.empty_title"),
         {:ok, empty_body} <- optional_string(node["empty_body"], "#{path}.empty_body"),
         {:ok, actions, count} <-
           optional_actions(node["actions"], depth + 1, count, "#{path}.actions") do
      clean =
        %{"type" => "list", "items" => items}
        |> maybe_put("id", id)
        |> maybe_put("searchable", searchable)
        |> maybe_put("search_query", search_query)
        |> maybe_put("search_param", search_param)
        |> maybe_put("detail_screen", detail_screen)
        |> maybe_put("next", next_cursor)
        |> maybe_put("empty_title", empty_title)
        |> maybe_put("empty_body", empty_body)
        |> maybe_put("actions", actions)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("table", node, depth, count, path) do
    allowed = ~w(type id title columns rows detail_screen empty_title empty_body actions)

    with :ok <- check_allowed_keys(node, allowed, path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, title} <- optional_string(node["title"], "#{path}.title"),
         {:ok, columns, col_keys} <- validate_table_columns(node["columns"], "#{path}.columns"),
         {:ok, rows, count} <-
           validate_table_rows(node["rows"], col_keys, depth + 1, count, "#{path}.rows"),
         {:ok, detail_screen} <- optional_id(node["detail_screen"], "#{path}.detail_screen"),
         {:ok, empty_title} <- optional_string(node["empty_title"], "#{path}.empty_title"),
         {:ok, empty_body} <- optional_string(node["empty_body"], "#{path}.empty_body"),
         {:ok, actions, count} <-
           optional_actions(node["actions"], depth + 1, count, "#{path}.actions") do
      clean =
        %{"type" => "table", "columns" => columns, "rows" => rows}
        |> maybe_put("id", id)
        |> maybe_put("title", title)
        |> maybe_put("detail_screen", detail_screen)
        |> maybe_put("empty_title", empty_title)
        |> maybe_put("empty_body", empty_body)
        |> maybe_put("actions", actions)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("chart", node, _depth, count, path) do
    allowed = ~w(type id title subtitle kind points unit height)

    with :ok <- check_allowed_keys(node, allowed, path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, title} <- optional_string(node["title"], "#{path}.title"),
         {:ok, subtitle} <- optional_string(node["subtitle"], "#{path}.subtitle"),
         {:ok, kind} <- validate_chart_kind(node["kind"], "#{path}.kind"),
         {:ok, points} <- validate_chart_points(node["points"], "#{path}.points"),
         {:ok, unit} <- optional_bounded_string(node["unit"], 32, "#{path}.unit"),
         {:ok, height} <- optional_chart_height(node["height"], "#{path}.height") do
      clean =
        %{"type" => "chart", "kind" => kind, "points" => points}
        |> maybe_put("id", id)
        |> maybe_put("title", title)
        |> maybe_put("subtitle", subtitle)
        |> maybe_put("unit", unit)
        |> maybe_put("height", height)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("badge", node, _depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id label tone icon), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, label} <- require_bounded_string(node["label"], @max_badge_bytes, "#{path}.label"),
         {:ok, tone} <- optional_tone(node["tone"], "#{path}.tone"),
         {:ok, icon} <- optional_icon(node["icon"], "#{path}.icon") do
      clean =
        %{"type" => "badge", "label" => label}
        |> maybe_put("id", id)
        |> maybe_put("tone", tone)
        |> maybe_put("icon", icon)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("progress", node, _depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id label value max detail tone), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, label} <- optional_string(node["label"], "#{path}.label"),
         {:ok, value} <- require_non_negative_number(node["value"], "#{path}.value"),
         {:ok, max_val} <- optional_positive_number(node["max"], "#{path}.max"),
         {:ok, detail} <- optional_string(node["detail"], "#{path}.detail"),
         {:ok, tone} <- optional_tone(node["tone"], "#{path}.tone") do
      clean =
        %{"type" => "progress", "value" => value}
        |> maybe_put("id", id)
        |> maybe_put("label", label)
        |> maybe_put("max", max_val)
        |> maybe_put("detail", detail)
        |> maybe_put("tone", tone)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("form", node, _depth, count, path) do
    allowed = ~w(type id screen action title submit_label cancel_label params fields values tone)

    with :ok <- check_allowed_keys(node, allowed, path),
         {:ok, id} <- validate_id(node["id"], "#{path}.id"),
         {:ok, screen_id} <- optional_id(node["screen"], "#{path}.screen"),
         {:ok, action_name} <- validate_id(node["action"], "#{path}.action"),
         {:ok, title} <- optional_string(node["title"], "#{path}.title"),
         {:ok, submit_label} <- optional_string(node["submit_label"], "#{path}.submit_label"),
         {:ok, cancel_label} <- optional_string(node["cancel_label"], "#{path}.cancel_label"),
         {:ok, params} <- optional_json_map(node["params"], "#{path}.params"),
         {:ok, tone} <- optional_tone(node["tone"], "#{path}.tone"),
         {:ok, fields} <- validate_fields(node["fields"], "#{path}.fields"),
         :ok <- check_form_submission_keys(params, fields, path),
         {:ok, values} <- optional_form_values(node["values"], fields, "#{path}.values") do
      clean =
        %{"type" => "form", "id" => id, "action" => action_name, "fields" => fields}
        |> maybe_put("screen", screen_id)
        |> maybe_put("title", title)
        |> maybe_put("submit_label", submit_label)
        |> maybe_put("cancel_label", cancel_label)
        |> maybe_put("params", params)
        |> maybe_put("values", values)
        |> maybe_put("tone", tone)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("stat", node, _depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id label value delta tone icon), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, label} <- require_non_empty_string(node["label"], "#{path}.label"),
         {:ok, value} <- require_string(node["value"], "#{path}.value"),
         {:ok, delta} <- optional_string(node["delta"], "#{path}.delta"),
         {:ok, tone} <- optional_tone(node["tone"], "#{path}.tone"),
         {:ok, icon} <- optional_icon(node["icon"], "#{path}.icon") do
      clean =
        %{"type" => "stat", "label" => label, "value" => value}
        |> maybe_put("id", id)
        |> maybe_put("delta", delta)
        |> maybe_put("tone", tone)
        |> maybe_put("icon", icon)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("key_value", node, _depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id title items), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, title} <- optional_string(node["title"], "#{path}.title"),
         {:ok, items} <- validate_kv_items(node["items"], "#{path}.items") do
      clean =
        %{"type" => "key_value", "items" => items}
        |> maybe_put("id", id)
        |> maybe_put("title", title)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("markdown", node, _depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id text), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, text} <- require_string(node["text"], "#{path}.text") do
      clean = %{"type" => "markdown", "text" => text} |> maybe_put("id", id)
      {:ok, clean, count}
    end
  end

  defp validate_typed_node("callout", node, depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id title body tone actions), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, title} <- require_non_empty_string(node["title"], "#{path}.title"),
         {:ok, body} <- require_string(node["body"], "#{path}.body"),
         {:ok, tone} <- optional_tone(node["tone"], "#{path}.tone"),
         {:ok, actions, count} <-
           optional_actions(node["actions"], depth + 1, count, "#{path}.actions") do
      clean =
        %{"type" => "callout", "title" => title, "body" => body}
        |> maybe_put("id", id)
        |> maybe_put("tone", tone)
        |> maybe_put("actions", actions)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("empty", node, depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id title body icon actions), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, title} <- require_non_empty_string(node["title"], "#{path}.title"),
         {:ok, body} <- optional_string(node["body"], "#{path}.body"),
         {:ok, icon} <- optional_icon(node["icon"], "#{path}.icon"),
         {:ok, actions, count} <-
           optional_actions(node["actions"], depth + 1, count, "#{path}.actions") do
      clean =
        %{"type" => "empty", "title" => title}
        |> maybe_put("id", id)
        |> maybe_put("body", body)
        |> maybe_put("icon", icon)
        |> maybe_put("actions", actions)

      {:ok, clean, count}
    end
  end

  defp validate_typed_node("widget", node, depth, count, path) do
    with :ok <- check_allowed_keys(node, ~w(type id name props fallback), path),
         {:ok, id} <- optional_id(node["id"], "#{path}.id"),
         {:ok, name} <- validate_id(node["name"], "#{path}.name"),
         {:ok, props} <- optional_json_map(node["props"], "#{path}.props"),
         {:ok, fallback, count} <-
           optional_fallback_node(node["fallback"], depth + 1, count, "#{path}.fallback") do
      clean =
        %{"type" => "widget", "name" => name}
        |> maybe_put("id", id)
        |> maybe_put("props", props)
        |> maybe_put("fallback", fallback)

      {:ok, clean, count}
    end
  end

  defp optional_fallback_node(nil, _depth, count, _path), do: {:ok, nil, count}

  defp optional_fallback_node(%{"type" => "screen"}, _depth, _count, path),
    do: {:error, "#{path} cannot be a screen node"}

  defp optional_fallback_node(fallback, depth, count, path) when is_map(fallback) do
    validate_node(fallback, depth, count, path)
  end

  defp optional_fallback_node(_other, _depth, _count, path),
    do: {:error, "#{path} must be a UI node map"}

  defp validate_children(children, depth, count, path) when is_list(children) do
    children
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], MapSet.new(), count}, &step_child(&1, &2, depth, path))
    |> unwrap_seen_with_count()
  end

  defp validate_children(_other, _depth, _count, path),
    do: {:error, "#{path} must be a list of nodes"}

  defp step_child({%{"type" => "screen"}, idx}, _state, _depth, path) do
    {:halt, {:error, "nested \"screen\" node is not allowed at #{path}[#{idx}]"}}
  end

  defp step_child({child, idx}, {:ok, acc, seen, cur_count}, depth, path) do
    case validate_node(child, depth, cur_count, "#{path}[#{idx}]") do
      {:ok, clean, next_count} ->
        case check_unique_node_id(clean["id"], seen, "#{path}[#{idx}]") do
          {:ok, next_seen} -> {:cont, {:ok, [clean | acc], next_seen, next_count}}
          {:error, _} = err -> {:halt, err}
        end

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp check_unique_node_id(nil, seen, _path), do: {:ok, seen}

  defp check_unique_node_id(id, seen, path) do
    if MapSet.member?(seen, id) do
      {:error, "duplicate sibling node id #{inspect(id)} at #{path}"}
    else
      {:ok, MapSet.put(seen, id)}
    end
  end

  defp reverse_with_count({:ok, acc, count}), do: {:ok, Enum.reverse(acc), count}
  defp reverse_with_count(err), do: err

  # --- Table columns & rows ---

  defp validate_table_columns(cols, path) when is_list(cols) and cols != [] do
    if length(cols) > @max_table_columns do
      {:error, "#{path} exceeds maximum of #{@max_table_columns} columns"}
    else
      cols
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, [], MapSet.new()}, &step_table_column(&1, &2, path))
      |> unwrap_columns()
    end
  end

  defp validate_table_columns([], path), do: {:error, "#{path} must have at least one column"}
  defp validate_table_columns(_other, path), do: {:error, "#{path} must be a non-empty list"}

  defp step_table_column({col, idx}, {:ok, acc, seen}, path) do
    case validate_table_column(col, "#{path}[#{idx}]", seen) do
      {:ok, clean, next_seen} -> {:cont, {:ok, [clean | acc], next_seen}}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp unwrap_columns({:ok, acc, seen}), do: {:ok, Enum.reverse(acc), seen}
  defp unwrap_columns(err), do: err

  defp validate_table_column(col, path, seen) when is_map(col) do
    with :ok <- check_allowed_keys(col, ~w(key label align mono sortable), path),
         {:ok, key} <- validate_id(col["key"], "#{path}.key"),
         :ok <- check_unique(seen, key, "#{path}.key"),
         {:ok, label} <- require_non_empty_string(col["label"], "#{path}.label"),
         {:ok, align} <- optional_align(col["align"], "#{path}.align"),
         {:ok, mono} <- optional_bool_nil(col["mono"], "#{path}.mono"),
         {:ok, sortable} <- optional_bool_nil(col["sortable"], "#{path}.sortable") do
      clean =
        %{"key" => key, "label" => label}
        |> maybe_put("align", align)
        |> maybe_put("mono", mono)
        |> maybe_put("sortable", sortable)

      {:ok, clean, MapSet.put(seen, key)}
    end
  end

  defp validate_table_column(_other, path, _seen), do: {:error, "#{path} must be a map"}

  defp optional_align(nil, _path), do: {:ok, nil}
  defp optional_align(a, _path) when a in ["left", "right"], do: {:ok, a}
  defp optional_align(a, path), do: {:error, "invalid align #{inspect(a)} at #{path}"}

  defp validate_table_rows(rows, col_keys, depth, count, path) when is_list(rows) do
    if length(rows) > @max_table_rows do
      {:error, "#{path} exceeds maximum of #{@max_table_rows} rows"}
    else
      rows
      |> Enum.with_index()
      |> Enum.reduce_while(
        {:ok, [], MapSet.new(), count},
        &step_table_row(&1, &2, col_keys, depth, path)
      )
      |> unwrap_seen_with_count()
    end
  end

  defp validate_table_rows(_other, _col_keys, _depth, _count, path),
    do: {:error, "#{path} must be a list"}

  defp step_table_row({row, idx}, {:ok, acc, seen, cur_count}, col_keys, depth, path) do
    case validate_table_row(row, col_keys, depth, cur_count, "#{path}[#{idx}]", seen) do
      {:ok, clean, next_seen, next_count} ->
        {:cont, {:ok, [clean | acc], next_seen, next_count}}

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp validate_table_row(row, col_keys, depth, count, path, seen) when is_map(row) do
    with :ok <- check_allowed_keys(row, ~w(id cells tone params actions), path),
         {:ok, id} <- validate_id(row["id"], "#{path}.id"),
         :ok <- check_unique(seen, id, "#{path}.id"),
         {:ok, cells} <- validate_table_cells(row["cells"], col_keys, "#{path}.cells"),
         {:ok, tone} <- optional_tone(row["tone"], "#{path}.tone"),
         {:ok, params} <- optional_screen_params(row["params"], "#{path}.params"),
         {:ok, actions, next_count} <-
           optional_actions(row["actions"], depth + 1, count, "#{path}.actions") do
      clean =
        %{"id" => id, "cells" => cells}
        |> maybe_put("tone", tone)
        |> maybe_put("params", params)
        |> maybe_put("actions", actions)

      {:ok, clean, MapSet.put(seen, id), next_count}
    end
  end

  defp validate_table_row(_other, _col_keys, _depth, _count, path, _seen),
    do: {:error, "#{path} must be a map"}

  defp validate_table_cells(cells, col_keys, path) when is_map(cells) and not is_struct(cells) do
    if Enum.all?(cells, &valid_table_cell?(&1, col_keys)) do
      {:ok, cells}
    else
      {:error, "#{path} must map declared column keys to primitive cell values"}
    end
  end

  defp validate_table_cells(_other, _col_keys, path), do: {:error, "#{path} must be a map"}

  defp valid_table_cell?({k, v}, col_keys) do
    is_binary(k) and MapSet.member?(col_keys, k) and valid_cell_value?(v)
  end

  defp valid_cell_value?(v) when is_binary(v), do: String.valid?(v)
  defp valid_cell_value?(v) when is_integer(v), do: abs(v) <= @max_safe_int
  defp valid_cell_value?(v) when is_float(v), do: abs(v) <= @max_cell_float
  defp valid_cell_value?(v) when is_boolean(v) or is_nil(v), do: true
  defp valid_cell_value?(_other), do: false

  # --- Chart & progress helpers ---

  defp validate_chart_kind(kind, path) when is_binary(kind) do
    if MapSet.member?(@chart_kinds, kind),
      do: {:ok, kind},
      else: {:error, "unknown chart kind #{inspect(kind)} at #{path}"}
  end

  defp validate_chart_kind(_other, path), do: {:error, "#{path} must be \"bar\" or \"line\""}

  defp validate_chart_points(points, path) when is_list(points) and points != [] do
    if length(points) > @max_chart_points do
      {:error, "#{path} exceeds maximum of #{@max_chart_points} points"}
    else
      points
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, &step_chart_point(&1, &2, path))
      |> unwrap_list()
    end
  end

  defp validate_chart_points([], path), do: {:error, "#{path} must have at least one point"}
  defp validate_chart_points(_other, path), do: {:error, "#{path} must be a non-empty list"}

  defp unwrap_list({:ok, acc}), do: {:ok, Enum.reverse(acc)}
  defp unwrap_list(err), do: err

  defp step_chart_point({pt, idx}, {:ok, acc}, path) do
    case validate_chart_point(pt, "#{path}[#{idx}]") do
      {:ok, clean} -> {:cont, {:ok, [clean | acc]}}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp validate_chart_point(pt, path) when is_map(pt) do
    with :ok <- check_allowed_keys(pt, ~w(label value tone), path),
         {:ok, label} <- require_non_empty_string(pt["label"], "#{path}.label"),
         {:ok, value} <- require_number(pt["value"], "#{path}.value"),
         {:ok, tone} <- optional_tone(pt["tone"], "#{path}.tone") do
      {:ok, %{"label" => label, "value" => value} |> maybe_put("tone", tone)}
    end
  end

  defp validate_chart_point(_other, path), do: {:error, "#{path} must be a map"}

  defp optional_chart_height(nil, _path), do: {:ok, nil}

  defp optional_chart_height(h, _path)
       when is_integer(h) and h >= @min_chart_height and h <= @max_chart_height,
       do: {:ok, h}

  defp optional_chart_height(_other, path),
    do:
      {:error, "#{path} must be an integer between #{@min_chart_height} and #{@max_chart_height}"}

  defp require_number(v, _path)
       when is_number(v) and abs(v) <= @max_chart_magnitude,
       do: {:ok, v}

  defp require_number(_other, path), do: {:error, "#{path} must be a bounded finite number"}

  defp require_non_negative_number(v, _path)
       when is_number(v) and v >= 0 and v <= @max_chart_magnitude,
       do: {:ok, v}

  defp require_non_negative_number(_other, path),
    do: {:error, "#{path} must be a bounded number >= 0"}

  defp optional_positive_number(nil, _path), do: {:ok, nil}

  defp optional_positive_number(v, _path)
       when is_number(v) and v > 0 and v <= @max_chart_magnitude,
       do: {:ok, v}

  defp optional_positive_number(_other, path),
    do: {:error, "#{path} must be a bounded number > 0"}

  # --- List items ---

  defp validate_list_items(items, depth, count, path) when is_list(items) do
    if length(items) > @max_list_items do
      {:error, "#{path} exceeds maximum of #{@max_list_items} items"}
    else
      items
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, [], MapSet.new(), count}, &step_list_item(&1, &2, depth, path))
      |> unwrap_seen_with_count()
    end
  end

  defp validate_list_items(_other, _depth, _count, path), do: {:error, "#{path} must be a list"}

  defp step_list_item({item, idx}, {:ok, acc, seen, cur_count}, depth, path) do
    case validate_list_item(item, depth, cur_count, "#{path}[#{idx}]", seen) do
      {:ok, clean, next_seen, next_count} ->
        {:cont, {:ok, [clean | acc], next_seen, next_count}}

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp unwrap_seen_with_count({:ok, acc, _seen, count}), do: {:ok, Enum.reverse(acc), count}
  defp unwrap_seen_with_count(err), do: err

  defp validate_list_item(item, depth, count, path, seen) when is_map(item) do
    allowed = ~w(id title subtitle meta icon badge params actions)

    with :ok <- check_allowed_keys(item, allowed, path),
         {:ok, id} <- validate_id(item["id"], "#{path}.id"),
         :ok <- check_unique(seen, id, "#{path}.id"),
         {:ok, title} <- require_non_empty_string(item["title"], "#{path}.title"),
         {:ok, subtitle} <- optional_string(item["subtitle"], "#{path}.subtitle"),
         {:ok, meta} <- optional_string(item["meta"], "#{path}.meta"),
         {:ok, icon} <- optional_icon(item["icon"], "#{path}.icon"),
         {:ok, badge} <- optional_badge(item["badge"], "#{path}.badge"),
         {:ok, params} <- optional_screen_params(item["params"], "#{path}.params"),
         {:ok, actions, next_count} <-
           optional_actions(item["actions"], depth + 1, count, "#{path}.actions") do
      clean =
        %{"id" => id, "title" => title}
        |> maybe_put("subtitle", subtitle)
        |> maybe_put("meta", meta)
        |> maybe_put("icon", icon)
        |> maybe_put("badge", badge)
        |> maybe_put("params", params)
        |> maybe_put("actions", actions)

      {:ok, clean, MapSet.put(seen, id), next_count}
    end
  end

  defp validate_list_item(_other, _depth, _count, path, _seen),
    do: {:error, "#{path} must be a map"}

  # --- Form fields ---

  defp validate_fields(fields, path) when is_list(fields) do
    if length(fields) > @max_form_fields do
      {:error, "#{path} exceeds maximum of #{@max_form_fields} fields"}
    else
      fields
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, [], MapSet.new()}, &step_field(&1, &2, path))
      |> unwrap_seen_list()
    end
  end

  defp validate_fields(_other, path), do: {:error, "#{path} must be a list"}

  defp step_field({field, idx}, {:ok, acc, seen}, path) do
    case validate_field(field, "#{path}[#{idx}]", seen) do
      {:ok, clean, next_seen} -> {:cont, {:ok, [clean | acc], next_seen}}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp unwrap_seen_list({:ok, acc, _seen}), do: {:ok, Enum.reverse(acc)}
  defp unwrap_seen_list(err), do: err

  defp validate_field(field, path, seen) when is_map(field) do
    allowed = ~w(name type label placeholder required value options min max step help)

    with :ok <- check_allowed_keys(field, allowed, path),
         {:ok, name} <- validate_id(field["name"], "#{path}.name"),
         :ok <- check_unique(seen, name, "#{path}.name"),
         {:ok, type} <- validate_field_type(field["type"], "#{path}.type"),
         {:ok, label} <- require_non_empty_string(field["label"], "#{path}.label"),
         {:ok, placeholder} <- optional_string(field["placeholder"], "#{path}.placeholder"),
         {:ok, required} <- optional_bool_nil(field["required"], "#{path}.required"),
         {:ok, options} <- validate_field_options(field["options"], type, "#{path}.options"),
         {:ok, value} <- optional_field_value(field["value"], type, options, "#{path}.value"),
         {:ok, min} <- optional_number(field["min"], "#{path}.min"),
         {:ok, max} <- optional_number(field["max"], "#{path}.max"),
         {:ok, step} <- optional_number(field["step"], "#{path}.step"),
         {:ok, help} <- optional_string(field["help"], "#{path}.help") do
      clean =
        %{"name" => name, "type" => type, "label" => label}
        |> maybe_put("placeholder", placeholder)
        |> maybe_put("required", required)
        |> maybe_put("value", value)
        |> maybe_put("options", options)
        |> maybe_put("min", min)
        |> maybe_put("max", max)
        |> maybe_put("step", step)
        |> maybe_put("help", help)

      {:ok, clean, MapSet.put(seen, name)}
    end
  end

  defp validate_field(_other, path, _seen), do: {:error, "#{path} must be a map"}

  defp validate_field_type(type, path) when is_binary(type) do
    if MapSet.member?(@field_types, type),
      do: {:ok, type},
      else: {:error, "unknown field type #{inspect(type)} at #{path}"}
  end

  defp validate_field_type(_other, path), do: {:error, "#{path} must be a string"}

  defp validate_field_options(nil, type, path) when type in ["select", "segmented"],
    do: {:error, "#{path} is required for #{type} fields"}

  defp validate_field_options(nil, _type, _path), do: {:ok, nil}

  defp validate_field_options(options, _type, path) when is_list(options) and options != [] do
    options
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn {opt, idx}, {:ok, acc, seen} ->
      opt_path = "#{path}[#{idx}]"

      with true <- is_map(opt) || {:error, "#{opt_path} must be a map"},
           :ok <- check_allowed_keys(opt, ~w(value label), opt_path),
           {:ok, value} <- require_non_empty_string(opt["value"], "#{opt_path}.value"),
           :ok <- check_unique(seen, value, "#{opt_path}.value"),
           {:ok, label} <- require_non_empty_string(opt["label"], "#{opt_path}.label") do
        {:cont, {:ok, [%{"value" => value, "label" => label} | acc], MapSet.put(seen, value)}}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, acc, _seen} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  defp validate_field_options(_other, _type, path),
    do: {:error, "#{path} must be a non-empty list of %{value, label}"}

  defp optional_field_value(nil, _type, _options, _path), do: {:ok, nil}
  defp optional_field_value(v, "toggle", _options, _path) when is_boolean(v), do: {:ok, v}
  defp optional_field_value(v, "number", _options, _path) when is_number(v), do: {:ok, v}

  defp optional_field_value(v, type, options, path)
       when type in ["select", "segmented"] and is_binary(v) do
    if Enum.any?(options || [], &(&1["value"] == v)),
      do: {:ok, v},
      else: {:error, "#{path} must match one of the declared options"}
  end

  defp optional_field_value(v, type, _options, path)
       when type in ["text", "textarea", "date"] and is_binary(v) do
    if String.valid?(v), do: {:ok, v}, else: {:error, "#{path} must be valid UTF-8"}
  end

  defp optional_field_value(_other, type, _options, path),
    do: {:error, "#{path} has invalid value for field type #{type}"}

  defp check_form_submission_keys(nil, _fields, _path), do: :ok

  defp check_form_submission_keys(params, fields, path) do
    preview = Map.merge(params, Map.new(fields, &{&1["name"], nil}))

    case check_json_map(preview, 0, 0) do
      {:ok, _count} ->
        :ok

      :error ->
        {:error,
         "#{path} combined params and fields exceed maximum of #{@max_params_keys} submission keys"}
    end
  end

  defp optional_form_values(nil, _fields, _path), do: {:ok, nil}
  defp optional_form_values(%_{}, _fields, path), do: {:error, "#{path} must be a plain map"}

  defp optional_form_values(values, fields, path) when is_map(values) do
    field_map = Map.new(fields, &{&1["name"], &1})
    Enum.reduce_while(values, {:ok, %{}}, &step_form_value(&1, &2, field_map, path))
  end

  defp optional_form_values(_other, _fields, path), do: {:error, "#{path} must be a map"}

  defp step_form_value({k, v}, {:ok, acc}, field_map, path) when is_binary(k) do
    case Map.fetch(field_map, k) do
      {:ok, field} ->
        case optional_field_value(v, field["type"], field["options"], "#{path}.#{k}") do
          {:ok, clean_v} -> {:cont, {:ok, Map.put(acc, k, clean_v)}}
          {:error, _} = err -> {:halt, err}
        end

      :error ->
        {:halt,
         {:error,
          "#{path} contains unknown field #{inspect(k)} (use form \"params\" for hidden metadata)"}}
    end
  end

  defp step_form_value({k, _v}, _state, _field_map, path),
    do: {:halt, {:error, "#{path} key #{inspect(k)} must be a string"}}

  # --- Actions ---

  defp optional_actions(nil, _depth, count, _path), do: {:ok, nil, count}

  defp optional_actions(actions, depth, count, path) when is_list(actions) do
    if length(actions) > @max_actions do
      {:error, "#{path} exceeds maximum of #{@max_actions} actions"}
    else
      actions
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, [], count}, &step_action(&1, &2, depth, path))
      |> reverse_with_count()
    end
  end

  defp optional_actions(_other, _depth, _count, path), do: {:error, "#{path} must be a list"}

  defp step_action({act, idx}, {:ok, acc, cur_count}, depth, path) do
    case validate_action(act, depth, cur_count, "#{path}[#{idx}]") do
      {:ok, clean, next_count} -> {:cont, {:ok, [clean | acc], next_count}}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp validate_action(%{"type" => type} = act, depth, count, path) when is_binary(type) do
    if MapSet.member?(@action_types, type) do
      validate_typed_action(type, act, depth, count, path)
    else
      {:error, "unknown action type #{inspect(type)} at #{path}"}
    end
  end

  defp validate_action(_other, _depth, _count, path),
    do: {:error, "#{path} must be a map with a string \"type\""}

  defp validate_typed_action("action", act, _depth, count, path) do
    allowed = ~w(type action label screen params tone icon confirm disabled)

    with :ok <- check_allowed_keys(act, allowed, path),
         {:ok, action_name} <- validate_id(act["action"], "#{path}.action"),
         {:ok, label} <- require_non_empty_string(act["label"], "#{path}.label"),
         {:ok, screen_id} <- optional_id(act["screen"], "#{path}.screen"),
         {:ok, params} <- optional_json_map(act["params"], "#{path}.params"),
         {:ok, tone} <- optional_tone(act["tone"], "#{path}.tone"),
         {:ok, icon} <- optional_icon(act["icon"], "#{path}.icon"),
         {:ok, confirm} <- optional_confirm(act["confirm"], "#{path}.confirm"),
         {:ok, disabled} <- optional_bool_nil(act["disabled"], "#{path}.disabled") do
      clean =
        %{"type" => "action", "action" => action_name, "label" => label}
        |> maybe_put("screen", screen_id)
        |> maybe_put("params", params)
        |> maybe_put("tone", tone)
        |> maybe_put("icon", icon)
        |> maybe_put("confirm", confirm)
        |> maybe_put("disabled", disabled)

      {:ok, clean, count}
    end
  end

  defp validate_typed_action("navigate", act, _depth, count, path) do
    with :ok <- check_allowed_keys(act, ~w(type screen label params icon tone), path),
         {:ok, screen_id} <- validate_id(act["screen"], "#{path}.screen"),
         {:ok, label} <- require_non_empty_string(act["label"], "#{path}.label"),
         {:ok, params} <- optional_screen_params(act["params"], "#{path}.params"),
         {:ok, icon} <- optional_icon(act["icon"], "#{path}.icon"),
         {:ok, tone} <- optional_tone(act["tone"], "#{path}.tone") do
      clean =
        %{"type" => "navigate", "screen" => screen_id, "label" => label}
        |> maybe_put("params", params)
        |> maybe_put("icon", icon)
        |> maybe_put("tone", tone)

      {:ok, clean, count}
    end
  end

  defp validate_typed_action("sheet", act, depth, count, path) do
    with :ok <- check_allowed_keys(act, ~w(type id label title icon tone content), path),
         {:ok, id} <- validate_id(act["id"], "#{path}.id"),
         {:ok, label} <- require_non_empty_string(act["label"], "#{path}.label"),
         {:ok, title} <- optional_string(act["title"], "#{path}.title"),
         {:ok, icon} <- optional_icon(act["icon"], "#{path}.icon"),
         {:ok, tone} <- optional_tone(act["tone"], "#{path}.tone"),
         :ok <- disallow_screen_content(act["content"], "#{path}.content"),
         {:ok, content, next_count} <-
           validate_node(act["content"], depth + 1, count, "#{path}.content") do
      clean =
        %{"type" => "sheet", "id" => id, "label" => label, "content" => content}
        |> maybe_put("title", title)
        |> maybe_put("icon", icon)
        |> maybe_put("tone", tone)

      {:ok, clean, next_count}
    end
  end

  defp validate_typed_action("open_chat", act, _depth, count, path) do
    with :ok <- check_allowed_keys(act, ~w(type label prompt new_thread icon), path),
         {:ok, label} <- require_non_empty_string(act["label"], "#{path}.label"),
         {:ok, prompt} <- optional_string(act["prompt"], "#{path}.prompt"),
         {:ok, new_thread} <- optional_bool_nil(act["new_thread"], "#{path}.new_thread"),
         {:ok, icon} <- optional_icon(act["icon"], "#{path}.icon") do
      clean =
        %{"type" => "open_chat", "label" => label}
        |> maybe_put("prompt", prompt)
        |> maybe_put("new_thread", new_thread)
        |> maybe_put("icon", icon)

      {:ok, clean, count}
    end
  end

  defp validate_typed_action("copy", act, _depth, count, path) do
    with :ok <- check_allowed_keys(act, ~w(type label text toast icon), path),
         {:ok, label} <- require_non_empty_string(act["label"], "#{path}.label"),
         {:ok, text} <- require_string(act["text"], "#{path}.text"),
         {:ok, toast} <- optional_string(act["toast"], "#{path}.toast"),
         {:ok, icon} <- optional_icon(act["icon"], "#{path}.icon") do
      clean =
        %{"type" => "copy", "label" => label, "text" => text}
        |> maybe_put("toast", toast)
        |> maybe_put("icon", icon)

      {:ok, clean, count}
    end
  end

  defp validate_typed_action("open_url", act, _depth, count, path) do
    with :ok <- check_allowed_keys(act, ~w(type label url icon), path),
         {:ok, label} <- require_non_empty_string(act["label"], "#{path}.label"),
         {:ok, url} <- validate_external_url(act["url"], "#{path}.url"),
         {:ok, icon} <- optional_icon(act["icon"], "#{path}.icon") do
      clean =
        %{"type" => "open_url", "label" => label, "url" => url}
        |> maybe_put("icon", icon)

      {:ok, clean, count}
    end
  end

  defp disallow_screen_content(%{"type" => "screen"}, path),
    do: {:error, "#{path} cannot be a \"screen\" node"}

  defp disallow_screen_content(_other, _path), do: :ok

  defp optional_confirm(nil, _path), do: {:ok, nil}

  defp optional_confirm(text, path) when is_binary(text) do
    if String.trim(text) != "",
      do: {:ok, %{"title" => text}},
      else: {:error, "#{path} must not be empty"}
  end

  defp optional_confirm(map, path) when is_map(map) do
    with :ok <- check_allowed_keys(map, ~w(title body confirm_label tone), path),
         {:ok, title} <- require_non_empty_string(map["title"], "#{path}.title"),
         {:ok, body} <- optional_string(map["body"], "#{path}.body"),
         {:ok, confirm_label} <- optional_string(map["confirm_label"], "#{path}.confirm_label"),
         {:ok, tone} <- optional_tone(map["tone"], "#{path}.tone") do
      clean =
        %{"title" => title}
        |> maybe_put("body", body)
        |> maybe_put("confirm_label", confirm_label)
        |> maybe_put("tone", tone)

      {:ok, clean}
    end
  end

  defp optional_confirm(_other, path), do: {:error, "#{path} must be a string or map"}

  # --- Key/Value items ---

  defp validate_kv_items(items, path) when is_list(items) do
    if length(items) > @max_list_items do
      {:error, "#{path} exceeds maximum of #{@max_list_items} items"}
    else
      items
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, &step_kv_item(&1, &2, path))
      |> reverse_list()
    end
  end

  defp validate_kv_items(_other, path), do: {:error, "#{path} must be a list"}

  defp step_kv_item({item, idx}, {:ok, acc}, path) do
    item_path = "#{path}[#{idx}]"

    with true <- is_map(item) || {:error, "#{item_path} must be a map"},
         :ok <- check_allowed_keys(item, ~w(label value mono), item_path),
         {:ok, label} <- require_non_empty_string(item["label"], "#{item_path}.label"),
         {:ok, value} <- require_string(item["value"], "#{item_path}.value"),
         {:ok, mono} <- optional_bool_nil(item["mono"], "#{item_path}.mono") do
      clean = %{"label" => label, "value" => value} |> maybe_put("mono", mono)
      {:cont, {:ok, [clean | acc]}}
    else
      {:error, _} = err -> {:halt, err}
    end
  end

  defp reverse_list({:ok, acc}), do: {:ok, Enum.reverse(acc)}
  defp reverse_list(err), do: err

  # --- Primitives & helpers ---

  defp check_allowed_keys(map, allowed, path) do
    allowed_set = MapSet.new(allowed)

    case Enum.find(Map.keys(map), &(not is_binary(&1) or not MapSet.member?(allowed_set, &1))) do
      nil -> :ok
      bad -> {:error, "unexpected key #{inspect(bad)} at #{path}"}
    end
  end

  defp check_unique(seen, id, path) do
    if MapSet.member?(seen, id),
      do: {:error, "duplicate id #{inspect(id)} at #{path}"},
      else: :ok
  end

  defp validate_id(id, path) when is_binary(id) do
    cond do
      MapSet.member?(@reserved_ids, id) ->
        {:error, "reserved id #{inspect(id)} at #{path}"}

      Regex.match?(@id_rule, id) ->
        {:ok, id}

      true ->
        {:error, "invalid id #{inspect(id)} at #{path}"}
    end
  end

  defp validate_id(_other, path), do: {:error, "#{path} must be a valid identifier string"}

  defp optional_id(nil, _path), do: {:ok, nil}
  defp optional_id(id, path), do: validate_id(id, path)

  defp require_non_empty_string(v, path) when is_binary(v) do
    if String.valid?(v) and String.trim(v) != "",
      do: {:ok, v},
      else: {:error, "#{path} must be a non-empty UTF-8 string"}
  end

  defp require_non_empty_string(_other, path),
    do: {:error, "#{path} must be a non-empty string"}

  defp require_string(v, path) when is_binary(v) do
    if String.valid?(v), do: {:ok, v}, else: {:error, "#{path} must be valid UTF-8"}
  end

  defp require_string(_other, path), do: {:error, "#{path} must be a string"}

  defp optional_string(nil, _path), do: {:ok, nil}
  defp optional_string(v, path), do: require_string(v, path)

  defp optional_bool(nil, default, _path), do: {:ok, default}
  defp optional_bool(v, _default, _path) when is_boolean(v), do: {:ok, v}
  defp optional_bool(_other, _default, path), do: {:error, "#{path} must be a boolean"}

  defp optional_bool_nil(nil, _path), do: {:ok, nil}
  defp optional_bool_nil(v, _path) when is_boolean(v), do: {:ok, v}
  defp optional_bool_nil(_other, path), do: {:error, "#{path} must be a boolean"}

  defp optional_number(nil, _path), do: {:ok, nil}
  defp optional_number(v, _path) when is_number(v), do: {:ok, v}
  defp optional_number(_other, path), do: {:error, "#{path} must be a number"}

  defp optional_icon(nil, _path), do: {:ok, nil}

  defp optional_icon(icon, path) when is_binary(icon) do
    if MapSet.member?(@icons, icon),
      do: {:ok, icon},
      else: {:error, "unknown icon #{inspect(icon)} at #{path}"}
  end

  defp optional_icon(_other, path), do: {:error, "#{path} must be an allowed icon name"}

  defp optional_tone(nil, _path), do: {:ok, nil}

  defp optional_tone(tone, path) when is_binary(tone) do
    if MapSet.member?(@tones, tone),
      do: {:ok, tone},
      else: {:error, "unknown tone #{inspect(tone)} at #{path}"}
  end

  defp optional_tone(_other, path), do: {:error, "#{path} must be an allowed tone"}

  defp optional_badge(nil, _path), do: {:ok, nil}
  defp optional_badge(v, _path) when is_integer(v), do: {:ok, v}
  defp optional_badge(v, path) when is_binary(v), do: require_string(v, path)
  defp optional_badge(_other, path), do: {:error, "#{path} must be a string or integer"}

  defp require_bounded_string(v, max_bytes, path) when is_binary(v) do
    cond do
      not String.valid?(v) or String.trim(v) == "" ->
        {:error, "#{path} must be a non-empty UTF-8 string"}

      byte_size(v) > max_bytes ->
        {:error, "#{path} exceeds maximum of #{max_bytes} bytes"}

      true ->
        {:ok, v}
    end
  end

  defp require_bounded_string(_other, _max_bytes, path),
    do: {:error, "#{path} must be a non-empty string"}

  defp optional_bounded_string(nil, _max_bytes, _path), do: {:ok, nil}

  defp optional_bounded_string(v, max_bytes, path) when is_binary(v) do
    if String.valid?(v) and byte_size(v) <= max_bytes,
      do: {:ok, v},
      else: {:error, "#{path} must be valid UTF-8 within #{max_bytes} bytes"}
  end

  defp optional_bounded_string(_other, _max_bytes, path),
    do: {:error, "#{path} must be a string"}

  defp optional_topics(nil, _path), do: {:ok, []}

  defp optional_topics(topics, path) when is_list(topics) do
    cond do
      length(topics) > @max_topics ->
        {:error, "#{path} exceeds maximum of #{@max_topics} topics"}

      Enum.all?(topics, &Changes.valid_topic?/1) ->
        {:ok, Enum.uniq(topics)}

      true ->
        {:error, "#{path} must be a list of valid Helyx.Changes topics"}
    end
  end

  defp optional_topics(_other, path), do: {:error, "#{path} must be a list of strings"}

  defp optional_screen_params(nil, _path), do: {:ok, nil}
  defp optional_screen_params(%_{}, path), do: {:error, "#{path} must be a plain map"}

  defp optional_screen_params(params, path) when is_map(params) do
    with true <- map_size(params) <= @max_params_keys,
         true <- Enum.all?(params, &valid_screen_param?/1),
         {:ok, size} <- safe_json_size(params),
         true <- size <= @max_params_bytes do
      {:ok, params}
    else
      _ -> {:error, "#{path} must be a bounded map of primitive screen params"}
    end
  end

  defp optional_screen_params(_other, path), do: {:error, "#{path} must be a map"}

  defp valid_screen_param?({k, v}) do
    is_binary(k) and String.valid?(k) and not MapSet.member?(@reserved_ids, k) and
      ((is_binary(v) and String.valid?(v)) or is_number(v) or is_boolean(v) or is_nil(v))
  end

  defp optional_navigate(nil, _path), do: {:ok, nil}
  defp optional_navigate(%_{}, path), do: {:error, "#{path} must be a plain map"}

  defp optional_navigate(nav, path) when is_map(nav) do
    norm = stringify_top_keys(nav)
    raw_params = normalize_nav_params(norm["params"])

    with :ok <- check_allowed_keys(norm, ~w(screen params), path),
         {:ok, screen_id} <- validate_id(norm["screen"], "#{path}.screen"),
         {:ok, params} <- optional_screen_params(raw_params, "#{path}.params") do
      {:ok, %{"screen" => screen_id} |> maybe_put("params", params)}
    end
  end

  defp optional_navigate(_other, path), do: {:error, "#{path} must be a map"}

  defp normalize_nav_params(nil), do: nil
  defp normalize_nav_params(%_{} = struct), do: struct
  defp normalize_nav_params(map) when is_map(map), do: stringify_top_keys(map)
  defp normalize_nav_params(other), do: other

  defp optional_json_map(nil, _path), do: {:ok, nil}

  defp optional_json_map(map, path) when is_map(map) do
    case cast_params(map) do
      {:ok, clean} -> {:ok, clean}
      :error -> {:error, "#{path} must be a bounded JSON object"}
    end
  end

  defp optional_json_map(_other, path), do: {:error, "#{path} must be a map"}

  defp optional_field_errors(nil), do: {:ok, nil}
  defp optional_field_errors(errors), do: validate_field_errors(errors)

  defp validate_field_errors(%_{}),
    do: {:error, "invalid errors must be a plain map of field names to strings"}

  defp validate_field_errors(errors) when is_map(errors) do
    norm = stringify_top_keys(errors)

    if map_size(norm) <= @max_form_fields and
         Enum.all?(norm, fn {k, v} ->
           is_binary(k) and String.valid?(k) and is_binary(v) and String.valid?(v) and
             byte_size(v) <= @max_message_bytes
         end) do
      {:ok, norm}
    else
      {:error, "invalid errors must map field names to bounded UTF-8 strings"}
    end
  end

  defp validate_field_errors(_other),
    do: {:error, "invalid errors must be a map of field names to strings"}

  defp validate_external_url(url, path) do
    if safe_external_url?(url),
      do: {:ok, String.trim(url)},
      else: {:error, "unsafe or invalid URL at #{path}"}
  end

  @default_json_limits %{
    max_keys: @max_params_keys,
    max_depth: @max_params_depth,
    max_list: @max_list_items
  }

  defp check_json_map(map, depth, count, limits \\ @default_json_limits)

  defp check_json_map(_map, depth, _count, %{max_depth: max_depth}) when depth > max_depth,
    do: :error

  defp check_json_map(%_{}, _depth, _count, _limits), do: :error

  defp check_json_map(map, depth, count, limits) when is_map(map) do
    Enum.reduce_while(map, {:ok, count}, &step_json_entry(&1, &2, depth, limits))
  end

  defp step_json_entry({k, v}, {:ok, acc}, depth, %{max_keys: max_keys} = limits)
       when is_binary(k) and acc < max_keys do
    with true <- String.valid?(k),
         false <- MapSet.member?(@reserved_ids, k),
         {:ok, next} <- check_json_value(v, depth + 1, acc + 1, limits) do
      {:cont, {:ok, next}}
    else
      _ -> {:halt, :error}
    end
  end

  defp step_json_entry(_other, _state, _depth, _limits), do: {:halt, :error}

  defp check_json_value(v, _depth, count, _limits)
       when is_binary(v) or is_integer(v) or is_float(v) or is_boolean(v) or is_nil(v) do
    if is_binary(v) and not String.valid?(v), do: :error, else: {:ok, count}
  end

  defp check_json_value(v, depth, count, limits) when is_map(v),
    do: check_json_map(v, depth, count, limits)

  defp check_json_value(list, depth, count, %{max_depth: max_depth, max_list: max_list} = limits)
       when is_list(list) and depth <= max_depth do
    if length(list) > max_list do
      :error
    else
      Enum.reduce_while(list, {:ok, count}, &step_json_elem(&1, &2, depth, limits))
    end
  end

  defp check_json_value(_other, _depth, _count, _limits), do: :error

  defp step_json_elem(elem, {:ok, acc}, depth, limits) do
    case check_json_value(elem, depth + 1, acc, limits) do
      {:ok, next} -> {:cont, {:ok, next}}
      :error -> {:halt, :error}
    end
  end

  defp stringify_top_keys(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp safe_json_size(term) do
    {:ok, term |> JSON.encode_to_iodata!() |> IO.iodata_length()}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
