defmodule Helyx.TUI.MarkdownTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Helyx.TUI.{Markdown, Wrap}

  defp texts(text, width),
    do: for(row <- Markdown.rows(text, width), do: Enum.map_join(row, &elem(&1, 0)))

  test "renders inline styles, blocks, code fences, links, graphemes, and wrapping" do
    assert [[{"a ", []}, {"b", [:bold]}, {" ", []}, {"c", [:italic]} | rest]] =
             Markdown.rows("a **b** *c* _d_ `e`", 80)

    assert rest == [{" ", []}, {"d", [:italic]}, {" ", []}, {"e", [:code]}]

    assert Markdown.rows("***x*** **a `b`**", 80) == [
             [{"x", [:bold, :italic]}, {" ", []}, {"a ", [:bold]}, {"b", [:bold, :code]}]
           ]

    assert Markdown.rows("see [docs](https://x.io) now", 80) == [
             [{"see ", []}, {"docs", [:underlined]}, {" (https://x.io) now", []}]
           ]

    fence = "```elixir\n*x*  y\n```\nafter"

    cases = [
      {"`no close", [[{"`no close", []}]]},
      {"``a ` *b*``", [[{"a ` *b*", [:code]}]]},
      {"`C:\\` and `D:\\`", [[{"C:\\", [:code]}, {" and ", []}, {"D:\\", [:code]}]]},
      {"\\\\`a`", [[{"\\", []}, {"a", [:code]}]]},
      {"**e**\u0301x", [[{"e\u0301", [:bold]}, {"x", []}]]},
      {"- **\u0301x**", [[{"\u2022 \u0301", [:sign]}, {"x", [:bold]}]]},
      {"[https://x.io](https://x.io)", [[{"https://x.io", [:underlined]}]]},
      {"## Title *x*", [[{"Title ", [:bold]}, {"x", [:bold, :italic]}]]},
      {"   ###### x", [[{"x", [:bold]}]]},
      {fence, [[{"  ", [:sign]}, {"*x*  y", [:code]}], [{"after", []}]]},
      {"**a**\n```\n# b *c*", [[{"a", [:bold]}], [{"```", []}], [{"# b *c*", []}]]},
      {"~~~\na\n~~~\nb", [[{"  ", [:sign]}, {"a", [:code]}], [{"b", []}]]},
      {"```\na\n`````", [[{"  ", [:sign]}, {"a", [:code]}]]}
    ]

    for {input, expected} <- cases, do: assert(Markdown.rows(input, 80) == expected)

    wrapped = [
      {"ab  \u0301cd", 3, [[{"ab", []}], [{" \u0301cd", []}]]},
      {"1. x", 2, [[{"1.", [:sign]}], [{"x", []}]]},
      {"aa **bb cc** dd", 7, [[{"aa ", []}, {"bb", [:bold]}], [{"cc", [:bold]}, {" dd", []}]]}
    ]

    for {input, width, expected} <- wrapped, do: assert(Markdown.rows(input, width) == expected)
  end

  test "preserves plain fallbacks, block boundaries, hanging indents, and narrow prefixes" do
    cases = [
      {"**open 2 * 3 snake_case_name a*b", 80, ["**open 2 * 3 snake_case_name a*b"]},
      {"\\*not\\* \\`x\\`", 80, ["*not* `x`"]},
      {"****a****", 80, ["****a****"]},
      {"- one two three", 10, ["• one two", "  three"]},
      {"  * a", 10, ["  • a"]},
      {"12. ab cd", 6, ["12. ab", "    cd"]},
      {"####### x\n    # x\n#x", 80, ["####### x", "    # x", "#x"]},
      {"123456789. a\n1234567890. a", 80, ["123456789. a", "1234567890. a"]},
      {"````\na\n```\n~~~~", 80, ["````", "a", "```", "~~~~"]},
      {"```a`b\nc\n```", 80, ["```a`b", "c", "```"]},
      {"- \uFE0Fabc", 5, ["\uFE0Fabc"]},
      {"- \uFE0Fabc", 6, ["• \uFE0Fabc"]},
      {"a\n\nb", 80, ["a", "", "b"]}
    ]

    for {input, width, expected} <- cases, do: assert(texts(input, width) == expected)
  end

  property "no text crashes, and no row is wider than the width but for one glyph" do
    alphabet = ~w(* ** _ ` [ ] ( \) \\ # - 1. a b é 語 ́ \t) ++ [" ", "  ", "\n", "```"]

    check all(
            parts <- list_of(member_of(alphabet), max_length: 40),
            width <- integer(0..12)
          ) do
      text = Enum.join(parts)

      for row <- Markdown.rows(text, width) do
        shown = Enum.map_join(row, &elem(&1, 0))
        assert Enum.flat_map(row, &String.graphemes(elem(&1, 0))) == String.graphemes(shown)
        assert Wrap.columns(shown) <= max(width, 1) or Wrap.rows(shown, 1) == [shown]
      end
    end
  end
end
