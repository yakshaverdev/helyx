defmodule Helyx.Tool.GrepTest do
  use ExUnit.Case, async: true

  alias Helyx.Message
  alias Helyx.Search
  alias Helyx.Tool.Grep

  @moduletag :tmp_dir

  defp run(args, dir) do
    assert {:ok, text} = Grep.run(args, dir)
    text
  end

  defp write(dir, name, content) do
    full = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, content)
    full
  end

  test "counts discarded matches across many chunks with a one-line limit", %{tmp_dir: dir} do
    write(dir, "many", String.duplicate("hit\n", 100_000))

    assert run(%{"pattern" => "hit", "limit" => 1}, dir) ==
             "many:1:hit\n1 of 100000 lines shown; 99999 more not shown"
  end

  test "validates required, typed, and bounded arguments", %{tmp_dir: dir} do
    assert {:error, "pattern is required"} = Grep.run(%{}, dir)
    assert {:error, "pattern must be a string"} = Grep.run(%{"pattern" => 1}, dir)
    assert {:error, "bogus is not an argument"} = Grep.run(%{"pattern" => "a", "bogus" => 1}, dir)

    assert {:error, _} =
             Grep.run(%{"pattern" => String.duplicate("a", Search.max_pattern_bytes() + 1)}, dir)

    assert {:error, _} = Grep.run(%{"pattern" => "a", "context" => -1}, dir)
    assert {:error, _} = Grep.run(%{"pattern" => "a", "limit" => 0}, dir)
  end

  test "matches are grouped by file in sorted path order", %{tmp_dir: dir} do
    write(dir, "b.txt", "one hit\nno\nhit two\n")
    write(dir, "a.txt", "hit\n")
    write(dir, "z/c.txt", "hit\n")

    assert run(%{"pattern" => "hit"}, dir) ==
             "a.txt:1:hit\nb.txt:1:one hit\nb.txt:3:hit two\nz/c.txt:1:hit"
  end

  test "supports ignore_case, glob, context, single file, and skip list", %{tmp_dir: dir} do
    write(dir, "a.ex", "before\nHIT\nafter\n")
    write(dir, "b.txt", "hit\n")
    write(dir, "src/c.ex", "hit\n")
    write(dir, "_build/d.ex", "hit\n")
    write(dir, "deps/e.ex", "hit\n")

    assert run(%{"pattern" => "hit", "glob" => "*.ex"}, dir) == "src/c.ex:1:hit"

    assert run(%{"pattern" => "hit", "ignore_case" => true, "glob" => "*.ex"}, dir) ==
             "a.ex:2:HIT\nsrc/c.ex:1:hit"

    assert run(%{"pattern" => "HIT", "path" => "a.ex", "context" => 1}, dir) ==
             "a.ex-1-before\na.ex:2:HIT\na.ex-3-after"

    assert run(%{"pattern" => "nothing"}, dir) == "no match"
  end

  test "caps results by limit, line length, and result budget", %{tmp_dir: dir} do
    write(dir, "a.txt", Enum.map_join(1..5, "\n", &"hit #{&1}") <> "\n")
    assert run(%{"pattern" => "hit", "limit" => 2}, dir) =~ "2 of 5 lines shown; 3 more not shown"

    write(dir, "long.txt", String.duplicate("x", Search.max_line_bytes() + 50) <> "\n")
    out = run(%{"pattern" => "xxx", "path" => "long.txt"}, dir)
    assert String.ends_with?(out, "…")
    assert byte_size(out) <= Message.max_result_bytes()
  end

  test "rejects missing paths, devices, and invalid regex", %{tmp_dir: dir} do
    assert {:error, _} = Grep.run(%{"pattern" => "hit", "path" => "missing.txt"}, dir)
    assert {:error, _} = Grep.run(%{"pattern" => "hit", "path" => "/dev/null"}, dir)
    assert {:error, _} = Grep.run(%{"pattern" => "[unclosed"}, dir)
  end
end
