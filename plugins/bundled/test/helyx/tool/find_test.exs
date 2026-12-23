defmodule Helyx.Tool.FindTest do
  use ExUnit.Case, async: true

  alias Helyx.Search
  alias Helyx.Tool.Find

  @moduletag :tmp_dir

  defp run(args, dir) do
    assert {:ok, text} = Find.run(args, dir)
    text
  end

  defp write(dir, name) do
    full = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, "")
  end

  test "validates arguments, bounds, and missing paths", %{tmp_dir: dir} do
    assert {:error, "glob is required"} = Find.run(%{}, dir)
    assert {:error, "glob must be a string"} = Find.run(%{"glob" => 1}, dir)
    assert {:error, "bogus is not an argument"} = Find.run(%{"glob" => "*", "bogus" => 1}, dir)

    for bad <- [
          %{"glob" => String.duplicate("a", Search.max_glob_bytes() + 1)},
          %{"glob" => "*", "limit" => 0},
          %{"glob" => "*", "path" => "missing"}
        ] do
      assert {:error, _} = Find.run(bad, dir)
    end
  end

  test "finds sorted paths, skips build dirs, and enforces limit", %{tmp_dir: dir} do
    for name <- ~w(b.ex a.ex src/c.ex src/d_test.exs), do: write(dir, name)
    File.mkdir_p!(Path.join(dir, "empty"))

    for skipped <- ~w(.git _build deps node_modules target .elixir_ls),
        do: write(dir, "#{skipped}/x.ex")

    assert run(%{"glob" => "*.ex"}, dir) == "a.ex\nb.ex\nsrc/c.ex"
    assert run(%{"glob" => "src/*.ex"}, dir) == "src/c.ex"
    assert run(%{"glob" => "**/*_test.exs"}, dir) == "src/d_test.exs"
    assert run(%{"glob" => "*.rb"}, dir) == "no match"

    assert run(%{"glob" => "*.ex", "limit" => 2}, dir) ==
             "a.ex\nb.ex\n2 of 3 paths shown; 1 more not shown"

    assert {:error, "cannot search a.ex: not a folder"} =
             Find.run(%{"glob" => "*", "path" => "a.ex"}, dir)
  end
end
