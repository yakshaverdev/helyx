defmodule Helyx.ProductControl.ApiDoc do
  @moduledoc false

  @doc "Returns true when `mod` has loadable BEAM docs or typespecs (cached per module MD5)."
  @spec available?(module()) :: boolean()
  def available?(mod) when is_atom(mod) do
    case Code.ensure_loaded(mod) do
      {:module, ^mod} ->
        key = {__MODULE__, :available, mod, mod.module_info(:md5)}

        case :persistent_term.get(key, :miss) do
          :miss ->
            val = match?({:ok, _}, build_module_doc(mod))
            :persistent_term.put(key, val)
            val

          cached ->
            cached
        end

      _ ->
        false
    end
  end

  @doc "Renders a Markdown API reference for a single loaded Elixir module from BEAM chunks."
  @spec render_module(module()) :: {:ok, String.t()} | {:error, :unavailable}
  def render_module(mod) when is_atom(mod) do
    case Code.ensure_loaded(mod) do
      {:module, ^mod} -> build_module_doc(mod)
      _ -> {:error, :unavailable}
    end
  end

  @doc "Renders a combined `## Live API Reference` section for `modules`, or `nil` if none have BEAM docs."
  @spec render_modules([module()]) :: String.t() | nil
  def render_modules([]), do: nil

  def render_modules(modules) when is_list(modules) do
    sections =
      for mod <- modules,
          {:ok, doc} <- [render_module(mod)] do
        doc
      end

    case sections do
      [] -> nil
      list -> "## Live API Reference (from loaded BEAM)\n\n" <> Enum.join(list, "\n\n")
    end
  end

  defp build_module_doc(mod) do
    {moduledoc, doc_map} = fetch_doc_chunks(mod)
    types = fetch_public_types(mod)
    callbacks = fetch_callbacks(mod)
    optional = optional_callbacks(mod)
    specs = fetch_documented_specs(mod, doc_map)

    if is_nil(moduledoc) and types == [] and callbacks == [] and specs == [] do
      {:error, :unavailable}
    else
      {:ok, format_sections(mod, moduledoc, types, callbacks, optional, specs, doc_map)}
    end
  end

  defp format_sections(mod, moduledoc, types, callbacks, optional, specs, doc_map) do
    parts =
      [
        "### `#{inspect(mod)}`",
        format_moduledoc(moduledoc),
        format_code_block(types, &format_type/1),
        format_callbacks(callbacks, optional, doc_map),
        format_specs(specs, doc_map)
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(parts, "\n\n")
  end

  defp format_moduledoc(nil), do: nil
  defp format_moduledoc(text), do: text |> String.trim() |> first_paragraphs(2)

  defp first_paragraphs(text, count) do
    text
    |> String.split(~r/\n\n+/, trim: true)
    |> Enum.take(count)
    |> Enum.join("\n\n")
  end

  defp format_code_block([], _formatter), do: nil

  defp format_code_block(items, formatter) do
    body = Enum.map_join(items, "\n", formatter)
    "```elixir\n#{body}\n```"
  end

  defp format_callbacks([], _optional, _doc_map), do: nil

  defp format_callbacks(callbacks, optional, doc_map) do
    lines =
      callbacks
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {{name, arity} = key, clauses} ->
        doc_comment = one_line_doc(Map.get(doc_map, {:callback, name, arity}))

        tag =
          if MapSet.member?(optional, key) and not mentions_optional?(doc_comment),
            do: " (optional)",
            else: ""

        spec_lines =
          Enum.map(clauses, fn clause ->
            "@callback #{Macro.to_string(Code.Typespec.spec_to_quoted(name, clause))}"
          end)

        comment_line =
          case {doc_comment, tag} do
            {nil, ""} -> []
            {nil, opt} -> ["# #{String.trim(opt)}"]
            {doc, opt} -> ["# #{doc}#{opt}"]
          end

        comment_line ++ spec_lines
      end)

    "```elixir\n#{Enum.join(lines, "\n")}\n```"
  end

  defp format_specs([], _doc_map), do: nil

  defp format_specs(specs, doc_map) do
    lines =
      specs
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {{name, arity}, clauses} ->
        doc_comment = one_line_doc(Map.get(doc_map, {:function, name, arity}))

        spec_lines =
          Enum.map(clauses, fn clause ->
            "@spec #{Macro.to_string(Code.Typespec.spec_to_quoted(name, clause))}"
          end)

        if doc_comment, do: ["# #{doc_comment}" | spec_lines], else: spec_lines
      end)

    "```elixir\n#{Enum.join(lines, "\n")}\n```"
  end

  defp format_type({kind, type}) do
    "@#{kind} #{Macro.to_string(Code.Typespec.type_to_quoted(type))}"
  end

  defp fetch_doc_chunks(mod) do
    case Code.fetch_docs(mod) do
      {:docs_v1, _anno, _lang, _format, mod_doc, _meta, entries} ->
        doc_map =
          for {{kind, name, arity}, _anno, _sig, doc, _meta} <- entries,
              kind in [:callback, :function],
              is_map(doc),
              into: %{} do
            {{kind, name, arity}, Map.get(doc, "en")}
          end

        {extract_en_doc(mod_doc), doc_map}

      _ ->
        {nil, %{}}
    end
  end

  defp extract_en_doc(%{"en" => text}) when is_binary(text) and text != "", do: text
  defp extract_en_doc(_), do: nil

  defp one_line_doc(nil), do: nil

  defp one_line_doc(text) when is_binary(text) do
    text
    |> String.trim()
    |> String.split(~r/\n\n+/, parts: 2)
    |> hd()
    |> String.replace(~r/\s+/, " ")
  end

  defp mentions_optional?(nil), do: false
  defp mentions_optional?(text), do: text |> String.downcase() |> String.starts_with?("optional")

  defp fetch_public_types(mod) do
    case Code.Typespec.fetch_types(mod) do
      {:ok, types} ->
        types
        |> Enum.filter(fn {kind, _} -> kind in [:type, :opaque] end)
        |> Enum.sort_by(fn {_, {name, _, args}} -> {name, length(args)} end)

      _ ->
        []
    end
  end

  defp fetch_callbacks(mod) do
    case Code.Typespec.fetch_callbacks(mod) do
      {:ok, callbacks} -> callbacks
      _ -> []
    end
  end

  defp optional_callbacks(mod) do
    if function_exported?(mod, :behaviour_info, 1) do
      MapSet.new(mod.behaviour_info(:optional_callbacks))
    else
      MapSet.new()
    end
  end

  defp fetch_documented_specs(mod, doc_map) do
    case Code.Typespec.fetch_specs(mod) do
      {:ok, specs} ->
        Enum.filter(specs, fn {{name, arity}, _} ->
          Map.has_key?(doc_map, {:function, name, arity})
        end)

      _ ->
        []
    end
  end
end
