defmodule Helyx.WorktreeTest do
  # `Helyx.Worktree.create/4` (`docs/features/worktree-sessions.md`).
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Helyx.Worktree

  setup %{tmp_dir: dir} do
    Helyx.Test.Hands.fake()
    %{root: Path.join(dir, "worktrees"), repo: repo(Path.join(dir, "repo"))}
  end

  defp create(ctx, folder, branch, base \\ nil, opts \\ []),
    do: Worktree.create(folder, branch, base, Keyword.put_new(opts, :root, ctx.root))

  defp remove(ctx, path, opts \\ []),
    do: Worktree.remove(path, Keyword.put_new(opts, :root, ctx.root))

  describe "Helyx.Worktree" do
    @describetag :integration

    test "creates a worktree at HEAD, preserves subfolder rel, and refuses existing branches",
         %{repo: repo, root: root} = ctx do
      assert {:ok, %{path: path, branch: "helyx/one", setup: nil, rel: "."}} =
               create(ctx, repo, "one")

      assert path == Path.join([root, repo_dir(repo), "one"])
      assert File.dir?(path)
      assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700
      assert git(path, ["rev-parse", "--abbrev-ref", "HEAD"]) == "helyx/one"
      before = git(path, ["rev-parse", "HEAD"])
      assert git(repo, ["rev-parse", "refs/heads/helyx/one"]) == before

      # Commit a subfolder to check both subfolder mapping and non-movement of "one".
      sub = Path.join(repo, "apps/web")
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, "keep"), "")
      commit(repo, "sub")

      assert {:error, text} = create(ctx, repo, "one")
      assert text =~ "helyx/one exists already"
      assert git(repo, ["rev-parse", "refs/heads/helyx/one"]) == before

      assert {:ok, %{path: sub_path, rel: "apps/web"}} = create(ctx, sub, "sub")
      assert File.dir?(Path.join(sub_path, "apps/web"))
    end

    test "validates branch names, base commits, and git repository membership",
         %{repo: repo} = ctx do
      max_name = String.duplicate("a", 64)
      assert {:ok, %{branch: "helyx/" <> ^max_name}} = create(ctx, repo, max_name)
      bad_name = "the branch must be 1 to 64 bytes"

      bad_cases =
        Enum.map([max_name <> "a", "Upper", "-lead", "a..b", ""], &{&1, nil, bad_name}) ++
          [
            {"missing-base", "no-such-ref", "no-such-ref does not resolve to a commit"},
            {"limit-base", String.duplicate("a", 256), "does not resolve to a commit"},
            {"long-base", String.duplicate("a", 257), "the base is over 256 bytes"},
            {"option-base", "--all", "must not start with '-'"}
          ]

      for {branch, base, expected} <- bad_cases do
        assert {:error, text} = create(ctx, repo, branch, base)
        assert text =~ expected
      end

      File.write!(Path.join(repo, "new"), "")
      commit(repo, "two")
      first = git(repo, ["rev-parse", "HEAD~1"])
      assert {:ok, %{path: path}} = create(ctx, repo, "based", "HEAD~1")
      assert git(path, ["rev-parse", "HEAD"]) == first

      # tmp_dir lives inside this repo, so test non-git refusal in an external temp dir.
      plain = Path.join(System.tmp_dir!(), "helyx-wt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(plain)
      on_exit(fn -> File.rm_rf!(plain) end)
      assert {:error, "the folder is not in a git repository"} = create(ctx, plain, "x")
    end

    test "enforces the per-repository worktree cap", %{repo: repo, root: root} = ctx do
      dir = Path.join(root, repo_dir(repo))
      File.mkdir_p!(dir)

      for n <- 1..(Worktree.max_worktrees() - 1) do
        target = Path.join(dir, "fill-#{n}")
        git!(repo, ["worktree", "add", "--no-checkout", "-b", "helyx/fill-#{n}", target])
      end

      assert {:ok, _} = create(ctx, repo, "cap-last")
      assert {:error, text} = create(ctx, repo, "cap-over")
      assert text =~ "git worktree remove"
    end

    test "runs committed setup scripts with env, bounded UTF-8 output, failures, and timeout",
         %{repo: repo, root: root} = ctx do
      # An untracked setup script must never execute.
      script(repo, "echo ran > ran.txt\n")
      assert {:ok, %{path: untracked, setup: nil}} = create(ctx, repo, "untracked")
      refute File.exists?(Path.join(untracked, "ran.txt"))

      # Committed script receives HELYX_SOURCE_REPO and its output tail stays valid UTF-8.
      script(repo, """
      #!/bin/bash
      echo "$HELYX_SOURCE_REPO" > source.txt
      printf 'é%.0s' {1..3000}
      printf 'END'
      """)

      commit(repo, "setup")
      assert {:ok, %{path: path, setup: setup}} = create(ctx, repo, "setup")
      assert File.read!(Path.join(path, "source.txt")) == repo <> "\n"
      assert String.valid?(setup)
      assert byte_size(setup) <= Worktree.setup_output_bytes()
      assert String.ends_with?(setup, "END")

      # Failing setup keeps the worktree and branch so the caller can inspect it.
      script(repo, "echo boom >&2\nexit 3\n")
      commit(repo, "fail")
      fail_path = Path.join([root, repo_dir(repo), "fails"])
      assert {:error, text} = create(ctx, repo, "fails")
      for part <- [fail_path, "helyx/fails", "exit status 3", "boom"], do: assert(text =~ part)
      assert File.dir?(fail_path)
      assert git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/helyx/fails"]) != ""

      # Setup past the deadline releases the process group and keeps the worktree.
      script(repo, "sleep 30\n")
      commit(repo, "late")
      late_path = Path.join([root, repo_dir(repo), "late"])
      assert {:error, text} = create(ctx, repo, "late", nil, setup_ms: 2_000)
      assert text =~ "did not finish in 2 s: the group was released"
      assert File.dir?(late_path)
    end

    test "runs project create scripts over legacy setup, falls back, and reports errors",
         %{repo: repo, root: root} = ctx do
      # A project config with no runOnWorktreeCreate scripts falls back to legacy setup.
      script(repo, "echo legacy > legacy.txt\n")
      commit_project(repo, [{"dev", "touch dev.txt", false}], "legacy")

      assert {:ok, %{path: legacy}} = create(ctx, repo, "legacy")
      assert File.exists?(Path.join(legacy, "legacy.txt"))
      refute File.exists?(Path.join(legacy, "dev.txt"))

      # runOnWorktreeCreate scripts replace legacy setup and run in order with HELYX_SOURCE_REPO.
      commit_project(
        repo,
        [
          {"one", ~s(echo "$HELYX_SOURCE_REPO" > source.txt), true},
          {"skip", "touch skip.txt", false},
          {"two", "cat source.txt > two.txt; echo done", true}
        ],
        "project"
      )

      assert {:ok, %{path: proj, setup: setup}} = create(ctx, repo, "project")
      assert setup =~ "done"
      assert File.read!(Path.join(proj, "two.txt")) == repo <> "\n"
      refute File.exists?(Path.join(proj, "skip.txt"))
      refute File.exists?(Path.join(proj, "legacy.txt"))

      # Failing project script keeps the worktree and names script, branch, and status.
      commit_project(repo, [{"bad", "echo boom; exit 5", true}], "bad")
      bad_path = Path.join([root, repo_dir(repo), "bad"])
      assert {:error, text} = create(ctx, repo, "bad")
      for part <- ["project script bad", "helyx/bad", "exit status 5"], do: assert(text =~ part)
      assert File.dir?(bad_path)

      # Invalid JSON in project config is rejected.
      write_helyx(repo, "project.json", "{")
      commit(repo, "invalid")
      assert {:error, text} = create(ctx, repo, "invalid")
      assert text =~ "not valid UTF-8 JSON"
    end

    test "start_from_origin fetches the remote default branch or falls back to HEAD",
         %{repo: repo, tmp_dir: dir} = ctx do
      assert {:ok, %{path: local}} = create(ctx, repo, "local", nil, start_from_origin: true)
      assert git(local, ["rev-parse", "HEAD"]) == git(repo, ["rev-parse", "HEAD"])
      assert {:ok, %{ahead: nil, behind: nil}} = Worktree.status(local)

      clone = Path.join(dir, "clone")
      git!(dir, ["clone", "--quiet", repo, clone])
      File.write!(Path.join(repo, "later"), "")
      commit(repo, "later")
      remote_head = git(repo, ["rev-parse", "HEAD"])

      assert {:ok, %{path: fresh}} = create(ctx, clone, "fresh", nil, start_from_origin: true)
      assert git(fresh, ["rev-parse", "HEAD"]) == remote_head

      assert {:ok, %{branch: "helyx/fresh", head: ^remote_head, ahead: 0, behind: 0, dirty: 0}} =
               Worktree.status(fresh)
    end

    test "list, remove guards, and hold: false lifecycle without hands",
         %{repo: repo, root: root} = ctx do
      assert {:ok, %{path: path}} = create(ctx, repo, "listed")
      File.write!(Path.join(path, "new"), "")

      assert {:ok, [main, listed]} = Worktree.list(repo)
      assert %{path: ^repo, dirty: 0} = main
      assert %{path: ^path, branch: "helyx/listed", dirty: 1, ahead: nil} = listed
      assert listed.head == git(repo, ["rev-parse", "HEAD"])

      # Dirty worktree requires force: true; removal keeps the branch.
      assert {:error, :dirty_worktree} = remove(ctx, path)
      assert File.dir?(path)
      assert :ok = remove(ctx, path, force: true)
      refute File.exists?(path)
      assert {:ok, [_main]} = Worktree.list(repo)
      assert git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/helyx/listed"]) != ""

      # Refuses main checkout and non-worktree paths under root.
      assert {:error, text} = remove(ctx, repo)
      assert text =~ "not a worktree that Helyx made"

      inside = Path.join(root, "x")
      File.mkdir_p!(inside)
      assert {:error, text} = remove(ctx, inside)
      assert text =~ "not"

      # With hold: false, a caller without fake hands can create, list, and remove.
      task =
        Task.async(fn ->
          with {:ok, %{path: free}} <- create(ctx, repo, "free", nil, hold: false),
               {:ok, [_main, %{path: ^free}]} <- Worktree.list(repo, hold: false),
               do: remove(ctx, free, hold: false)
        end)

      assert Task.await(task, 60_000) == :ok
    end
  end

  # The add gets this long to start under load before its release.
  @load_add_ms 5_000

  @tag :slow
  test "an add past the deadline leaves no partial worktree, so a retry works",
       %{repo: repo, root: root} = ctx do
    # git runs this hook at the end of the add, with the checkout and the branch made.
    hook = Path.join([repo, ".git", "hooks", "post-checkout"])
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\nsleep 60\n")
    File.chmod!(hook, 0o755)
    path = Path.join([root, repo_dir(repo), "slow"])

    assert {:error, text} = create(ctx, repo, "slow", nil, add_ms: @load_add_ms)
    assert text =~ "git worktree add did not finish in time"
    assert text =~ "its partial worktree was removed"
    refute File.exists?(path)

    File.rm!(hook)
    assert {:ok, %{path: ^path}} = create(ctx, repo, "slow")
  end

  defp repo(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init"])
    git!(dir, ["commit", "--allow-empty", "-m", "one"])
    dir
  end

  defp script(repo, text), do: write_helyx(repo, "worktree-setup", text)

  defp commit_project(repo, scripts, message) do
    entries =
      Enum.map(scripts, fn {id, cmd, create?} ->
        # Omit runOnWorktreeCreate when false so the default opt-in behavior is verified.
        base = %{"id" => id, "name" => id, "command" => cmd}
        if create?, do: Map.put(base, "runOnWorktreeCreate", true), else: base
      end)

    write_helyx(repo, "project.json", JSON.encode!(%{"scripts" => entries}))
    commit(repo, message)
  end

  defp write_helyx(repo, name, content) do
    path = Path.join([repo, ".helyx", name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp commit(repo, message) do
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", message])
  end

  defp git!(dir, args) do
    argv = ["-c", "user.name=t", "-c", "user.email=t@t" | args]
    {out, 0} = System.cmd("git", argv, cd: dir, stderr_to_stdout: true)
    out
  end

  defp git(dir, args) do
    {out, _status} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp repo_dir(repo) do
    hash = :sha256 |> :crypto.hash(repo) |> Base.encode16(case: :lower)
    Path.basename(repo) <> "-" <> binary_part(hash, 0, 8)
  end
end
