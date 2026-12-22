defmodule Helyx.ToolTest do
  # Name rule of `Helyx.Tool.specs/2`: 1 to 52 bytes of `A-Z`, `a-z`, `0-9`, `_`, and `-`.
  use ExUnit.Case, async: true

  import Helyx.Test.SessionCase, only: [start_core: 1]

  defmodule Named do
    @moduledoc false
    @behaviour Helyx.Tool
    def name, do: Process.get({__MODULE__, :name})
    def description, do: "d"
    def parameters, do: %{"type" => "object"}
    def run(_args, _cwd), do: {:ok, ""}
  end

  @label inspect(Named)

  setup do
    %{core: start_core([Helyx.Test.Provider, Named])}
  end

  defp specs(core, name) do
    Process.put({Named, :name}, name)
    Helyx.Tool.specs(core)
  end

  test "accepts 1 to 52 bytes of ASCII letters, digits, _ and -", %{core: core} do
    valid = ~w(a Z 0 _ - read memory_write single-a AZaz09_-) ++ [String.duplicate("x", 52)]

    for name <- valid do
      assert match?({:ok, [{Named, %{name: ^name}}]}, specs(core, name)), inspect(name)
    end
  end

  test "rejects invalid length, character, UTF-8, and non-string tool names", %{core: core} do
    # `"a\n"` checks `\z` end anchoring; 26 x 2-byte `"é"` is 52 bytes but non-ASCII.
    disallowed =
      for char <- [" ", ".", "/", ":", "@", "+", "=", "\n", "\t", <<0>>, "\"", "é", "名", "😀"],
          name <- [char, "a" <> char, char <> "a", "a" <> char <> "b"],
          do: name

    invalid =
      ["", String.duplicate("x", 53), String.duplicate("é", 26), <<"a", 255>>, <<255>>] ++
        [:read, nil, ~c"read", 1] ++ disallowed

    for name <- invalid do
      assert specs(core, name) == {:error, {:bad_tool_spec, @label}}, inspect(name)
    end
  end
end
