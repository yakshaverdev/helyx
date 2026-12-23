defmodule Helyx.GitTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Helyx.Git

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    # `Helyx.Git.commit/3` takes the identity of the repository.
    git!(repo, ~w(init --quiet --initial-branch main))
    git!(repo, ~w(config user.name t))
    git!(repo, ~w(config user.email t@t))
    write_all!(repo, [{"a.txt", "one\n"}, {"gone.txt", "bye\n"}])
    commit_all!(repo, "one")
    %{repo: repo}
  end

  test "diff/2 reports branch, uncommitted, and error cases", %{repo: repo} do
    git!(repo, ~w(checkout --quiet -b feature))
    write_all!(repo, [{"b.txt", "b\n"}])
    commit_all!(repo, "two")
    write_all!(repo, [{"a.txt", "dirty\n"}])

    assert {:ok, %{diff: b_diff, files: [%{path: "b.txt", status: "added"}]}} =
             Git.diff(repo, scope: "branch", base: "main", hold: false)

    assert b_diff =~ "+b" and not (b_diff =~ "dirty")
    assert {:ok, %{diff: "", files: []}} = Git.diff(repo, scope: "branch", hold: false)

    write_all!(repo, [{"a.txt", "one\ntwo\n"}, {"bin", <<0, 1, 2>>}, {"new.txt", "new\n"}])
    File.rm!(Path.join(repo, "gone.txt"))
    git!(repo, ~w(add bin))

    assert {:ok, %{diff: diff, truncated: false, files: files}} = Git.diff(repo, hold: false)
    assert diff =~ "+two" and not (diff =~ "new.txt")

    assert files == [
             %{path: "a.txt", status: "modified", added: 1, removed: 0},
             %{path: "bin", status: "added", added: nil, removed: nil},
             %{path: "gone.txt", status: "deleted", added: 0, removed: 1},
             %{path: "new.txt", status: "untracked", added: nil, removed: nil}
           ]

    errors = [
      {[scope: "branch", base: "-x"], "the base must not start with '-'"},
      {[base: "main"], "a base needs the scope branch"}
    ]

    for {opts, msg} <- errors, do: assert(Git.diff(repo, opts) == {:error, msg}, inspect(opts))
    assert {:error, "git diff failed" <> _} = Git.diff("/", hold: false)
  end

  test "commit/3 and push/2 stage literal/all paths, reject bad args, and push", %{
    repo: repo,
    tmp_dir: dir
  } do
    files = [{"*.txt", "visible"}, {"private.txt", "unselected"}, {"a.txt", "changed\n"}]
    write_all!(repo, files)

    assert {:ok, sha} = Git.commit(repo, "literal", paths: ["*.txt"], hold: false)
    assert sha == repo |> git!(~w(rev-parse HEAD)) |> String.trim()
    assert git!(repo, ~w(show --name-only --format= HEAD)) == "*.txt\n"
    assert git!(repo, ~w(status --porcelain)) =~ "?? private.txt"

    assert {:ok, _sha} = Git.commit(repo, "the rest", hold: false)
    assert git!(repo, ~w(status --porcelain)) == ""

    assert {:error, "git commit failed" <> _} = Git.commit(repo, "nothing", hold: false)
    assert Git.commit(repo, " ") == {:error, "the commit message is empty"}

    assert Git.commit(repo, "m", paths: []) ==
             {:error, "the paths are empty: leave them out to commit every change"}

    remote = Path.join(dir, "remote.git")
    git!(dir, ["init", "--quiet", "--bare", remote])
    git!(repo, ["remote", "add", "origin", remote])

    assert {:ok, _output} = Git.push(repo, hold: false)
    assert git!(repo, ~w(rev-parse --abbrev-ref @{upstream})) == "origin/main\n"

    write_all!(repo, [{"a.txt", "pushed\n"}])
    assert {:ok, pushed_sha} = Git.commit(repo, "two", hold: false)
    assert {:ok, _output} = Git.push(repo, hold: false)
    assert git!(remote, ~w(rev-parse main)) == pushed_sha <> "\n"

    # Empty or blank working directories are rejected instead of expanding to the server's cwd.
    for bad <- ["", "   "] do
      assert {:error, "working directory is required"} = Git.diff(bad, hold: false)
      assert {:error, "working directory is required"} = Git.commit(bad, "msg", hold: false)
      assert {:error, "working directory is required"} = Git.push(bad, hold: false)
    end
  end

  defp commit_all!(repo, msg) do
    git!(repo, ~w(add -A))
    git!(repo, ["commit", "--quiet", "-m", msg])
  end

  defp write_all!(dir, files) do
    for {f, d} <- files, do: File.write!(Path.join(dir, f), d)
  end

  defp git!(dir, args) do
    cmd = ["-c", "user.name=t", "-c", "user.email=t@t" | args]
    {out, 0} = System.cmd("git", cmd, cd: dir, stderr_to_stdout: true)
    out
  end
end
