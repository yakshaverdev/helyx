defmodule Helyx.UIBlockTest do
  use ExUnit.Case, async: true

  alias Helyx.UIBlock

  @max 65_536

  defp encoded(block), do: byte_size(JSON.encode!(block))

  # A block whose JSON encode is exactly `bytes`, padded with `char` in a field.
  defp block_of(bytes, char) do
    base = %{"kind" => "table", "text" => "t", "rows" => ""}
    per = encoded(char) - 2
    pad = div(bytes - encoded(base), per)
    block = %{base | "rows" => String.duplicate(char, pad)}
    %{block | "rows" => block["rows"] <> String.duplicate("a", bytes - encoded(block))}
  end

  test "check/1 accepts valid envelopes and 100-digit integers unchanged" do
    ok = 10 ** 100 - 1

    for {label, block} <- [
          {"minimal", %{"kind" => "form", "text" => "2 questions"}},
          {"64-byte kind", %{"kind" => String.duplicate("a", 64), "text" => ""}},
          {"alnum_ kind", %{"kind" => "a_1", "text" => ""}},
          {"boolean cut", %{"kind" => "a", "text" => "", "cut" => true}},
          {"100-digit int", %{"kind" => "a", "text" => "", "n" => ok}},
          {"-100-digit int", %{"kind" => "a", "text" => "", "n" => -ok}}
        ] do
      assert UIBlock.check(block) == {:ok, block}, label
    end
  end

  test "check/1 rejects invalid envelopes, non-JSON values, bad UTF-8, and >100-digit integers" do
    big = 10 ** 100
    pad = String.duplicate("a", 70_000)

    for {label, input} <- [
          {"65-byte kind", %{"kind" => String.duplicate("a", 65), "text" => ""}},
          {"empty kind", %{"kind" => "", "text" => ""}},
          {"uppercase kind", %{"kind" => "Diff", "text" => ""}},
          {"dash kind", %{"kind" => "a-b", "text" => ""}},
          {"non-ASCII kind", %{"kind" => "é", "text" => ""}},
          {"missing text", %{"kind" => "a"}},
          {"non-string text", %{"kind" => "a", "text" => 1}},
          {"string cut", %{"kind" => "a", "text" => "", "cut" => "yes"}},
          {"nil cut", %{"kind" => "a", "text" => "", "cut" => nil}},
          {"list", []},
          {"string", "x"},
          {"atom keys", %{kind: "a", text: ""}},
          {"int key", %{"kind" => "a", "text" => "", 1 => 2}},
          {"tuple", %{"kind" => "a", "text" => "", "x" => {1}}},
          {"atom", %{"kind" => "a", "text" => "", "x" => :atom}},
          {"improper list", %{"kind" => "a", "text" => "", "x" => [1 | 2]}},
          {"struct", %{"kind" => "a", "text" => "", "x" => ~D[2026-01-01]}},
          {"nested pid", %{"kind" => "a", "text" => "", "x" => %{"y" => self()}}},
          {"bad UTF-8 text", %{"kind" => "a", "text" => <<0xFF>>}},
          {"bad UTF-8 in list", %{"kind" => "a", "text" => "", "x" => [<<0xC3>>]}},
          {"bad UTF-8 key", %{"kind" => "a", "text" => "", <<0xFF>> => 1}},
          {"bad UTF-8 past bound", %{"kind" => "a", "text" => "", "pad" => pad <> <<0xFF>>}},
          {"101-digit int", %{"kind" => "a", "text" => "", "n" => big}},
          {"-101-digit int", %{"kind" => "a", "text" => "", "n" => -big}},
          {"nested big int", %{"kind" => "a", "text" => "", "n" => [%{"m" => [big]}]}},
          {"big int past bound", %{"kind" => "a", "text" => "", "pad" => pad, "n" => big}}
        ] do
      assert UIBlock.check(input) == :error, label
    end
  end

  test "check/1 keeps blocks at the byte bound and cuts blocks over it" do
    expected_cut = %{"kind" => "table", "text" => "t", "cut" => true}

    for char <- ["a", "é", "\"", "\n", <<1>>, "…"] do
      label = inspect(char)
      at = block_of(@max, char)
      assert encoded(at) == @max, label
      assert UIBlock.check(at) == {:ok, at}, label

      over = block_of(@max + 1, char)
      assert encoded(over) == @max + 1, label
      assert UIBlock.check(over) == {:ok, expected_cut}, label
    end
  end

  test "check/1 cuts long text within the bound, keeping start, end, and UTF-8 validity" do
    for char <- ["a", "é", "\"", "\n", <<1>>, "…", "😀"] do
      label = inspect(char)
      text = "START" <> String.duplicate(char, 200_000) <> "END"
      {:ok, cut} = UIBlock.check(%{"kind" => "diff", "text" => text, "x" => 1})

      assert cut["cut"] == true, label
      assert Enum.sort(Map.keys(cut)) == ["cut", "kind", "text"], label
      assert encoded(cut) <= @max and encoded(cut) > @max - 30, label
      assert String.valid?(cut["text"]), label

      notice = ~r/\A\[cut to \d+ of #{byte_size(text)} bytes, start and end kept\]\nSTART/
      assert cut["text"] =~ notice, label
      assert String.ends_with?(cut["text"], "END"), label
      assert String.contains?(cut["text"], "\n[… cut …]\n"), label
      assert UIBlock.check(cut) == {:ok, cut}, label
    end

    kind = String.duplicate("z", 64)
    text = String.duplicate(<<1>>, 100_000)
    {:ok, cut} = UIBlock.check(%{"kind" => kind, "text" => text})
    assert encoded(cut) <= @max, "64-byte kind with long control-char text"
  end

  test "key?/1 and envelope?/1 validate event keys and block envelopes" do
    for {label, key, expected} <- [
          {"1 byte", "a", true},
          {"64 UTF-8 bytes", String.duplicate("é", 32), true},
          {"65 UTF-8 bytes", String.duplicate("é", 32) <> "a", false},
          {"empty", "", false},
          {"invalid UTF-8", <<0xFF>>, false},
          {"non-binary", :a, false}
        ] do
      assert UIBlock.key?(key) == expected, label
    end

    for {label, map, expected} <- [
          {"valid with extra", %{"kind" => "form", "text" => "x", "questions" => []}, true},
          {"missing kind/text", %{"questions" => []}, false},
          {"non-bool cut", %{"kind" => "form", "text" => "x", "cut" => 1}, false}
        ] do
      assert UIBlock.envelope?(map) == expected, label
    end
  end
end
