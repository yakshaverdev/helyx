defmodule Helyx.TextTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Helyx.Text

  # The limits of truncate/2, stated independently of the code under test.
  @max_lines 2000
  @max_bytes 51_200

  property "truncate/2 stays valid UTF-8, within the limits, and on whole lines" do
    check all(text <- text(), keep <- member_of([:head, :tail])) do
      out = Text.truncate(text, keep)
      assert String.valid?(out)
      stripped = String.replace_suffix(text, "\n", "")
      input_lines = String.split(stripped, "\n")
      total = length(input_lines)
      fits = total <= @max_lines and byte_size(stripped) <= @max_bytes

      if out != text or not fits do
        assert {first, last, ^total, content, note} = notice(out, keep)
        kept = last - first + 1
        assert kept in 1..@max_lines
        assert byte_size(content) <= @max_bytes
        if keep == :head, do: assert(first == 1), else: assert(last == total)
        slice = Enum.slice(input_lines, first - 1, kept)

        if kept == 1 and byte_size(hd(slice)) > @max_bytes do
          edge = if keep == :head, do: &String.starts_with?/2, else: &String.ends_with?/2
          assert edge.(hd(slice), content)
          assert note == ", line #{first} cut at #{byte_size(content)} bytes"
        else
          assert String.split(content, "\n") == slice
          assert note == ""
        end
      end
    end
  end

  defp text do
    short = string(:printable, max_length: 40)
    medium = string(:printable, min_length: 300, max_length: 600)
    giant = map(short, &(String.duplicate("x", @max_bytes - 50) <> &1))
    small = list_of(frequency([{10, short}, {3, medium}, {1, giant}]), max_length: 50)

    big =
      list_of(frequency([{10, short}, {1, medium}]), length: (@max_lines - 10)..(@max_lines + 10))

    gen all(
          lines <- frequency([{2, small}, {1, big}]),
          suffix <- member_of(["", "\n", "\n\n\n"])
        ) do
      Enum.join(lines, "\n") <> suffix
    end
  end

  defp notice(out, :head) do
    assert [_, content, first, last, total, note | offset] =
             Regex.run(
               ~r/\A(.*)\n\[truncated: showing lines (\d+)-(\d+) of (\d+)(, line \d+ cut at \d+ bytes)?(?:; read again with offset (\d+))?\]\z/s,
               out
             )

    expected = if last == total, do: [], else: [Integer.to_string(String.to_integer(last) + 1)]
    assert offset == expected
    to_tuple(first, last, total, content, note)
  end

  defp notice(out, :tail) do
    assert [_, first, last, total, note, content] =
             Regex.run(
               ~r/\A\[truncated: showing lines (\d+)-(\d+) of (\d+)(, line \d+ cut at \d+ bytes)?\]\n(.*)\z/s,
               out
             )

    to_tuple(first, last, total, content, note)
  end

  defp to_tuple(f, l, t, c, n),
    do: {String.to_integer(f), String.to_integer(l), String.to_integer(t), c, n}

  @tag :tmp_dir
  test "read_file/1,2 validates UTF-8, byte limits, and file types", %{tmp_dir: dir} do
    at = "é" <> String.duplicate("x", 6)

    cases = [
      {"empty.txt", "", nil, {:ok, ""}},
      {"multi.txt", "héllo wörld €😀", nil, {:ok, "héllo wörld €😀"}},
      {"raw.bin", <<"a", 255, "b">>, nil, {:error, "binary file, 3 bytes"}},
      {"at.txt", at, 8, {:ok, at}},
      {"over.txt", String.duplicate("x", 9), 8, {:error, "over the 8-byte limit"}}
    ]

    for {name, data, max, expected} <- cases do
      path = Path.join(dir, name)
      File.write!(path, data)
      actual = if max, do: Text.read_file(path, max), else: Text.read_file(path)
      assert actual == expected, name
    end

    assert Text.read_file(dir, 8) == {:error, "not a regular file (directory)"}
    assert Text.read_file(Path.join(dir, "missing.txt")) == {:error, "no such file or directory"}
  end

  test "truncate/2,3 enforces limits, offsets, newlines, fixed points, and oversized cuts" do
    lines_2500 = Enum.map_join(1..2500, "\n", &to_string/1)
    at = String.duplicate("x", @max_bytes)
    fixed = String.duplicate("a\n", 2000) <> note("1-2000 of 2001", 2001)
    big = String.duplicate("x", 60_000)
    first = String.duplicate("x", 51_500 - 11) <> "TAIL_MARKER"

    exact = [
      {"short head", Text.truncate("a\nb", :head), "a\nb"},
      {"short tail", Text.truncate("a\nb", :tail), "a\nb"},
      {"offset fits", Text.truncate("a\nb\nc\n", :head, 2), "b\nc"},
      {"at limit head", Text.truncate(at, :head), at},
      {"at limit tail", Text.truncate(at, :tail), at},
      {"fixed point", Text.truncate(fixed, :head), fixed}
    ]

    for {label, actual, expected} <- exact, do: assert(actual == expected, label)

    head_2500 = Text.truncate(lines_2500, :head)
    tail_2500 = Text.truncate(lines_2500, :tail)
    whole = Text.truncate(String.duplicate(String.duplicate("x", 1000) <> "\n", 100), :head)
    big_head = Text.truncate(big <> "\nb", :head)
    big_tail = Text.truncate("a\n" <> big, :tail)
    assert byte_size(whole) <= @max_bytes + 60
    assert byte_size(big_head) < 51_300 and byte_size(big_tail) < 51_300
    refute Text.truncate(first <> "\nline2", :head) =~ "TAIL_MARKER"

    prefixes = [
      {"head 2500", head_2500, "1\n2\n"},
      {"tail 2500", tail_2500, "[truncated: showing lines 501-2500 of 2500]\n501\n"},
      {"at + b", Text.truncate(at <> "\nb", :head), at <> "\n" <> note("1-1 of 2", 2)},
      {"big tail", big_tail, "[truncated: showing lines 2-2 of 2, line 2 cut at 51200 bytes]\n"}
    ]

    for {label, out, pre} <- prefixes, do: assert(String.starts_with?(out, pre), label)

    # Issues #50 and #61: absolute line number, terminator vs blank line, post-UTF-8 byte count.
    last_cut = "\n[truncated: showing lines 3-3 of 3, line 3 cut at 51200 bytes]"
    blanks = Text.truncate("a" <> String.duplicate("\n", 60_000), :head)
    off2 = Text.truncate("a\n" <> first <> "\nline2", :head, 2)
    cut_blank = Text.truncate("a\nb\n" <> big <> "\n\n", :head, 3)

    suffixes = [
      {"head 2500", head_2500, "\n2000\n" <> note("1-2000 of 2500", 2001)},
      {"tail 2500", tail_2500, "\n2500"},
      {"whole line", whole, note("1-51 of 100", 52)},
      {"trailing LF", Text.truncate(lines_2500 <> "\n", :head), note("1-2000 of 2500", 2001)},
      {"blank lines", blanks, note("1-2000 of 60000", 2001)},
      {"big head", big_head, "\n" <> note("1-1 of 2, line 1 cut at 51200 bytes", 2)},
      {"offset 2", off2, "\n" <> note("2-2 of 3, line 2 cut at 51200 bytes", 3)},
      {"last cut", Text.truncate("a\nb\n" <> big, :head, 3), last_cut},
      {"last cut+LF", Text.truncate("a\nb\n" <> big <> "\n", :head, 3), last_cut},
      {"cut+blank", cut_blank, "\n" <> note("3-3 of 4, line 3 cut at 51200 bytes", 4)}
    ]

    for {label, out, suf} <- suffixes, do: assert(String.ends_with?(out, suf), label)

    cut_edges = [
      {"+1 byte", String.duplicate("x", @max_bytes + 1), "line 1 cut at 51200 bytes]"},
      {"euro", String.duplicate("€", 20_000), "line 1 cut at 51198 bytes]"}
    ]

    for {label, input, expected} <- cut_edges, keep <- [:head, :tail] do
      assert Text.truncate(input, keep) =~ expected, "#{label} #{keep}"
    end
  end

  test "invalid UTF-8, cap/3, and multibyte split boundaries (issue #51)" do
    raw = Enum.map_join(1..4000, "\n", fn _ -> :binary.copy(<<255>>, 99) end) <> "\nexit 3"

    for keep <- [:head, :tail] do
      out = Text.truncate(raw, keep)
      assert String.valid?(out) and Helyx.Message.cut_result(out) == out, "repair #{keep}"
    end

    assert Text.truncate(raw, :tail) =~ ~r/\nexit 3$/

    cap_cases = [
      {"ascii exact", "abc", 3, :head, "abc"},
      {"single invalid", <<255>>, 1, :tail, ""},
      {"split head", "a€b", 3, :head, "a"},
      {"split tail", "a€b", 3, :tail, "b"},
      {"interleaved", <<255, ?a, 255, ?b>> <> "c", 4, :head, "ab"},
      {"all invalid", String.duplicate(<<255>>, 10), 5, :tail, ""}
    ]

    for {l, s, m, k, exp} <- cap_cases, do: assert(Text.cap(s, m, k) == exp, l)

    rest = String.duplicate("😀", 1000)

    for pad <- 0..3 do
      shown = String.duplicate("😀", div(@max_bytes - pad, 4))
      expected = "line 1 cut at #{byte_size(shown) + pad} bytes"
      x = String.duplicate("x", pad)
      head_out = Text.truncate(x <> shown <> rest, :head)
      tail_out = Text.truncate(rest <> shown <> x, :tail)
      assert [h, "[truncated:" <> hn] = String.split(head_out, "\n")
      assert h == x <> shown and hn =~ expected
      assert ["[truncated:" <> tn, t] = String.split(tail_out, "\n")
      assert t == shown <> x and tn =~ expected
    end
  end

  defp note(body, off), do: "[truncated: showing lines #{body}; read again with offset #{off}]"
end
