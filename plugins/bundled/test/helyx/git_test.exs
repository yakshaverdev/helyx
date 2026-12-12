defmodule Helyx.GitTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Helyx.Git

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "--quiet", "--initial-branch", "main"])
    # `Helyx.Git.commit/3` takes the identity of the repository.
    git!(repo, ["config", "user.name", "t"])
    git!(repo, ["config", "user.email", "t@t"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    File.write!(Path.join(repo, "gone.txt"), "bye\n")
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "--quiet", "-m", "one"])
    %{repo: repo}
  end

  test "an uncommitted diff has the patch and each changed and untracked file", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    File.rm!(Path.join(repo, "gone.txt"))
    File.write!(Path.join(repo, "bin"), <<0, 1, 2>>)
    git!(repo, ["add", "bin"])
    File.write!(Path.join(repo, "new.txt"), "new\n")

    assert {:ok, %{diff: diff, truncated: false, files: files}} = Git.diff(repo, hold: false)
    assert diff =~ "+two"
    refute diff =~ "new.txt"

    assert [
             %{path: "a.txt", status: "modified", added: 1, removed: 0},
             %{path: "bin", status: "added", added: nil, removed: nil},
             %{path: "gone.txt", status: "deleted", added: 0, removed: 1},
             %{path: "new.txt", status: "untracked", added: nil, removed: nil}
           ] = files
  end

  test "a branch diff has the commits since the base", %{repo: repo} do
    git!(repo, ["checkout", "--quiet", "-b", "feature"])
    File.write!(Path.join(repo, "b.txt"), "b\n")
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "--quiet", "-m", "two"])
    File.write!(Path.join(repo, "a.txt"), "dirty\n")

    assert {:ok, %{diff: diff, files: [%{path: "b.txt", status: "added"}]}} =
             Git.diff(repo, scope: "branch", base: "main", hold: false)

    assert diff =~ "+b"
    refute diff =~ "dirty"

    # With no origin and no upstream, the base is HEAD: nothing.
    assert {:ok, %{diff: "", files: []}} = Git.diff(repo, scope: "branch", hold: false)

    assert {:error, "the base must not start with '-'"} =
             Git.diff(repo, scope: "branch", base: "-x")

    assert {:error, _text} = Git.diff(repo, base: "main")
  end

  test "a selected path is literal even if it looks like a Git pattern", %{repo: repo} do
    File.write!(Path.join(repo, "*.txt"), "visible")
    File.write!(Path.join(repo, "private.txt"), "unselected")
    assert {:ok, _} = Git.commit(repo, "literal", paths: ["*.txt"], hold: false)
    assert git!(repo, ["show", "--name-only", "--format=", "HEAD"]) == "*.txt\n"
    assert git!(repo, ["status", "--porcelain"]) =~ "?? private.txt"
  end

  test "commit stages every change, or only the paths", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "changed\n")
    File.write!(Path.join(repo, "c.txt"), "c\n")

    assert {:ok, sha} = Git.commit(repo, "only c", paths: ["c.txt"], hold: false)
    assert sha == repo |> git!(["rev-parse", "HEAD"]) |> String.trim()
    assert git!(repo, ["show", "--name-only", "--format=", "HEAD"]) == "c.txt\n"

    assert {:ok, _sha} = Git.commit(repo, "the rest", hold: false)
    assert git!(repo, ["status", "--porcelain"]) == ""

    assert {:error, "git commit failed" <> _} = Git.commit(repo, "nothing", hold: false)
    assert {:error, "the commit message is empty"} = Git.commit(repo, " ")
    assert {:error, _text} = Git.commit(repo, "m", paths: [])
  end

  test "push sets the upstream on origin, then pushes to it", %{repo: repo, tmp_dir: dir} do
    remote = Path.join(dir, "remote.git")
    git!(dir, ["init", "--quiet", "--bare", remote])
    git!(repo, ["remote", "add", "origin", remote])

    assert {:ok, _output} = Git.push(repo, hold: false)
    assert git!(repo, ["rev-parse", "--abbrev-ref", "@{upstream}"]) == "origin/main\n"

    File.write!(Path.join(repo, "a.txt"), "pushed\n")
    assert {:ok, sha} = Git.commit(repo, "two", hold: false)
    assert {:ok, _output} = Git.push(repo, hold: false)
    assert git!(remote, ["rev-parse", "main"]) == sha <> "\n"
  end

  test "a folder outside a repository fails with the reason" do
    assert {:error, "git diff failed" <> _} = Git.diff("/", hold: false)
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end
end
