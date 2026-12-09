defmodule Helyx.TUI.Wrap do
  @moduledoc """
  The width rule of the TUI: wraps text to screen rows of at most a given
  number of columns. Pure.
  """

  @wide_ranges [
    0x1100..0x115F,
    0x2329..0x232A,
    0x2630..0x2637,
    0x268A..0x268F,
    0x2E80..0x303E,
    0x3041..0xA4CF,
    0xA960..0xA97F,
    0xAC00..0xD7A3,
    0xF900..0xFAFF,
    0xFE10..0xFE19,
    0xFE30..0xFE6F,
    0xFF01..0xFF60,
    0xFFE0..0xFFE6,
    0x16FE0..0x18DFF,
    0x1AFF0..0x1B2FF,
    0x1D300..0x1D37F,
    0x1F18E..0x1F19A,
    0x1F1E6..0x1F2FF,
    0x1F300..0x1F64F,
    0x1F680..0x1F6FF,
    0x1F7E0..0x1F7F0,
    0x1F900..0x1F9FF,
    0x1FA70..0x1FAFF,
    0x20000..0x3FFFD
  ]

  @wide_symbols Enum.concat([
                  [0x231A, 0x231B, 0x23F0, 0x23F3, 0x25FD, 0x25FE, 0x2614, 0x2615],
                  [0x267F, 0x2693, 0x26A1, 0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4],
                  [0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2, 0x26F3, 0x26F5, 0x26FA],
                  [0x26FD, 0x2705, 0x270A, 0x270B, 0x2728, 0x274C, 0x274E, 0x2757],
                  [0x27B0, 0x27BF, 0x2B1B, 0x2B1C, 0x2B50, 0x2B55, 0x1F004, 0x1F0CF],
                  0x23E9..0x23EC,
                  0x2648..0x2653,
                  0x2753..0x2755,
                  0x2795..0x2797
                ])

  @doc """
  The screen rows of `text` at `width` columns: control characters drop,
  tabs become two spaces, each new line starts a row, and each line wraps.
  """
  @spec rows(String.t(), integer()) :: [String.t()]
  def rows(text, width) do
    for line <- text |> sanitize() |> String.split("\n"),
        {_start, row} <- line_slices(line, width),
        do: row
  end

  # Strip ESC/CSI/OSC controls so untrusted output cannot inject terminal escape sequences.
  @doc "The text as `rows/2` shows it: tabs as two spaces, other controls dropped."
  @spec sanitize(String.t()) :: String.t()
  def sanitize(text), do: text |> String.replace("\t", "  ") |> drop_controls()

  @doc "Removes all C0 and C1 control characters but tab and new line."
  @spec drop_controls(String.t()) :: String.t()
  def drop_controls(text),
    do: String.replace(text, ~r/[\x00-\x08\x0B-\x1F\x7F\x{80}-\x{9F}]/u, "")

  @doc """
  The rows of one line of `sanitize/1` output with no new line, as `rows/2`
  wraps it, each with the byte offset of its start in the line. A row is a
  slice of the line, so the bytes that no row holds are the spaces that the
  wrap drops, and the caller knows their owner. An empty row starts at 0.
  """
  @spec line_slices(String.t(), integer()) :: [{non_neg_integer(), String.t()}]
  # Fast path: no code point occupies more columns than UTF-8 bytes.
  def line_slices(line, width) when byte_size(line) <= width, do: [{0, line}]

  def line_slices(line, width) do
    width = max(width, 1)

    {rows, row, _used, _at} =
      line |> String.graphemes() |> Enum.reduce({[], [], 0, 0}, &place(&1, &2, width))

    rows = with [] <- emit(row, rows), do: [row]

    for row <- Enum.reverse(rows), do: slice(line, row)
  end

  defp slice(_line, []), do: {0, ""}

  defp slice(line, [{last, _columns, at} | _] = row) do
    {_first, _columns, start} = List.last(row)
    {start, binary_part(line, start, at + byte_size(last) - start)}
  end

  defp place(" ", {[_ | _] = rows, [], 0, at}, _width), do: {rows, [], 0, at + 1}

  defp place(grapheme, {rows, row, used, at}, width) do
    needs = grapheme_columns(grapheme)

    cond do
      used + needs <= width or row == [] ->
        {rows, [{grapheme, needs, at} | row], used + needs, at + byte_size(grapheme)}

      grapheme == " " ->
        {emit(row, rows), [], 0, at + 1}

      true ->
        break(grapheme, rows, row, at, width)
    end
  end

  defp break(grapheme, rows, row, at, width) do
    if List.keymember?(row, " ", 0) do
      {word, [_space | before]} = Enum.split_while(row, fn {g, _columns, _at} -> g != " " end)
      place(grapheme, {emit(before, rows), word, row_columns(word), at}, width)
    else
      place(grapheme, {[row | rows], [], 0, at}, width)
    end
  end

  defp emit(row, rows) do
    if Enum.all?(row, &match?({" ", _columns, _at}, &1)), do: rows, else: [row | rows]
  end

  defp row_columns(row), do: Enum.reduce(row, 0, fn {_g, columns, _at}, sum -> columns + sum end)

  @doc "The terminal columns of `text`, by the width rule of `rows/2`."
  @spec columns(String.t()) :: non_neg_integer()
  def columns(text),
    do: text |> String.graphemes() |> Enum.reduce(0, &(grapheme_columns(&1) + &2))

  # Conservative upper bound on ExRatatui display width (never under-count or rows clip).
  # Replace if ExRatatui exposes a native width function.
  defp grapheme_columns(<<byte>>) when byte < 0x80, do: 1
  defp grapheme_columns(grapheme), do: sum_columns(grapheme, 0)

  defp sum_columns(<<code::utf8, 0xFE0F::utf8, rest::binary>>, sum),
    do: sum_columns(rest, sum + max(code_point_columns(code), 2))

  defp sum_columns(<<code::utf8, rest::binary>>, sum),
    do: sum_columns(rest, sum + code_point_columns(code))

  defp sum_columns(<<>>, sum), do: sum

  defp code_point_columns(code)
       when code in 0x0300..0x036F or code in 0x1160..0x11FF or code in 0x200B..0x200F or
              code in 0x20D0..0x20F0 or code in 0xFE00..0xFE0F or code in 0xFE20..0xFE2F or
              code in 0xE0000..0xE0FFF,
       do: 0

  # Khmer code points that ExRatatui renders at multi-column widths.
  defp code_point_columns(0x17A4), do: 2
  defp code_point_columns(0x17D8), do: 3
  defp code_point_columns(code), do: if(wide?(code), do: 2, else: 1)

  defp wide?(code) when code < 0x1100, do: false

  # Expand ranges into guard clauses so `in` compiles to BIF checks instead of Enumerable.
  for first..last//_ <- @wide_ranges do
    defp wide?(code) when code in unquote(first)..unquote(last), do: true
  end

  defp wide?(code), do: code in @wide_symbols
end
