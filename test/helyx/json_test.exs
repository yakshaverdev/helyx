defmodule Helyx.JSONTest do
  use ExUnit.Case, async: true

  test "enforces the 100-digit integer limit and rejects trailing non-whitespace bytes" do
    max_ok = String.duplicate("9", 100)
    assert {:ok, int} = Helyx.JSON.decode(max_ok)
    assert int == String.to_integer(max_ok)
    assert {:ok, neg} = Helyx.JSON.decode("-" <> max_ok)
    assert neg == -int

    for digits <- [101, 311, 1_024] do
      raw = String.duplicate("9", digits)
      assert Helyx.JSON.decode(raw) == {:error, {:integer_too_large, digits}}
      assert Helyx.JSON.decode("-" <> raw) == {:error, {:integer_too_large, digits}}
      assert Helyx.JSON.decode(~s({"n":#{raw}})) == {:error, {:integer_too_large, digits}}
    end

    assert {:ok, %{"a" => [1]}} = Helyx.JSON.decode(~s({"a":[1]}  \n\t))
    assert {:error, {:trailing_bytes, _}} = Helyx.JSON.decode(~s({"a":1} x))
    assert {:error, _reason} = Helyx.JSON.decode("{")
  end
end
