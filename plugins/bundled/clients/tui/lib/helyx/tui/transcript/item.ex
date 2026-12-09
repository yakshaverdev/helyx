defmodule Helyx.TUI.Transcript.Item do
  @moduledoc false

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Helyx.Message
  alias Helyx.TUI.{Markdown, ViewModel.Cut, Wrap}

  @dim %Style{modifiers: [:dim]}
  @tool %Style{fg: :cyan}
  @bad %Style{fg: :red}
  # Palette colors follow the terminal theme; white on black reads in both light and dark themes.
  @user %Style{fg: :white, bg: :black}
  @bar %Style{fg: :blue, bg: :black}
  @code :yellow

  @type t :: Message.t() | tuple()
  @typedoc "The search text of a row: its column and its text."
  @type search :: {non_neg_integer(), String.t()}

  @spec rows(t(), integer()) :: [{Line.t(), search()}]
  def rows(item, width), do: cell_rows(item, width) ++ [{%Line{}, {0, ""}}]

  @spec search_text(t()) :: String.t()
  def search_text(%Message{role: :assistant, content: blocks}) do
    Enum.map_join(blocks, "\n", fn
      %Message.Text{text: text} -> text
      %Message.Thinking{thinking: text} -> text
      %Cut{} = cut -> Cut.text(cut)
      _block -> ""
    end)
  end

  def search_text(%Message{} = message), do: shown_text(message)
  def search_text({:tool, _call, line, nil}), do: line

  def search_text({:tool, _call, line, result}),
    do: line <> "\n" <> shown_text(result) <> ui_text(result.ui_blocks)

  def search_text({:tool, call, line, result, true}),
    do: search_text({:tool, call, line, result})

  def search_text({:tool, call, line, result, _expanded?, blocks}),
    do: search_text({:tool, call, line, result}) <> ui_text(blocks)

  def search_text({:ui_blocks, blocks, _expanded?}), do: ui_text(blocks)

  def search_text({:notice, text}), do: text
  def search_text({:stop, reason}), do: stop_text(reason)
  def search_text({:infos, texts}), do: infos_text(texts)

  @spec cut(Line.t(), integer(), integer()) :: String.t()
  def cut(%Line{spans: spans}, from, to) do
    {kept, _column} =
      Enum.reduce(spans, {[], 0}, fn %Span{content: content, style: style}, acc ->
        content
        |> String.graphemes()
        |> Enum.reduce(acc, fn grapheme, {kept, column} ->
          next = column + Wrap.columns(grapheme)
          keep? = style != @bar and column <= to and max(next, column + 1) > from
          {if(keep?, do: [grapheme | kept], else: kept), next}
        end)
      end)

    kept |> Enum.reverse() |> Enum.join()
  end

  # Separate full-width fill span lets ExRatatui clip cleanly and stops trailing chars from merging with spaces.
  defp cell_rows(%Message{role: :user} = message, width) do
    text_width = width - 2
    fill = String.duplicate(" ", max(width, 0))

    for row <- Wrap.rows(shown_text(message), text_width) do
      {bar, column} =
        if byte_size(row) <= text_width or Wrap.columns(row) <= text_width,
          do: {[%Span{content: "▌ ", style: @bar}], 2},
          else: {[], 0}

      spans = bar ++ [%Span{content: row, style: @user}, %Span{content: fill, style: @user}]
      {%Line{spans: spans}, {column, row}}
    end
  end

  defp cell_rows(%Message{role: :assistant} = message, width) do
    block_rows(message.content, width)
  end

  defp cell_rows({:tool, call, line, result}, width),
    do: cell_rows({:tool, call, line, result, false}, width)

  defp cell_rows({:tool, _call, line, result, expanded?}, width) do
    blocks = if result, do: result.ui_blocks, else: []

    styled_rows(line, width, @tool) ++
      result_rows(result, expanded?, width) ++ ui_rows(blocks, expanded?, width)
  end

  defp cell_rows({:tool, call, line, result, expanded?, blocks}, width),
    do:
      cell_rows({:tool, call, line, result, expanded?}, width) ++
        ui_rows(blocks, expanded?, width)

  defp cell_rows({:ui_blocks, blocks, expanded?}, width), do: ui_rows(blocks, expanded?, width)

  defp cell_rows({:notice, text}, width), do: signed("✕ ", text, width, @bad)
  defp cell_rows({:stop, reason}, width), do: cell_rows({:notice, stop_text(reason)}, width)

  defp cell_rows({:infos, texts}, width), do: styled_rows(infos_text(texts), width, @dim)

  defp infos_text(texts), do: Enum.map_join(texts, " ", &("· " <> &1))

  defp stop_text(:max_tokens), do: "the answer stopped at the token limit"
  defp stop_text(:refused), do: "the answer stopped: the provider refused or filtered it"

  defp block_rows(blocks, width) do
    Enum.flat_map(blocks, fn
      %Message.Text{text: text} -> markdown_rows(text, width)
      %Message.Thinking{thinking: text} -> styled_rows(text, width, @dim)
      %Message.ToolCall{} -> []
      %Cut{} = cut -> cut |> Cut.text() |> styled_rows(width, @dim)
      block -> block |> placeholder() |> styled_rows(width, @dim) |> sign_rows()
    end)
  end

  defp shown_text(%Message{content: content}) do
    Enum.map_join(content, fn
      %Message.Text{text: text} -> text
      %Cut{} = cut -> "\n" <> Cut.text(cut)
      block -> placeholder(block)
    end)
  end

  defp placeholder(%kind{}),
    do: "[unsupported block: #{kind |> Module.split() |> List.last() |> Macro.underscore()}]"

  defp result_rows(nil, _expanded?, width),
    do: "… awaiting result" |> styled_rows(width, @dim) |> sign_rows()

  defp result_rows(%Message{} = result, expanded?, width) do
    style = if result.is_error, do: @bad, else: @dim
    result |> shown_text() |> text_rows(expanded?, width, style, {"  ", "  "})
  end

  defp ui_rows(blocks, expanded?, width) do
    Enum.flat_map(blocks, fn %{"text" => text} = block ->
      rows = text_rows(text, expanded?, width, @dim, {"  ▪ ", "    "})

      if block["cut"] == true,
        do: rows ++ sign_rows(styled_rows("    [cut]", width, @dim)),
        else: rows
    end)
  end

  defp ui_text(blocks), do: Enum.map_join(blocks, &("\n" <> &1["text"]))

  defp text_rows(text, expanded?, width, style, {first, sign}) do
    lines = text |> String.trim_trailing("\n") |> String.split("\n")
    kept = if expanded?, do: lines, else: Enum.take(lines, 4)

    shown =
      kept
      |> Enum.with_index()
      |> Enum.flat_map(fn {line, at} ->
        signed(if(at == 0, do: first, else: sign), line, width, style)
      end)

    case length(lines) - length(kept) do
      hidden when hidden > 0 ->
        plural = if hidden == 1, do: "line", else: "lines"
        hint = styled_rows("  … #{hidden} more #{plural} (ctrl+o to expand)", width, @dim)
        shown ++ sign_rows(hint)

      _ ->
        shown
    end
  end

  defp markdown_rows(text, width),
    do:
      for(
        row <- Markdown.rows(text, width),
        do: segment_row(row, Enum.map(row, &markdown_span/1))
      )

  defp segment_row(row, spans) do
    {signs, rest} = Enum.split_while(row, fn {_text, tags} -> :sign in tags end)
    column = Wrap.columns(Enum.map_join(signs, &elem(&1, 0)))
    {%Line{spans: spans}, {column, Enum.map_join(rest, &elem(&1, 0))}}
  end

  defp markdown_span({content, tags}) do
    fg = if :code in tags, do: @code
    %Span{content: content, style: %Style{fg: fg, modifiers: tags -- [:code, :sign]}}
  end

  defp styled_rows(text, width, style) do
    for row <- Wrap.rows(text, width),
        do: {%Line{spans: [%Span{content: row, style: style}]}, {0, row}}
  end

  # Wrap prefix as a `:sign` segment so search excludes it across line breaks and combining marks.
  defp signed(sign, text, width, style) do
    [first | rest] = text |> Wrap.sanitize() |> String.split("\n")

    [[{sign, [:sign]}, {first, []}] | Enum.map(rest, &[{&1, []}])]
    |> Enum.flat_map(&Markdown.segment_rows(&1, width))
    |> Enum.map(fn row ->
      segment_row(row, [%Span{content: Enum.map_join(row, &elem(&1, 0)), style: style}])
    end)
  end

  defp sign_rows(rows), do: for({line, _search} <- rows, do: {line, {0, ""}})
end
