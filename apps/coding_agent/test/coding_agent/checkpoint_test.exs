defmodule CodingAgent.CheckpointTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag :integration

  alias CodingAgent.Checkpoint

  @opts [hold: false]

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "--quiet", "--initial-branch", "main"])

    for {name, body} <- [{".gitignore", "*.log\n"}, {"a.txt", "one\n"}, {"b.txt", "bee\n"}],
        do: write(repo, name, body)

    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "--quiet", "-m", "one"])
    %{repo: repo}
  end

  test "capture, list, diff, and restore preserve HEAD, index, and gitignored files",
       %{repo: repo} do
    assert {:ok, %{ref: ref1}} = Checkpoint.capture(repo, "s1", "t1", @opts)

    write(repo, "a.txt", "two\n")
    File.rm!(Path.join(repo, "b.txt"))
    write(repo, "dir/c.txt", "see\n")
    assert {:ok, %{ref: ref2, sha: sha2}} = Checkpoint.capture(repo, "s1", "t2", @opts)
    assert {:ok, _} = Checkpoint.capture(repo, "s2", "t1", @opts)

    assert {:ok, [%{turn_id: "t2", ref: ^ref2, sha: ^sha2, created_at: %DateTime{}}, first]} =
             Checkpoint.list(repo, "s1", @opts)

    assert %{turn_id: "t1", ref: ^ref1} = first
    assert {:ok, %{diff: diff, truncated: false}} = Checkpoint.diff(repo, ref1, ref2, @opts)
    for part <- ["-one", "+two", "deleted file mode", "+see"], do: assert(diff =~ part)

    write(repo, "extra.txt", "extra\n")
    assert {:ok, %{diff: work}} = Checkpoint.diff(repo, ref2, nil, @opts)
    assert work =~ "+extra"

    write(repo, "a.txt", "changed\n")
    File.rm_rf!(Path.join(repo, "dir"))
    write(repo, "keep.log", "ignored\n")
    index = git!(repo, ["diff", "--cached", "--name-only"])

    assert :ok = Checkpoint.restore(repo, "s1", "t1", @opts)
    assert File.read!(Path.join(repo, "a.txt")) == "one\n"
    assert File.read!(Path.join(repo, "b.txt")) == "bee\n"
    refute File.exists?(Path.join(repo, "extra.txt"))
    refute File.exists?(Path.join(repo, "dir/c.txt"))
    assert File.read!(Path.join(repo, "keep.log")) == "ignored\n"
    assert git!(repo, ["status", "--porcelain"]) == ""
    assert git!(repo, ["diff", "--cached", "--name-only"]) == index

    assert :ok = Checkpoint.restore(repo, "s1", "t2", @opts)
    assert File.read!(Path.join(repo, "a.txt")) == "two\n"
    refute File.exists?(Path.join(repo, "b.txt"))
    assert File.read!(Path.join(repo, "dir/c.txt")) == "see\n"

    # Capture keeps staged index and HEAD untouched while snapshotting work tree minus ignored.
    head = git!(repo, ["rev-parse", "HEAD"])
    write(repo, "a.txt", "staged\n")
    git!(repo, ["add", "a.txt"])
    write(repo, "a.txt", "work\n")
    write(repo, "new.txt", "new\n")
    write(repo, "debug.log", "noise\n")
    status = git!(repo, ["status", "--porcelain"])

    assert {:ok, %{ref: "refs/helyx/checkpoints/s3/t1" = ref, sha: sha}} =
             Checkpoint.capture(repo, "s3", "t1", @opts)

    assert git!(repo, ["rev-parse", "HEAD"]) == head
    assert git!(repo, ["status", "--porcelain"]) == status
    assert git!(repo, ["diff", "--cached", "--name-only"]) == "a.txt\n"
    assert git!(repo, ["rev-parse", ref]) == sha <> "\n"
    assert git!(repo, ["rev-parse", sha <> "^"]) == head
    assert git!(repo, ["branch", "--list"]) == "* main\n"
    assert git!(repo, ["show", sha <> ":a.txt"]) == "work\n"
    assert git!(repo, ["show", sha <> ":new.txt"]) == "new\n"
    refute git!(repo, ["ls-tree", "-r", "--name-only", sha]) =~ "debug.log"
    assert git!(repo, ["log", "--all", "--oneline"]) =~ "one"
    refute git!(repo, ["log", "--oneline"]) =~ "helyx checkpoint"
  end

  test "prune honors :keep and isolates sessions", %{repo: repo} do
    for id <- ~w(t1 t2 t3 t4) do
      write(repo, "a.txt", "#{id}\n")
      assert {:ok, _} = Checkpoint.capture(repo, "s1", id, @opts)
    end

    # Reuse a turn id ("t1") that pruning deletes from s1 to prove session isolation.
    assert {:ok, _} = Checkpoint.capture(repo, "s2", "t1", @opts)

    for keep <- [nil, :infinity] do
      assert :ok = Checkpoint.prune(repo, "s1", keep: keep, hold: false)
      assert length(list_ids(repo, "s1")) == 4
    end

    assert :ok = Checkpoint.prune(repo, "s1", keep: 2, hold: false)
    assert list_ids(repo, "s1") == ~w(t4 t3)
    assert list_ids(repo, "s2") == ["t1"]

    # Default prune deletes all refs of s1 without touching s2.
    assert :ok = Checkpoint.prune(repo, "s1", @opts)
    assert list_ids(repo, "s1") == []
    assert list_ids(repo, "s2") == ["t1"]
  end

  test "safety caps refuse truncated prune and oversized restore before mutating",
       %{repo: repo, tmp_dir: dir} do
    assert {:ok, %{sha: sha}} = Checkpoint.capture(repo, "s1", "seed", @opts)

    # Exceed the 256 KiB ref-listing cap so prune refuses to delete any ref.
    prefix = "refs/helyx/checkpoints/s1/"
    pad = String.duplicate("x", 110)
    updates_file = Path.join(dir, "ref-updates.txt")
    File.write!(updates_file, for(i <- 1..1_300, do: "create #{prefix}#{pad}#{i} #{sha}\n"))
    cmd = ~s(git -C "$1" update-ref --stdin < "$2")
    {_, 0} = System.cmd("sh", ["-c", cmd, "--", repo, updates_file], stderr_to_stdout: true)

    assert ref_count(repo, prefix) == 1_301

    assert {:error, "too many checkpoints to prune safely"} =
             Checkpoint.prune(repo, "s1", keep: 5, hold: false)

    assert ref_count(repo, prefix) == 1_301

    # Exceed the 256 KiB deletion-list cap so restore refuses before removing any file.
    assert {:ok, _} = Checkpoint.capture(repo, "s2", "t", @opts)
    paths = for i <- 1..1_200, do: String.duplicate("x", 220) <> Integer.to_string(i)
    Enum.each(paths, &write(repo, &1, "extra"))
    assert {:error, "too many paths" <> _} = Checkpoint.restore(repo, "s2", "t", @opts)
    assert Enum.all?(paths, &File.exists?(Path.join(repo, &1)))
  end

  test "bad ids, missing refs, and non-git folders give errors", %{repo: repo, tmp_dir: dir} do
    for id <- ["", "..", "a..b", ".x", "a/b", "x.lock", "a b", "x."] do
      assert match?({:error, _}, Checkpoint.capture(repo, id, "t1", @opts)), id
      assert match?({:error, _}, Checkpoint.capture(repo, "s1", id, @opts)), id
    end

    # A base64url session id can start with '-'.
    assert {:ok, %{ref: "refs/helyx/checkpoints/-AbC_12345xy/-t"}} =
             Checkpoint.capture(repo, "-AbC_12345xy", "-t", @opts)

    assert {:error, _} = Checkpoint.restore(repo, "s1", "../t1", @opts)
    assert {:error, _} = Checkpoint.diff(repo, "refs/heads/main", nil, @opts)
    assert {:error, _} = Checkpoint.diff(repo, "refs/helyx/checkpoints/s1/a/b", nil, @opts)

    assert {:error, "the checkpoint refs/helyx/checkpoints/s1/nope does not exist"} =
             Checkpoint.restore(repo, "s1", "nope", @opts)

    # tmp_dir sits inside this repository, so the plain folder lives outside it.
    plain = Path.join(System.tmp_dir!(), "helyx-plain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf(plain) end)

    assert {:error, "the folder is not in a git work tree"} =
             Checkpoint.capture(plain, "s", "t", @opts)

    assert {:error, _} = Checkpoint.list(Path.join(dir, "missing"), "s", @opts)
  end

  defp list_ids(repo, session) do
    assert {:ok, items} = Checkpoint.list(repo, session, @opts)
    Enum.map(items, & &1.turn_id)
  end

  defp ref_count(repo, prefix) do
    repo
    |> git!(["for-each-ref", "--format=%(refname)", prefix])
    |> String.split("\n", trim: true)
    |> length()
  end

  defp write(repo, path, text) do
    path = Path.join(repo, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp git!(repo, args) do
    argv = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t" | args]
    {out, 0} = System.cmd("git", argv, stderr_to_stdout: true)
    out
  end
end
