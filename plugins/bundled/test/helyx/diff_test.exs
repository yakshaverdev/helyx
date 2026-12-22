defmodule Helyx.DiffTest do
  use ExUnit.Case, async: true

  alias Helyx.Diff

  @lines Enum.map_join(1..20, "\n", &"l#{&1}") <> "\n"

  defp block(old_text, new_text), do: Diff.block("a.txt", old_text, new_text)
  defp lines(count), do: Enum.map_join(1..count, "\n", &"l#{&1}") <> "\n"

  defp replaced(text, line, value),
    do: String.replace(text, "l#{line}\n", value <> "\n", global: false)

  defp hunk(s, len, ls), do: hunk(s, len, s, len, ls)

  defp hunk(os, ol, ns, nl, ls) do
    %{"old_start" => os, "old_lines" => ol, "new_start" => ns, "new_lines" => nl, "lines" => ls}
  end

  # First and last lines changed so prefix/suffix stripping leaves the whole middle.
  defp changed_ends(count) do
    Enum.map_join(1..count, "\n", fn
      1 -> "first"
      ^count -> "last"
      n -> "l#{n}"
    end) <> "\n"
  end

  test "hunk framing, context bounds, joining, hints, CRLF, new, identical, and EOL-only" do
    ctx = Diff.context_lines()
    mid = block(@lines, replaced(@lines, 10, "changed"))
    mid_ls = [" l7", " l8", " l9", "-l10", "+changed", " l11", " l12", " l13"]
    hdr = "--- a/a.txt\n+++ b/a.txt\n@@ -7,7 +7,7 @@\n"
    assert {mid["kind"], mid["path"], mid["added"], mid["removed"]} == {"diff", "a.txt", 1, 1}
    refute Map.has_key?(mid, "cut")
    assert mid["text"] == hdr <> Enum.join(mid_ls, "\n") <> "\n"

    first_h = block(@lines, replaced(@lines, 1, "first"))["hunks"]
    last_h = block(@lines, replaced(@lines, 20, "last"))["hunks"]

    hunk_cases = [
      {"middle", mid["hunks"], [hunk(10 - ctx, 2 * ctx + 1, mid_ls)]},
      {"first", first_h, [hunk(1, ctx + 1, ["-l1", "+first", " l2", " l3", " l4"])]},
      {"last", last_h, [hunk(20 - ctx, ctx + 1, [" l17", " l18", " l19", "-l20", "+last"])]}
    ]

    for {label, actual, expected} <- hunk_cases, do: assert(actual == expected, label)

    gap = 2 * ctx
    assert [_one] = block(@lines, replaced(replaced(@lines, 3, "x"), 3 + gap + 1, "y"))["hunks"]
    assert [h1, h2] = block(@lines, replaced(replaced(@lines, 3, "x"), 3 + gap + 2, "y"))["hunks"]
    assert h1["old_start"] < h2["old_start"]

    assert [hinted] = Diff.block("a.txt", "a\n", "b\n", 10)["hunks"]
    assert {hinted["old_start"], hinted["new_start"]} == {10, 10}

    crlf = Diff.block("a.txt", "a\r\nb\r\nc\r\n", "a\r\nB\r\nc\r\n")
    assert [%{"lines" => [" a", "-b", "+B", " c"]}] = crlf["hunks"]
    refute String.contains?(crlf["text"], "\r")

    new_b = block("", "a\nb\nc\n")
    assert {new_b["added"], new_b["removed"]} == {3, 0}
    assert new_b["hunks"] == [hunk(0, 0, 1, 3, ["+a", "+b", "+c"])]

    same = block(@lines, @lines)
    assert {same["added"], same["removed"], same["hunks"]} == {0, 0, []}
    assert same["text"] == "--- a/a.txt\n+++ b/a.txt\n"
    refute Map.has_key?(same, "cut")

    eol_cases = [{"final LF", "a\nb\n", "a\nb"}, {"CRLF->LF", "a\r\nb\n", "a\nb\n"}]

    for {label, old, new} <- eol_cases do
      eol = block(old, new)
      assert eol["hunks"] == [], label
      assert eol["text"] == "a.txt: only the line ends or the final newline changed", label
    end
  end

  test "line byte limit cuts long lines and keeps multibyte splits valid UTF-8" do
    limit = Diff.line_bytes()
    exact = String.duplicate("x", limit)
    utf8 = String.duplicate("x", limit - 1) <> "é" <> String.duplicate("y", 10)

    cases = [
      {"at limit", exact, "+" <> exact, false},
      {"over limit", exact <> "x", "+" <> exact <> " …", true},
      {"multibyte", utf8, "+" <> String.duplicate("x", limit - 1) <> " …", true}
    ]

    for {label, input, expected, cut?} <- cases do
      result = block("", input <> "\n")
      assert [%{"lines" => [line]}] = result["hunks"]
      assert line == expected and String.valid?(line), label
      assert Map.get(result, "cut", false) == cut?, label
    end
  end

  test "budget limit truncates while counting all lines and passes UIBlock.check/1" do
    line = String.duplicate("x", Diff.line_bytes())
    each = byte_size(line) + 2
    count = div(Diff.budget_bytes(), each)
    rest = Diff.budget_bytes() - count * each
    fits = String.duplicate(line <> "\n", count) <> String.duplicate("r", rest - 2) <> "\n"

    exact = block("", fits)
    assert {exact["added"], hd(exact["hunks"])["new_lines"]} == {count + 1, count + 1}
    refute Map.has_key?(exact, "cut")

    over = block("", fits <> "q\n")
    assert {over["added"], hd(over["hunks"])["new_lines"]} == {count + 2, count + 1}
    assert over["cut"] == true

    escaped =
      String.duplicate("x", 970) <>
        String.duplicate("\"", 10) <>
        String.duplicate("\t", 10) <> String.duplicate("\u0001", 10)

    check_cases = [
      {"escaped", String.duplicate(escaped <> "\n", 24)},
      {"line limit", String.duplicate(line <> "\n", 24)}
    ]

    for {label, input} <- check_cases do
      result = block("", input)
      assert Helyx.UIBlock.check(result) == {:ok, result}, label
    end
  end

  test "large diffs strip common edges and enforce max_diff_lines and split bounds" do
    at = Diff.max_diff_lines()
    large = lines(3 * at)
    line = 2 * at
    one = block(large, replaced(large, line, "changed"))
    assert {one["added"], one["removed"]} == {1, 1}
    refute Map.has_key?(one, "cut")

    expected_lines =
      for(n <- (line - 3)..(line - 1), do: " l#{n}") ++
        ["-l#{line}", "+changed"] ++ for(n <- (line + 1)..(line + 3), do: " l#{n}")

    assert [h] = one["hunks"]
    assert {h["old_start"], h["lines"]} == {line - Diff.context_lines(), expected_lines}

    at_block = block(lines(at), changed_ends(at))
    assert [_, _] = at_block["hunks"]
    refute Map.has_key?(at_block, "cut")

    over = block(lines(at + 1), changed_ends(at + 1))
    assert {over["hunks"], over["cut"]} == {[], true}
    refute Map.has_key?(over, "added") or Map.has_key?(over, "removed")
    not_shown = "a.txt: #{at + 1} lines written, the diff is not shown over #{at} lines"
    assert over["text"] == not_shown

    huge = block("", String.duplicate("x", Helyx.Text.max_file_bytes() + 1))
    assert {huge["hunks"], huge["cut"], Map.has_key?(huge, "added")} == {[], true, false}
  end
end
