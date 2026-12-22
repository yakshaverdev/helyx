defmodule Helyx.MessageTest do
  use ExUnit.Case, async: true

  alias Helyx.Message

  @max 65_536

  test "cap_integers/1 and big_integer?/1 match only integers over 100 digits at any depth" do
    at = 10 ** 100 - 1
    over = 10 ** 100
    marker = "integer of more than 100 digits removed"

    small = [
      %{"under" => 10 ** 99 - 1, at => "key", "a" => at, "b" => -at, "c" => 1.0e300},
      ["é", nil, [], {1, 2}, ~D[2026-09-19], self()]
    ]

    nested = %{"a" => over, "b" => [1, [-over], %{"c" => at}]}
    nested_capped = %{"a" => marker, "b" => [1, [marker], %{"c" => at}]}
    structs = [%Date{year: over, month: 1, day: 1}, %Duration{second: -over}]

    for {label, input, expected, big?} <- [
          {"within 100 digits", small, small, false},
          {"negative over", -over, marker, true},
          {"map key", %{over => 1}, %{marker => 1}, true},
          {"nested map/list", nested, nested_capped, true},
          {"tuple", {over, 1}, {marker, 1}, true},
          {"improper list", [1 | over], [1 | marker], true},
          {"structs", structs, [marker, marker], true}
        ] do
      assert Message.cap_integers(input) == expected, label
      assert Message.big_integer?(input) == big?, label
    end
  end

  test "resume_id?/1 accepts valid UTF-8 of 1 to 256 bytes" do
    for {label, id, expected} <- [
          {"1 byte", "a", true},
          {"256 bytes", String.duplicate("a", 256), true},
          {"empty", "", false},
          {"257 bytes", String.duplicate("a", 257), false},
          {"invalid UTF-8", <<255>>, false}
        ] do
      assert Message.resume_id?(id) == expected, label
    end
  end

  test "cut_result/1 keeps valid text up to 65_536 bytes and cuts longer text evenly" do
    at = String.duplicate("x", @max)
    assert Message.cut_result(at) == at

    over = Message.cut_result(String.duplicate("x", @max + 1))
    assert byte_size(over) <= @max
    assert over =~ ~r/\A\[cut to \d+ of 65537 bytes, start and end kept\]\n/

    text = "first line\n" <> String.duplicate("x", 200_000) <> "\nexit 3"
    cut = Message.cut_result(text)

    assert byte_size(cut) <= @max
    assert [notice, "first line", head, "[… cut …]", tail, "exit 3"] = String.split(cut, "\n")
    kept_head = byte_size("first line\n" <> head)
    kept_tail = byte_size(tail <> "\nexit 3")
    kept = kept_head + kept_tail
    assert notice == "[cut to #{kept} of #{byte_size(text)} bytes, start and end kept]"
    assert head =~ ~r/^x+$/ and tail =~ ~r/^x+$/
    assert abs(kept_head - kept_tail) <= 1
    assert Message.cut_result(cut) == cut
  end

  test "cut_result/1 drops split runes cleanly and repairs invalid UTF-8 before cutting" do
    emoji = String.duplicate("😀", 20_000)

    for pad <- 0..3 do
      label = "pad=#{pad}"
      text = String.duplicate("x", pad) <> emoji <> String.duplicate("y", pad)
      cut = Message.cut_result(text)
      assert String.valid?(cut), label
      assert byte_size(cut) <= @max, label
      assert String.ends_with?(cut, "😀" <> String.duplicate("y", pad)), label
      assert Message.cut_result(cut) == cut, label
    end

    repaired = Message.cut_result(:binary.copy(<<255>>, 60_000))
    assert String.valid?(repaired)
    assert byte_size(repaired) <= @max

    assert repaired =~
             ~r/^\[cut to \d+ of 180000 bytes, start and end kept\]\n\x{FFFD}+\n\[… cut …\]\n\x{FFFD}+$/u
  end

  test "bytes/1 counts text, thinking, and the JSON arguments of a tool call" do
    call = %Message.ToolCall{id: "c", name: "bash", arguments: %{"cmd" => "ls"}}

    message = %Message{
      role: :assistant,
      content: [%Message.Text{text: "ab"}, %Message.Thinking{thinking: "cd"}, call]
    }

    assert Message.bytes(message) ==
             2 + 2 + byte_size("bash") + byte_size(JSON.encode!(call.arguments))
  end
end
