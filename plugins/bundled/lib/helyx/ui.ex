defmodule Helyx.UI do
  @moduledoc """
  Declarative cross-platform UI builders and catalog for `Helyx.UI.Extension`.

  One Elixir screen definition renders natively on both Desktop and Mobile
  using pre-compiled shell components and `DESIGN.md` tokens.

  The built-in `Helyx.UI` widget catalog is **frozen** (bug, rendering, and
  accessibility fixes only). For bespoke native components inside a custom
  branded shell, use `widget/3` (`type: "widget"`) with a shell-registered
  widget component and declarative fallback. For rich, cross-platform custom
  layouts, canvases, or interactive tools that hot-reload on both Desktop and
  Mobile, use a Web Surface screen (`renderer: :web`).
  """

  @catalog_path Path.expand("../../priv/ui/catalog.json", __DIR__)
  @external_resource @catalog_path
  @catalog @catalog_path |> File.read!() |> Helyx.JSON.decode() |> elem(1)

  @doc "Returns the machine-readable UI catalog loaded from `priv/ui/catalog.json`."
  @spec catalog() :: map()
  def catalog, do: @catalog

  @doc "Returns the current declarative UI schema version."
  @spec version() :: pos_integer()
  def version, do: @catalog["version"]

  @doc "Returns a bound limit from `priv/ui/catalog.json`."
  @spec bound(String.t()) :: pos_integer()
  def bound(key), do: Map.fetch!(@catalog["bounds"], key)

  @doc "Builds a root `screen` node."
  @spec screen(String.t(), [map()], keyword() | map()) :: map()
  def screen(title, children, opts \\ []) when is_binary(title) and is_list(children) do
    opts = to_opts(opts)

    %{"type" => "screen", "title" => title, "children" => children}
    |> put_opt("id", opts, :id)
    |> put_opt("subtitle", opts, :subtitle)
    |> put_opt("actions", opts, :actions)
  end

  @doc "Builds a `section` container node."
  @spec section(String.t(), [map()], keyword() | map()) :: map()
  def section(title, children, opts \\ []) when is_binary(title) and is_list(children) do
    opts = to_opts(opts)

    %{"type" => "section", "title" => title, "children" => children}
    |> put_opt("id", opts, :id)
    |> put_opt("subtitle", opts, :subtitle)
    |> put_opt("actions", opts, :actions)
  end

  @doc "Builds a `list` node with optional search, cursor pagination, and lazy `detail_screen`."
  @spec list([map()], keyword() | map()) :: map()
  def list(items, opts \\ []) when is_list(items) do
    opts = to_opts(opts)

    %{"type" => "list", "items" => items}
    |> put_opt("id", opts, :id)
    |> put_opt("searchable", opts, :searchable)
    |> put_opt("search_query", opts, :search_query)
    |> put_opt("search_param", opts, :search_param)
    |> put_opt("detail_screen", opts, :detail_screen)
    |> put_opt("next", opts, :next)
    |> put_opt("empty_title", opts, :empty_title)
    |> put_opt("empty_body", opts, :empty_body)
    |> put_opt("actions", opts, :actions)
  end

  @doc "Builds a list row item map with a required stable `id`."
  @spec list_item(String.t(), String.t(), keyword() | map()) :: map()
  def list_item(id, title, opts \\ []) when is_binary(id) and is_binary(title) do
    opts = to_opts(opts)

    %{"id" => id, "title" => title}
    |> put_opt("subtitle", opts, :subtitle)
    |> put_opt("meta", opts, :meta)
    |> put_opt("icon", opts, :icon)
    |> put_opt("badge", opts, :badge)
    |> put_opt("params", opts, :params)
    |> put_opt("actions", opts, :actions)
  end

  @doc "Builds a `table` node with typed columns, rows, optional local sort, and optional `detail_screen`."
  @spec table([map()], [map()], keyword() | map()) :: map()
  def table(columns, rows, opts \\ []) when is_list(columns) and is_list(rows) do
    opts = to_opts(opts)

    %{
      "type" => "table",
      "columns" => Enum.map(columns, &stringify_value/1),
      "rows" => Enum.map(rows, &stringify_value/1)
    }
    |> put_opt("id", opts, :id)
    |> put_opt("title", opts, :title)
    |> put_opt("detail_screen", opts, :detail_screen)
    |> put_opt("empty_title", opts, :empty_title)
    |> put_opt("empty_body", opts, :empty_body)
    |> put_opt("actions", opts, :actions)
  end

  @doc "Builds a `table` column descriptor."
  @spec column(String.t(), String.t(), keyword() | map()) :: map()
  def column(key, label, opts \\ []) when is_binary(key) and is_binary(label) do
    opts = to_opts(opts)

    %{"key" => key, "label" => label}
    |> put_opt("align", opts, :align)
    |> put_opt("mono", opts, :mono)
    |> put_opt("sortable", opts, :sortable)
  end

  @doc "Builds a `table` row map with a required stable `id` and `cells` map."
  @spec table_row(String.t(), map(), keyword() | map()) :: map()
  def table_row(id, cells, opts \\ []) when is_binary(id) and is_map(cells) do
    opts = to_opts(opts)

    %{"id" => id, "cells" => stringify_value(cells)}
    |> put_opt("tone", opts, :tone)
    |> put_opt("params", opts, :params)
    |> put_opt("actions", opts, :actions)
  end

  @doc "Builds a native SVG `chart` block (`kind`: `:bar` or `:line`)."
  @spec chart(String.t() | atom(), [map()], keyword() | map()) :: map()
  def chart(kind, points, opts \\ []) when is_list(points) do
    opts = to_opts(opts)

    %{
      "type" => "chart",
      "kind" => stringify_value(kind),
      "points" => Enum.map(points, &normalize_chart_point/1)
    }
    |> put_opt("id", opts, :id)
    |> put_opt("title", opts, :title)
    |> put_opt("subtitle", opts, :subtitle)
    |> put_opt("unit", opts, :unit)
    |> put_opt("height", opts, :height)
  end

  @doc "Builds a `badge` pill block."
  @spec badge(String.t(), keyword() | map()) :: map()
  def badge(label, opts \\ []) when is_binary(label) do
    opts = to_opts(opts)

    %{"type" => "badge", "label" => label}
    |> put_opt("id", opts, :id)
    |> put_opt("tone", opts, :tone)
    |> put_opt("icon", opts, :icon)
  end

  @doc "Builds a `progress` bar block."
  @spec progress(number(), keyword() | map()) :: map()
  def progress(value, opts \\ []) when is_number(value) do
    opts = to_opts(opts)

    %{"type" => "progress", "value" => value}
    |> put_opt("id", opts, :id)
    |> put_opt("label", opts, :label)
    |> put_opt("max", opts, :max)
    |> put_opt("detail", opts, :detail)
    |> put_opt("tone", opts, :tone)
  end

  @doc """
  Wraps a validated display-only `Helyx.UI` block as a chat `Helyx.UIBlock`
  (`%{"kind" => "ui", "text" => fallback_text, "version" => 1, "block" => clean}`).

  Rejects interactive blocks (`screen`, `form`, `list`), `actions`, row `detail_screen`/`params`,
  and any envelope that `Helyx.UIBlock.check/1` would reject or cut.
  """
  @spec to_ui_block(map(), String.t()) :: {:ok, Helyx.UIBlock.t()} | {:error, String.t()}
  def to_ui_block(block, fallback_text) when is_map(block) and is_binary(fallback_text) do
    if String.valid?(fallback_text) do
      with {:ok, clean} <- Helyx.UI.Schema.validate_chat_block(block) do
        envelope = %{
          "kind" => "ui",
          "text" => fallback_text,
          "version" => version(),
          "block" => clean
        }

        check_ui_block_envelope(envelope)
      end
    else
      {:error, "fallback_text must be valid UTF-8"}
    end
  end

  def to_ui_block(_block, _fallback_text),
    do: {:error, "to_ui_block/2 requires a block map and UTF-8 fallback text"}

  defp check_ui_block_envelope(envelope) do
    case Helyx.UIBlock.check(envelope) do
      {:ok, %{"cut" => true}} ->
        {:error,
         "chat block exceeds Helyx.UIBlock size limit (#{Helyx.UIBlock.max_bytes()} bytes)"}

      {:ok, checked} ->
        {:ok, checked}

      :error ->
        {:error, "chat block failed Helyx.UIBlock.check/1 validation"}
    end
  end

  @doc "Raising variant of `to_ui_block/2`."
  @spec to_ui_block!(map(), String.t()) :: Helyx.UIBlock.t()
  def to_ui_block!(block, fallback_text) do
    case to_ui_block(block, fallback_text) do
      {:ok, ui_block} -> ui_block
      {:error, reason} -> raise ArgumentError, "invalid Helyx.UI chat block: #{reason}"
    end
  end

  @doc "Builds a `form` node with a required stable `id` and target `action` name."
  @spec form(String.t(), String.t(), [map()], keyword() | map()) :: map()
  def form(id, action_name, fields, opts \\ [])
      when is_binary(id) and is_binary(action_name) and is_list(fields) do
    opts = to_opts(opts)

    %{"type" => "form", "id" => id, "action" => action_name, "fields" => fields}
    |> put_opt("screen", opts, :screen)
    |> put_opt("title", opts, :title)
    |> put_opt("submit_label", opts, :submit_label)
    |> put_opt("cancel_label", opts, :cancel_label)
    |> put_opt("params", opts, :params)
    |> put_opt("values", opts, :values)
    |> put_opt("tone", opts, :tone)
  end

  @doc "Builds a form field specification."
  @spec field(String.t(), String.t(), String.t(), keyword() | map()) :: map()
  def field(name, type, label, opts \\ [])
      when is_binary(name) and is_binary(type) and is_binary(label) do
    opts = to_opts(opts)

    %{"name" => name, "type" => type, "label" => label}
    |> put_opt("placeholder", opts, :placeholder)
    |> put_opt("required", opts, :required)
    |> put_opt("value", opts, :value)
    |> put_opt("options", opts, :options)
    |> put_opt("min", opts, :min)
    |> put_opt("max", opts, :max)
    |> put_opt("step", opts, :step)
    |> put_opt("help", opts, :help)
  end

  @doc "Builds a `stat` KPI metric card."
  @spec stat(String.t(), String.t() | number(), keyword() | map()) :: map()
  def stat(label, value, opts \\ []) when is_binary(label) do
    opts = to_opts(opts)

    %{"type" => "stat", "label" => label, "value" => to_string(value)}
    |> put_opt("id", opts, :id)
    |> put_opt("delta", opts, :delta)
    |> put_opt("tone", opts, :tone)
    |> put_opt("icon", opts, :icon)
  end

  @doc "Builds a `key_value` metadata block."
  @spec key_value([map()], keyword() | map()) :: map()
  def key_value(items, opts \\ []) when is_list(items) do
    opts = to_opts(opts)

    %{"type" => "key_value", "items" => Enum.map(items, &normalize_kv_item/1)}
    |> put_opt("id", opts, :id)
    |> put_opt("title", opts, :title)
  end

  @doc "Builds a `markdown` content block."
  @spec markdown(String.t(), keyword() | map()) :: map()
  def markdown(text, opts \\ []) when is_binary(text) do
    opts = to_opts(opts)

    %{"type" => "markdown", "text" => text}
    |> put_opt("id", opts, :id)
  end

  @doc "Builds a `callout` banner block."
  @spec callout(String.t(), String.t(), keyword() | map()) :: map()
  def callout(title, body, opts \\ []) when is_binary(title) and is_binary(body) do
    opts = to_opts(opts)

    %{"type" => "callout", "title" => title, "body" => body}
    |> put_opt("id", opts, :id)
    |> put_opt("tone", opts, :tone)
    |> put_opt("actions", opts, :actions)
  end

  @doc "Builds an `empty` placeholder state block."
  @spec empty(String.t(), keyword() | map()) :: map()
  def empty(title, opts \\ []) when is_binary(title) do
    opts = to_opts(opts)

    %{"type" => "empty", "title" => title}
    |> put_opt("id", opts, :id)
    |> put_opt("body", opts, :body)
    |> put_opt("icon", opts, :icon)
    |> put_opt("actions", opts, :actions)
  end

  @doc """
  Builds an app-layer `widget` escape-hatch node for custom shells.

  Custom branded shells register native components by `name` via the `widgets`
  prop on `DeclarativeScreen`. Prebuilt generic shells render `:fallback` when
  provided, or a neutral placeholder otherwise.
  """
  @spec widget(String.t(), map(), keyword() | map()) :: map()
  def widget(name, props \\ %{}, opts \\ []) when is_binary(name) and is_map(props) do
    opts = to_opts(opts)

    %{"type" => "widget", "name" => name, "props" => stringify_value(props)}
    |> put_opt("id", opts, :id)
    |> put_opt("fallback", opts, :fallback)
  end

  @doc "Builds an `action` descriptor that dispatches `ui.action`."
  @spec action(String.t(), String.t(), keyword() | map()) :: map()
  def action(name, label, opts \\ []) when is_binary(name) and is_binary(label) do
    opts = to_opts(opts)

    %{"type" => "action", "action" => name, "label" => label}
    |> put_opt("screen", opts, :screen)
    |> put_opt("params", opts, :params)
    |> put_opt("tone", opts, :tone)
    |> put_opt("icon", opts, :icon)
    |> put_opt("confirm", opts, :confirm)
    |> put_opt("disabled", opts, :disabled)
  end

  @doc "Builds a `navigate` action that opens another screen with optional params."
  @spec navigate(String.t(), String.t(), keyword() | map()) :: map()
  def navigate(screen_id, label, opts \\ []) when is_binary(screen_id) and is_binary(label) do
    opts = to_opts(opts)

    %{"type" => "navigate", "screen" => screen_id, "label" => label}
    |> put_opt("params", opts, :params)
    |> put_opt("icon", opts, :icon)
    |> put_opt("tone", opts, :tone)
  end

  @doc "Builds a `sheet` action that opens a local modal/drawer containing `content`."
  @spec sheet(String.t(), String.t(), map(), keyword() | map()) :: map()
  def sheet(id, label, content, opts \\ [])
      when is_binary(id) and is_binary(label) and is_map(content) do
    opts = to_opts(opts)

    %{"type" => "sheet", "id" => id, "label" => label, "content" => content}
    |> put_opt("title", opts, :title)
    |> put_opt("icon", opts, :icon)
    |> put_opt("tone", opts, :tone)
  end

  @doc "Builds an `open_chat` action."
  @spec open_chat(String.t(), keyword() | map()) :: map()
  def open_chat(label, opts \\ []) when is_binary(label) do
    opts = to_opts(opts)

    %{"type" => "open_chat", "label" => label}
    |> put_opt("prompt", opts, :prompt)
    |> put_opt("new_thread", opts, :new_thread)
    |> put_opt("icon", opts, :icon)
  end

  @doc "Builds a `copy` action that copies `text` to the clipboard."
  @spec copy(String.t(), String.t(), keyword() | map()) :: map()
  def copy(label, text, opts \\ []) when is_binary(label) and is_binary(text) do
    opts = to_opts(opts)

    %{"type" => "copy", "label" => label, "text" => text}
    |> put_opt("toast", opts, :toast)
    |> put_opt("icon", opts, :icon)
  end

  @doc "Builds an `open_url` action (validated to `https:`, `http:`, or `mailto:`)."
  @spec open_url(String.t(), String.t(), keyword() | map()) :: map()
  def open_url(label, url, opts \\ []) when is_binary(label) and is_binary(url) do
    opts = to_opts(opts)

    %{"type" => "open_url", "label" => label, "url" => url}
    |> put_opt("icon", opts, :icon)
  end

  defp to_opts(opts) when is_list(opts), do: Map.new(opts)
  defp to_opts(opts) when is_map(opts), do: opts

  defp put_opt(map, json_key, opts, atom_key) do
    case Map.fetch(opts, atom_key) do
      {:ok, nil} ->
        map

      {:ok, value} ->
        Map.put(map, json_key, stringify_value(value))

      :error ->
        case Map.fetch(opts, json_key) do
          {:ok, nil} -> map
          {:ok, value} -> Map.put(map, json_key, stringify_value(value))
          :error -> map
        end
    end
  end

  defp stringify_value(v) when is_atom(v) and v not in [true, false, nil], do: Atom.to_string(v)

  defp stringify_value(v) when is_map(v) do
    Map.new(v, fn
      {k, val} when is_atom(k) -> {Atom.to_string(k), stringify_value(val)}
      {k, val} -> {k, stringify_value(val)}
    end)
  end

  defp stringify_value(v) when is_list(v), do: Enum.map(v, &stringify_value/1)
  defp stringify_value(v), do: v

  defp normalize_chart_point({label, value}) when is_binary(label) and is_number(value) do
    %{"label" => label, "value" => value}
  end

  defp normalize_chart_point(%{} = point), do: stringify_value(point)
  defp normalize_chart_point(other), do: other

  defp normalize_kv_item({label, value}) when is_binary(label) do
    %{"label" => label, "value" => to_string(value)}
  end

  defp normalize_kv_item(%{} = item) do
    label = fetch_either(item, "label", :label, nil)
    value = fetch_either(item, "value", :value, nil)
    mono = fetch_either(item, "mono", :mono, nil)

    base = %{"label" => label, "value" => if(is_nil(value), do: "", else: to_string(value))}
    if is_boolean(mono), do: Map.put(base, "mono", mono), else: base
  end

  defp normalize_kv_item(other), do: other

  defp fetch_either(map, str_key, atom_key, default) do
    case Map.fetch(map, str_key) do
      {:ok, v} -> v
      :error -> Map.get(map, atom_key, default)
    end
  end
end
