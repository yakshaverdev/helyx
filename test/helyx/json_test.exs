defmodule Helyx.JSONTest do
  use ExUnit.Case, async: true

  test "enforces the Elixir 1.20.5+ default 310-digit integer limit without raising" do
    max_ok = String.duplicate("9", 310)
    assert {:ok, int} = Helyx.JSON.decode(max_ok)
    assert int == String.to_integer(max_ok)
    assert {:ok, neg} = Helyx.JSON.decode("-" <> max_ok)
    assert neg == -int

    for digits <- [311, 1_024, 1_025] do
      raw = String.duplicate("9", digits)
      assert Helyx.JSON.decode(raw) == {:error, {:integer_too_large, digits}}
      assert Helyx.JSON.decode("-" <> raw) == {:error, {:integer_too_large, digits}}
      assert Helyx.JSON.decode(raw, :unique_keys) == {:error, {:integer_too_large, digits}}
    end

    assert {:ok, %{"n" => ^int}} = Helyx.JSON.decode(~s({"n":#{max_ok}}), :unique_keys)
  end

  test "other text decodes or fails as with JSON.decode/1" do
    assert {:ok, %{"a" => [1]}} = Helyx.JSON.decode(~s({"a":[1]}))
    assert {:error, _reason} = Helyx.JSON.decode("{")
  end

  describe "decode/2 with :unique_keys" do
    test "an object with a repeated key, at any depth, is an error" do
      for text <- [~s({"a":1,"a":2}), ~s({"a":{"b":1,"b":1}}), ~s([{"c":{"a":1,"a":2}}])] do
        assert Helyx.JSON.decode(text, :unique_keys) == {:error, :duplicate_key}
      end
    end

    test "other text decodes or fails as with decode/1" do
      assert Helyx.JSON.decode(~s({"a":1,"b":{"a":2}}), :unique_keys) ==
               {:ok, %{"a" => 1, "b" => %{"a" => 2}}}

      assert Helyx.JSON.decode(~s([{"a":1},{"a":2}]), :unique_keys) ==
               {:ok, [%{"a" => 1}, %{"a" => 2}]}

      for text <- ["{", ~s({"a":1} x)] do
        assert Helyx.JSON.decode(text, :unique_keys) == Helyx.JSON.decode(text)
      end
    end
  end
end
