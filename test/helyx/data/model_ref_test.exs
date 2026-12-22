defmodule Helyx.ModelRefTest do
  use ExUnit.Case, async: true

  alias Helyx.ModelRef

  test "parse/1 and to_string/1 split at the first slash and accept valid refs" do
    # Blank-rendering chars outside category C are accepted by design.
    invisible =
      for ch <- ["\u3164", "\u2800", "\uFE0F", "\u034F"] do
        {"non-C #{inspect(ch)}", "p/a#{ch}b", "p", "a#{ch}b"}
      end

    base = [
      {"multi-slash", "a/b/c", "a", "b/c"},
      {"256 ASCII", "p/" <> String.duplicate("m", 254), "p", String.duplicate("m", 254)},
      {"256 UTF-8", "p/" <> String.duplicate("é", 127), "p", String.duplicate("é", 127)}
    ]

    for {label, input, provider, model} <- base ++ invisible do
      expected = %ModelRef{provider: provider, model: model}
      assert ModelRef.parse(input) == {:ok, expected}, label
      assert ModelRef.to_string(expected) == input, label
    end
  end

  test "parse/1 rejects missing parts, >256 bytes, invalid UTF-8, whitespace, and category C" do
    over_ascii = "p/" <> String.duplicate("m", 255)
    over_utf8 = "p/" <> String.duplicate("é", 128)
    parts = ["", "a", "a/", "/b", "/"]
    chars = [<<"p/", 255>>, "p/a b", "p/a\n", "p/\e]0;x", "p/a\u200Bb", " p/a", "p/a\u00A0b"]

    for {group, inputs} <- [parts: parts, size: [over_ascii, over_utf8], chars: chars],
        bad <- inputs do
      label = "#{group}: #{inspect(bad)}"
      assert ModelRef.parse(bad) == {:error, {:invalid_model_ref, bad}}, label
    end
  end
end
