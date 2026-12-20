defmodule CodingAgent.FilesTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias CodingAgent.Files

  describe "tree/2 in a git repository" do
    setup %{tmp_dir: dir} do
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
      %{repo: repo}
    end

    test "lists tracked and untracked files and respects .gitignore", %{repo: repo} do
      assert {:ok, %{entries: entries, truncated: false}} = Files.tree(repo)

      assert [
               %{path: ".gitignore", type: "file"},
               %{path: "lib/a.ex", type: "file", size: 2},
               %{path: "tracked.txt", type: "file", size: 4},
               %{path: "untracked.txt", type: "file"}
             ] = entries
    end

    test "lists a prefix alone and rejects one outside the root", %{repo: repo} do
      assert {:ok, %{entries: [%{path: "lib/a.ex"}]}} = Files.tree(repo, prefix: "lib")
      assert {:error, :outside_root} = Files.tree(repo, prefix: "../")
      assert {:error, :not_directory} = Files.tree(repo, prefix: "tracked.txt")
    end

    test "truncates at max_entries", %{repo: repo} do
      assert {:ok, %{entries: [%{path: ".gitignore"}, %{path: "lib/a.ex"}], truncated: true}} =
               Files.tree(repo, max_entries: 2)
    end
  end

  describe "tree/2 outside git" do
    # The tmp dir of a test is inside this repository: the walk needs a root outside any.
    setup do
      root = Path.join(System.tmp_dir!(), "helyx-files-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(root) end)

      for path <-
            ~w(b.txt a/one.txt a/two.txt .git/HEAD node_modules/x/i.js target/debug/o deps/d/m.ex) do
        write!(root, path, "x")
      end

      %{root: root}
    end

    test "skips VCS and build directories", %{root: root} do
      assert {:ok, %{entries: entries, truncated: false}} = Files.tree(root)
      assert Enum.map(entries, & &1.path) == ["a/one.txt", "a/two.txt", "b.txt"]
    end

    test "truncates at max_entries", %{root: root} do
      assert {:ok, %{entries: entries, truncated: true}} = Files.tree(root, max_entries: 2)
      assert Enum.map(entries, & &1.path) == ["a/one.txt", "a/two.txt"]
    end
  end

  describe "read/3" do
    setup %{tmp_dir: dir} do
      root = Path.join(dir, "root")
      File.mkdir_p!(root)
      File.write!(Path.join(dir, "secret.txt"), "secret")
      %{root: root, dir: dir}
    end

    test "reads a text file", %{root: root} do
      write!(root, "sub/hello.txt", "hello\n")

      assert {:ok,
              %{
                path: "sub/hello.txt",
                binary: false,
                size: 6,
                content: "hello\n",
                truncated: false
              }} = Files.read(root, "sub/hello.txt")
    end

    test "truncates at a UTF-8 boundary", %{root: root} do
      # "é" is two bytes: a cap of 4 splits the second one.
      write!(root, "u.txt", "aéé")

      assert {:ok, %{content: "aé", truncated: true, size: 5}} =
               Files.read(root, "u.txt", max_bytes: 4)
    end

    test "detects a binary file", %{root: root} do
      write!(root, "b.bin", <<1, 2, 0, 3>>)

      assert {:ok, %{binary: true, content: nil, size: 4, truncated: false}} =
               Files.read(root, "b.bin")
    end

    test "rejects paths outside the root", %{root: root, dir: dir} do
      File.ln_s!(Path.join(dir, "secret.txt"), Path.join(root, "abs"))
      File.ln_s!("../secret.txt", Path.join(root, "rel"))

      for path <- [
            "../secret.txt",
            "a/../../secret.txt",
            Path.join(dir, "secret.txt"),
            "abs",
            "rel"
          ] do
        assert {:error, :outside_root} = Files.read(root, path), path
      end
    end

    test "follows a symlink that stays inside the root", %{root: root} do
      write!(root, "real.txt", "in")
      File.ln_s!("real.txt", Path.join(root, "link"))
      assert {:ok, %{content: "in"}} = Files.read(root, "link")
    end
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
