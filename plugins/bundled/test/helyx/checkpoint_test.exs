defmodule Helyx.CheckpointTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag :integration

  alias Helyx.Checkpoint

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "--quiet", "--initial-branch", "main"])
    git!(repo, ["config", "user.name", "t"])
    git!(repo, ["config", "user.email", "t@t"])
    write(repo, ".gitignore", "*.log\n")
    write(repo, "a.txt", "one\n")
    write(repo, "b.txt", "bee\n")
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "--quiet", "-m", "one"])
    %{repo: repo}
  end

  test "restore refuses an oversized deletion list before changing any path", %{repo: repo} do
    assert {:ok, _} = Checkpoint.capture(repo, "s", "t", hold: false)
    paths = for i <- 1..1200, do: String.duplicate("x", 220) <> Integer.to_string(i)
    Enum.each(paths, &write(repo, &1, "extra"))
    assert {:error, "too many paths" <> _} = Checkpoint.restore(repo, "s", "t", hold: false)
    assert Enum.all?(paths, &File.exists?(Path.join(repo, &1)))
  end

  test "capture keeps the index and HEAD, and snapshots tracked and untracked files", %{
    repo: repo
  } do
    head = git!(repo, ["rev-parse", "HEAD"])
    write(repo, "a.txt", "staged\n")
    git!(repo, ["add", "a.txt"])
    write(repo, "a.txt", "work\n")
    write(repo, "new.txt", "new\n")
    write(repo, "debug.log", "noise\n")
    status = git!(repo, ["status", "--porcelain"])

    assert {:ok, %{ref: "refs/helyx/checkpoints/s1/t1" = ref, sha: sha}} =
             Checkpoint.capture(repo, "s1", "t1", hold: false)

    assert git!(repo, ["rev-parse", "HEAD"]) == head
    assert git!(repo, ["status", "--porcelain"]) == status
    assert git!(repo, ["diff", "--cached", "--name-only"]) == "a.txt\n"
    assert git!(repo, ["rev-parse", ref]) == sha <> "\n"
    assert git!(repo, ["rev-parse", sha <> "^"]) == head
    assert git!(repo, ["branch", "--list"]) == "* main\n"

    assert git!(repo, ["show", sha <> ":a.txt"]) == "work\n"
    assert git!(repo, ["show", sha <> ":new.txt"]) == "new\n"
    files = git!(repo, ["ls-tree", "-r", "--name-only", sha])
    refute files =~ "debug.log"
    assert git!(repo, ["log", "--all", "--oneline"]) =~ "one"
    refute git!(repo, ["log", "--oneline"]) =~ "helyx checkpoint"
  end

  test "list, diff, and restore", %{repo: repo} do
    assert {:ok, %{ref: ref1}} = Checkpoint.capture(repo, "s1", "t1", hold: false)

    write(repo, "a.txt", "two\n")
    File.rm!(Path.join(repo, "b.txt"))
    write(repo, "dir/c.txt", "see\n")
    assert {:ok, %{ref: ref2, sha: sha2}} = Checkpoint.capture(repo, "s1", "t2", hold: false)
    assert {:ok, _other} = Checkpoint.capture(repo, "s2", "t1", hold: false)

    assert {:ok, [%{turn_id: "t2", ref: ^ref2, sha: ^sha2, created_at: %DateTime{}}, first]} =
             Checkpoint.list(repo, "s1", hold: false)

    assert %{turn_id: "t1", ref: ^ref1} = first

    assert {:ok, %{diff: diff, truncated: false}} =
             Checkpoint.diff(repo, ref1, ref2, hold: false)

    assert diff =~ "-one"
    assert diff =~ "+two"
    assert diff =~ "deleted file mode"
    assert diff =~ "+see"

    write(repo, "extra.txt", "extra\n")

    assert {:ok, %{diff: work}} = Checkpoint.diff(repo, ref2, nil, hold: false)
    assert work =~ "+extra"

    write(repo, "a.txt", "changed\n")
    File.rm_rf!(Path.join(repo, "dir"))
    write(repo, "keep.log", "ignored\n")
    index = git!(repo, ["diff", "--cached", "--name-only"])

    assert :ok = Checkpoint.restore(repo, "s1", "t1", hold: false)
    assert File.read!(Path.join(repo, "a.txt")) == "one\n"
    assert File.read!(Path.join(repo, "b.txt")) == "bee\n"
    refute File.exists?(Path.join(repo, "extra.txt"))
    refute File.exists?(Path.join(repo, "dir/c.txt"))
    assert File.read!(Path.join(repo, "keep.log")) == "ignored\n"
    assert git!(repo, ["status", "--porcelain"]) == ""
    assert git!(repo, ["diff", "--cached", "--name-only"]) == index

    assert :ok = Checkpoint.restore(repo, "s1", "t2", hold: false)
    assert File.read!(Path.join(repo, "a.txt")) == "two\n"
    refute File.exists?(Path.join(repo, "b.txt"))
    assert File.read!(Path.join(repo, "dir/c.txt")) == "see\n"
  end

  test "prune deletes only the refs of the session", %{repo: repo} do
    assert {:ok, _} = Checkpoint.capture(repo, "s1", "t1", hold: false)
    assert {:ok, _} = Checkpoint.capture(repo, "s1", "t2", hold: false)
    assert {:ok, _} = Checkpoint.capture(repo, "s2", "t1", hold: false)

    assert :ok = Checkpoint.prune(repo, "s1", hold: false)
    assert {:ok, []} = Checkpoint.list(repo, "s1", hold: false)
    assert {:ok, [%{turn_id: "t1"}]} = Checkpoint.list(repo, "s2", hold: false)
  end

  test "prune with :keep retains the newest checkpoints and deletes older ones", %{repo: repo} do
    for id <- ["t1", "t2", "t3", "t4"] do
      write(repo, "a.txt", "#{id}\n")
      assert {:ok, _} = Checkpoint.capture(repo, "s1", id, hold: false)
    end

    assert {:ok, _} = Checkpoint.capture(repo, "s2", "other", hold: false)

    assert :ok = Checkpoint.prune(repo, "s1", keep: nil, hold: false)
    assert {:ok, list} = Checkpoint.list(repo, "s1", hold: false)
    assert length(list) == 4

    assert :ok = Checkpoint.prune(repo, "s1", keep: :infinity, hold: false)
    assert {:ok, list} = Checkpoint.list(repo, "s1", hold: false)
    assert length(list) == 4

    assert :ok = Checkpoint.prune(repo, "s1", keep: 2, hold: false)
    assert {:ok, kept} = Checkpoint.list(repo, "s1", hold: false)
    assert Enum.map(kept, & &1.turn_id) == ["t4", "t3"]
    assert {:ok, [%{turn_id: "other"}]} = Checkpoint.list(repo, "s2", hold: false)
  end

  test "prune refuses to delete any refs when the ref listing is truncated", %{
    repo: repo,
    tmp_dir: dir
  } do
    assert {:ok, %{sha: sha}} = Checkpoint.capture(repo, "s1", "seed", hold: false)

    # Create enough long checkpoint refs pointing to the seed commit to exceed the 256 KiB listing cap.
    updates_file = Path.join(dir, "ref-updates.txt")

    updates =
      for i <- 1..1_300 do
        id = String.duplicate("x", 110) <> Integer.to_string(i)
        "create refs/helyx/checkpoints/s1/#{id} #{sha}\n"
      end

    File.write!(updates_file, updates)

    {_, 0} =
      System.cmd(
        "sh",
        ["-c", ~s(git -C "$1" update-ref --stdin < "$2"), "--", repo, updates_file],
        stderr_to_stdout: true
      )

    before_count =
      repo
      |> git!(["for-each-ref", "--format=%(refname)", "refs/helyx/checkpoints/s1/"])
      |> String.split("\n", trim: true)
      |> length()

    assert before_count == 1_301

    assert {:error, "too many checkpoints to prune safely"} =
             Checkpoint.prune(repo, "s1", keep: 5, hold: false)

    after_count =
      repo
      |> git!(["for-each-ref", "--format=%(refname)", "refs/helyx/checkpoints/s1/"])
      |> String.split("\n", trim: true)
      |> length()

    assert after_count == before_count
  end

  test "bad ids, missing refs, and non-git folders give errors", %{repo: repo, tmp_dir: dir} do
    for id <- ["", "..", "a..b", ".x", "a/b", "x.lock", "a b", "x."] do
      assert {:error, _text} = Checkpoint.capture(repo, id, "t1", hold: false), id
      assert {:error, _text} = Checkpoint.capture(repo, "s1", id, hold: false), id
    end

    # A base64url session id can start with '-'.
    assert {:ok, %{ref: "refs/helyx/checkpoints/-AbC_12345xy/-t"}} =
             Checkpoint.capture(repo, "-AbC_12345xy", "-t", hold: false)

    assert {:error, _text} = Checkpoint.restore(repo, "s1", "../t1", hold: false)
    assert {:error, _text} = Checkpoint.diff(repo, "refs/heads/main", nil, hold: false)

    assert {:error, _text} =
             Checkpoint.diff(repo, "refs/helyx/checkpoints/s1/a/b", nil, hold: false)

    assert {:error, "the checkpoint refs/helyx/checkpoints/s1/nope does not exist"} =
             Checkpoint.restore(repo, "s1", "nope", hold: false)

    # The tmp_dir sits inside this repository, so the plain folder lives outside it.
    plain = Path.join(System.tmp_dir!(), "helyx-plain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf(plain) end)

    assert {:error, "the folder is not in a git work tree"} =
             Checkpoint.capture(plain, "s", "t", hold: false)

    assert {:error, _text} = Checkpoint.list(Path.join(dir, "missing"), "s", hold: false)
  end

  defp write(repo, path, text) do
    path = Path.join(repo, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp git!(repo, args) do
    {out, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
    out
  end
end
