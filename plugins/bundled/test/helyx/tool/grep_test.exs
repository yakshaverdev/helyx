defmodule Helyx.Tool.GrepTest do
  use ExUnit.Case, async: true

  alias Helyx.{Message, Search}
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
  end

  test "validates arguments, paths, devices, and regexes", %{tmp_dir: dir} do
    assert {:error, "pattern is required"} = Grep.run(%{}, dir)
    assert {:error, "pattern must be a string"} = Grep.run(%{"pattern" => 1}, dir)
    assert {:error, "bogus is not an argument"} = Grep.run(%{"pattern" => "a", "bogus" => 1}, dir)

    for bad <- [
          %{"pattern" => String.duplicate("a", Search.max_pattern_bytes() + 1)},
          %{"pattern" => "a", "context" => -1},
          %{"pattern" => "a", "limit" => 0},
          %{"pattern" => "hit", "path" => "missing.txt"},
          %{"pattern" => "hit", "path" => "/dev/null"},
          %{"pattern" => "[unclosed"}
        ] do
      assert {:error, _} = Grep.run(bad, dir)
    end
  end

  test "groups sorted matches, filters, skips, and caps output", %{tmp_dir: dir} do
    write(dir, "b.txt", "one hit\nno\nhit two\n")
    write(dir, "a.ex", "before\nHIT\nafter\n")
    for name <- ~w(a.txt z/c.ex _build/d.ex deps/e.ex), do: write(dir, name, "hit\n")

    for {args, expected} <- [
          {%{"pattern" => "hit"}, "a.txt:1:hit\nb.txt:1:one hit\nb.txt:3:hit two\nz/c.ex:1:hit"},
          {%{"pattern" => "hit", "glob" => "*.ex"}, "z/c.ex:1:hit"},
          {%{"pattern" => "hit", "ignore_case" => true, "glob" => "*.ex"},
           "a.ex:2:HIT\nz/c.ex:1:hit"},
          {%{"pattern" => "HIT", "path" => "a.ex", "context" => 1},
           "a.ex-1-before\na.ex:2:HIT\na.ex-3-after"},
          {%{"pattern" => "nothing"}, "no match"}
        ] do
      assert run(args, dir) == expected
    end

    # Multi-chunk discard counting across 100k matches under tight limits.
    write(dir, "sub/many", String.duplicate("hit\n", 100_000))

    assert run(%{"pattern" => "hit", "path" => "sub", "limit" => 1}, dir) ==
             "sub/many:1:hit\n1 of 100000 lines shown; 99999 more not shown"

    assert run(%{"pattern" => "hit", "path" => "sub", "limit" => 2}, dir) ==
             "sub/many:1:hit\nsub/many:2:hit\n2 of 100000 lines shown; 99998 more not shown"

    write(dir, "long.txt", String.duplicate("x", Search.max_line_bytes() + 50) <> "\n")
    out = run(%{"pattern" => "xxx", "path" => "long.txt"}, dir)
    assert String.ends_with?(out, "…")
    assert byte_size(out) <= Message.max_result_bytes()
  end
end
