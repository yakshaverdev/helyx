defmodule Helyx.TUI.WrapTest do
  use ExUnit.Case, async: true

  alias Helyx.TUI.Wrap

  test "rows/2 wraps at spaces, handles indents, wide glyphs, and trailing spaces" do
    prose = "He stood in wet socks, staring at the empty place"

    cases = [
      {prose, 20, ["He stood in wet", "socks, staring at", "the empty place"]},
      {"“Very much, fortunately.”", 16, ["“Very much,", "fortunately.”"]},
      {"ab cdefghijk lm", 5, ["ab", "cdefg", "hijk", "lm"]},
      {"abcd   ef", 4, ["abcd", "ef"]},
      {"ab   cdef", 4, ["ab  ", "cdef"]},
      {"    indented words", 12, ["    indented", "words"]},
      {"  hello", 5, ["hello"]},
      {"  hello world", 7, ["  hello", "world"]},
      {"  abcdefgh", 5, ["abcde", "fgh"]},
      {"\t\t\thello", 5, ["hello"]},
      {"hello ", 5, ["hello"]},
      {"hello world  ", 11, ["hello world"]},
      {String.duplicate(" ", 12), 5, [""]},
      {"日本 語日本", 5, ["日本", "語日", "本"]},
      {"a b  ", 5, ["a b  "]}
    ]

    for {text, width, expected} <- cases, do: assert(Wrap.rows(text, width) == expected)
  end

  test "line_slices/2, columns/1, and width invariants hold across widths" do
    assert Wrap.line_slices("ab  \u0301cd", 3) == [{0, "ab"}, {3, " \u0301cd"}]
    assert Wrap.line_slices("      ", 4) == [{5, " "}]
    assert Wrap.line_slices("    ", 3) == [{0, ""}]
    assert Enum.map(["", "ab", "a日é"], &Wrap.columns/1) == [0, 2, 4]

    text = "a bb ccc dddd eeeee 日本 ffffff g " <> String.duplicate("h", 13)

    for width <- 1..20 do
      rows = Wrap.rows(text, width)

      assert Enum.all?(rows, &(Wrap.columns(&1) <= width or String.length(&1) == 1)),
             "row exceeded width #{width}: #{inspect(rows)}"

      assert rows |> Enum.join() |> String.replace(" ", "") == String.replace(text, " ", ""),
             "text lost at width #{width}"
    end
  end
end
