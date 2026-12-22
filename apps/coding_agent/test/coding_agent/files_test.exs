defmodule CodingAgent.FilesTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias CodingAgent.Files

  test "tree/2 in git respects .gitignore, prefixes, and max_entries", %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "--quiet", "--initial-branch", "main"])
    write!(repo, ".gitignore", "ignored.log\nbuild/\n")
    write!(repo, "tracked.txt", "one\n")
    write!(repo, "lib/a.ex", "a\n")
    git!(repo, ["add", "-A"])
    write!(repo, "untracked.txt", "new\n")
    write!(repo, "ignored.log", "log\n")
    write!(repo, "build/out.bin", "out\n")

    assert {:ok, %{entries: entries, truncated: false}} = Files.tree(repo)
    assert Enum.map(entries, & &1.path) == ~w(.gitignore lib/a.ex tracked.txt untracked.txt)
    assert Enum.all?(entries, &(&1.type == "file"))
    assert Enum.map(Enum.slice(entries, 1..2), & &1.size) == [2, 4]

    assert {:ok, %{entries: [%{path: "lib/a.ex"}]}} = Files.tree(repo, prefix: "lib")
    assert Files.tree(repo, prefix: "../") == {:error, :outside_root}
    assert Files.tree(repo, prefix: "tracked.txt") == {:error, :not_directory}

    assert {:ok, %{entries: [%{path: ".gitignore"}, %{path: "lib/a.ex"}], truncated: true}} =
             Files.tree(repo, max_entries: 2)
  end

  test "tree/2 outside git skips VCS/build directories and truncates at max_entries" do
    # The test tmp_dir is inside this repo; walk/3 needs a root outside any git tree.
    root = Path.join(System.tmp_dir!(), "helyx-files-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    paths = ~w(b.txt a/one.txt a/two.txt .git/HEAD node_modules/x/i.js target/debug/o deps/d/m.ex)
    for path <- paths, do: write!(root, path, "x")

    assert {:ok, %{entries: entries, truncated: false}} = Files.tree(root)
    assert Enum.map(entries, & &1.path) == ["a/one.txt", "a/two.txt", "b.txt"]

    assert {:ok, %{entries: cut, truncated: true}} = Files.tree(root, max_entries: 2)
    assert Enum.map(cut, & &1.path) == ["a/one.txt", "a/two.txt"]
  end

  test "read/3 reads text, UTF-8-capped, binary, in-root symlinks, and rejects escapes",
       %{tmp_dir: dir} do
    root = Path.join(dir, "root")
    File.mkdir_p!(root)
    File.write!(Path.join(dir, "secret.txt"), "secret")
    write!(root, "sub/hello.txt", "hello\n")
    # "é" is two bytes: a cap of 4 splits the second one.
    write!(root, "u.txt", "aéé")
    write!(root, "b.bin", <<1, 2, 0, 3>>)
    write!(root, "real.txt", "in")
    File.ln_s!("real.txt", Path.join(root, "link"))
    File.ln_s!(Path.join(dir, "secret.txt"), Path.join(root, "abs"))
    File.ln_s!("../secret.txt", Path.join(root, "rel"))

    assert {:ok, f} = Files.read(root, "sub/hello.txt")
    assert {f.path, f.binary, f.size} == {"sub/hello.txt", false, 6}
    assert {f.content, f.truncated} == {"hello\n", false}

    assert {:ok, %{content: "aé", truncated: true, size: 5}} =
             Files.read(root, "u.txt", max_bytes: 4)

    assert {:ok, %{binary: true, content: nil, size: 4, truncated: false}} =
             Files.read(root, "b.bin")

    assert {:ok, %{content: "in"}} = Files.read(root, "link")

    escapes = ["../secret.txt", "a/../../secret.txt", Path.join(dir, "secret.txt"), "abs", "rel"]
    for path <- escapes, do: assert(Files.read(root, path) == {:error, :outside_root}, path)
  end

  defp write!(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp git!(repo, args) do
    {_out, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
  end
end
