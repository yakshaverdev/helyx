defmodule Helyx.WorktreeTest do
  # `Helyx.Worktree.create/4` (`docs/features/worktree-sessions.md`).
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Helyx.Worktree

  setup %{tmp_dir: dir} do
    Helyx.Test.Hands.fake()
    root = Path.join(dir, "worktrees")
    %{root: root, repo: repo(Path.join(dir, "repo"))}
  end

  defp create(ctx, folder, branch, base, opts \\ []),
    do: Worktree.create(folder, branch, base, Keyword.put_new(opts, :root, ctx.root))

  defp remove(ctx, path, opts \\ []),
    do: Worktree.remove(path, Keyword.put_new(opts, :root, ctx.root))

  describe "Helyx.Worktree" do
    @describetag :integration

    test "it makes the folder and the branch helyx/<branch> at HEAD",
         %{repo: repo, root: root} = ctx do
      assert {:ok, %{path: path, branch: "helyx/one", setup: nil, rel: "."}} =
               create(ctx, repo, "one", nil)

      assert path == Path.join([root, repo_dir(repo), "one"])
      assert File.dir?(path)
      assert File.stat!(Path.dirname(path)).mode |> Bitwise.band(0o777) == 0o700
      assert git(path, ["rev-parse", "--abbrev-ref", "HEAD"]) == "helyx/one"
      assert git(repo, ["rev-parse", "refs/heads/helyx/one"]) == git(path, ["rev-parse", "HEAD"])
    end

    test "a folder in a subfolder maps to the same subfolder", %{repo: repo} = ctx do
      sub = Path.join(repo, "apps/web")
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, "keep"), "")
      commit(repo, "sub")

      assert {:ok, %{path: path, rel: "apps/web"}} = create(ctx, sub, "sub", nil)
      assert File.dir?(Path.join(path, "apps/web"))
    end

    test "a name of 64 bytes is accepted and one of 65 is refused", %{repo: repo} = ctx do
      name = String.duplicate("a", 64)

      assert {:ok, %{branch: "helyx/" <> ^name}} = create(ctx, repo, name, nil)
      assert {:error, text} = create(ctx, repo, name <> "a", nil)
      assert text =~ "the branch must be 1 to 64 bytes"
    end

    test "an uppercase name, a leading -, and .. are refused", %{repo: repo} = ctx do
      for name <- ["Upper", "-lead", "a..b", ""] do
        assert {:error, text} = create(ctx, repo, name, nil)
        assert text =~ "the branch must be 1 to 64 bytes"
      end
    end

    test "an existing branch is refused and is not moved", %{repo: repo} = ctx do
      assert {:ok, %{path: path}} = create(ctx, repo, "taken", nil)
      before = git(path, ["rev-parse", "HEAD"])

      File.write!(Path.join(repo, "new"), "")
      commit(repo, "two")

      assert {:error, text} = create(ctx, repo, "taken", nil)
      assert text =~ "helyx/taken exists already"
      assert git(repo, ["rev-parse", "refs/heads/helyx/taken"]) == before
    end

    test "a base that does not resolve, is too long, or starts with - is refused",
         %{repo: repo} = ctx do
      assert {:error, text} = create(ctx, repo, "missing-base", "no-such-ref")
      assert text =~ "no-such-ref does not resolve to a commit"

      at_limit = String.duplicate("a", 256)
      assert {:error, text} = create(ctx, repo, "limit-base", at_limit)
      assert text =~ "does not resolve to a commit"

      over = String.duplicate("a", 257)
      assert {:error, text} = create(ctx, repo, "long-base", over)
      assert text =~ "the base is over 256 bytes"

      assert {:error, text} = create(ctx, repo, "option-base", "--all")
      assert text =~ "must not start with '-'"

      File.write!(Path.join(repo, "new"), "")
      commit(repo, "two")
      first = git(repo, ["rev-parse", "HEAD~1"])

      assert {:ok, %{path: path}} = create(ctx, repo, "based", "HEAD~1")
      assert git(path, ["rev-parse", "HEAD"]) == first
    end

    test "a folder outside a git repository is refused", ctx do
      plain = Path.join(System.tmp_dir!(), "helyx-worktree-#{System.unique_integer([:positive])}")
      File.mkdir_p!(plain)
      on_exit(fn -> File.rm_rf!(plain) end)

      assert {:error, "the folder is not in a git repository"} = create(ctx, plain, "x", nil)
    end

    test "the cap of worktrees for one repository", %{repo: repo, root: root} = ctx do
      dir = Path.join(root, repo_dir(repo))
      File.mkdir_p!(dir)

      for n <- 1..(Worktree.max_worktrees() - 1) do
        git!(repo, [
          "worktree",
          "add",
          "--no-checkout",
          "-b",
          "helyx/fill-#{n}",
          Path.join(dir, "fill-#{n}")
        ])
      end

      assert {:ok, _} = create(ctx, repo, "cap-last", nil)

      assert {:error, text} = create(ctx, repo, "cap-over", nil)
      assert text =~ "git worktree remove"
    end

    test "a setup script runs with HELYX_SOURCE_REPO", %{repo: repo} = ctx do
      script(repo, """
      #!/bin/bash
      echo "$HELYX_SOURCE_REPO" > source.txt
      echo done
      """)

      commit(repo, "script")

      assert {:ok, %{path: path, setup: setup}} = create(ctx, repo, "setup", nil)
      assert File.read!(Path.join(path, "source.txt")) == repo <> "\n"
      assert setup =~ "done"
    end

    test "a setup script that is not checked in does not run", %{repo: repo} = ctx do
      script(repo, "echo ran > ran.txt\n")

      assert {:ok, %{path: path, setup: nil}} = create(ctx, repo, "untracked", nil)
      refute File.exists?(Path.join(path, "ran.txt"))
    end

    test "a failing setup script keeps the worktree and names it",
         %{repo: repo, root: root} = ctx do
      script(repo, "echo boom >&2\nexit 3\n")
      commit(repo, "script")
      path = Path.join([root, repo_dir(repo), "fails"])

      assert {:error, text} = create(ctx, repo, "fails", nil)
      assert text =~ path
      assert text =~ "helyx/fails"
      assert text =~ "exit status 3"
      assert text =~ "boom"
      assert File.dir?(path)
      assert git(repo, ["rev-parse", "--verify", "refs/heads/helyx/fails"]) != ""
    end

    test "project scripts with runOnWorktreeCreate replace the setup script",
         %{repo: repo} = ctx do
      script(repo, "echo legacy > legacy.txt\n")

      project(repo, [
        %{
          "id" => "one",
          "name" => "One",
          "command" => "echo \"$HELYX_SOURCE_REPO\" > source.txt",
          "runOnWorktreeCreate" => true
        },
        %{"id" => "skip", "name" => "Skip", "command" => "touch skip.txt"},
        %{
          "id" => "two",
          "name" => "Two",
          "command" => "cat source.txt > two.txt; echo done",
          "runOnWorktreeCreate" => true
        }
      ])

      commit(repo, "project")

      assert {:ok, %{path: path, setup: setup}} = create(ctx, repo, "project", nil)
      assert setup =~ "done"
      assert File.read!(Path.join(path, "two.txt")) == repo <> "\n"
      refute File.exists?(Path.join(path, "skip.txt"))
      refute File.exists?(Path.join(path, "legacy.txt"))
    end

    test "a project config with no create scripts keeps the setup script", %{repo: repo} = ctx do
      script(repo, "echo legacy > legacy.txt\n")
      project(repo, [%{"id" => "dev", "name" => "Dev", "command" => "touch dev.txt"}])
      commit(repo, "project")

      assert {:ok, %{path: path}} = create(ctx, repo, "legacy", nil)
      assert File.exists?(Path.join(path, "legacy.txt"))
      refute File.exists?(Path.join(path, "dev.txt"))
    end

    test "a failing project script keeps the worktree and names it",
         %{repo: repo, root: root} = ctx do
      project(repo, [
        %{
          "id" => "bad",
          "name" => "Bad",
          "command" => "echo boom; exit 5",
          "runOnWorktreeCreate" => true
        }
      ])

      commit(repo, "project")
      path = Path.join([root, repo_dir(repo), "bad"])

      assert {:error, text} = create(ctx, repo, "bad", nil)
      assert text =~ "project script bad"
      assert text =~ "helyx/bad"
      assert text =~ "exit status 5"
      assert File.dir?(path)
    end

    test "an invalid project config is an error", %{repo: repo} = ctx do
      File.mkdir_p!(Path.join(repo, ".helyx"))
      File.write!(Path.join(repo, ".helyx/project.json"), "{")
      commit(repo, "project")

      assert {:error, text} = create(ctx, repo, "invalid", nil)
      assert text =~ "not valid UTF-8 JSON"
    end

    test "a setup script past the deadline is released", %{repo: repo, root: root} = ctx do
      script(repo, "sleep 30\n")
      commit(repo, "script")
      path = Path.join([root, repo_dir(repo), "late"])

      assert {:error, text} = create(ctx, repo, "late", nil, setup_ms: 2_000)
      assert text =~ "did not finish in 2 s: the group was released"
      assert File.dir?(path)
    end

    test "the output tail is cut at the bound and stays valid UTF-8", %{repo: repo} = ctx do
      script(repo, """
      #!/bin/bash
      printf 'é%.0s' {1..3000}
      printf 'END'
      """)

      commit(repo, "script")

      assert {:ok, %{setup: setup}} = create(ctx, repo, "output", nil)
      assert String.valid?(setup)
      assert byte_size(setup) <= Worktree.setup_output_bytes()
      assert String.ends_with?(setup, "END")
    end

    test "start_from_origin fetches the remote default branch and starts on it",
         %{repo: repo, tmp_dir: dir} = ctx do
      clone = Path.join(dir, "clone")
      git!(dir, ["clone", "--quiet", repo, clone])
      File.write!(Path.join(repo, "later"), "")
      commit(repo, "later")
      remote_head = git(repo, ["rev-parse", "HEAD"])

      assert {:ok, %{path: path}} = create(ctx, clone, "fresh", nil, start_from_origin: true)
      assert git(path, ["rev-parse", "HEAD"]) == remote_head

      assert {:ok, %{branch: "helyx/fresh", head: ^remote_head, ahead: 0, behind: 0, dirty: 0}} =
               Worktree.status(path)
    end

    test "start_from_origin with no remote starts at HEAD", %{repo: repo} = ctx do
      assert {:ok, %{path: path}} = create(ctx, repo, "local", nil, start_from_origin: true)
      assert git(path, ["rev-parse", "HEAD"]) == git(repo, ["rev-parse", "HEAD"])
      assert {:ok, %{ahead: nil, behind: nil}} = Worktree.status(path)
    end

    test "list gives the main checkout first, then each worktree with its status",
         %{repo: repo} = ctx do
      assert {:ok, %{path: path}} = create(ctx, repo, "listed", nil)
      File.write!(Path.join(path, "new"), "")

      assert {:ok, [main, listed]} = Worktree.list(repo)
      assert %{path: ^repo, dirty: 0} = main
      assert %{path: ^path, branch: "helyx/listed", dirty: 1, ahead: nil} = listed
      assert listed.head == git(repo, ["rev-parse", "HEAD"])
    end

    test "remove refuses a dirty worktree unless forced, and keeps the branch",
         %{repo: repo} = ctx do
      assert {:ok, %{path: path}} = create(ctx, repo, "gone", nil)
      File.write!(Path.join(path, "new"), "")

      assert {:error, :dirty_worktree} = remove(ctx, path)
      assert File.dir?(path)

      assert :ok = remove(ctx, path, force: true)
      refute File.exists?(path)
      assert {:ok, [_main]} = Worktree.list(repo)
      assert git(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/helyx/gone"]) != ""
    end

    test "remove refuses the main checkout and a path outside the root",
         %{repo: repo, root: root} = ctx do
      assert {:error, text} = remove(ctx, repo)
      assert text =~ "not a worktree that Helyx made"

      inside = Path.join(root, "x")
      File.mkdir_p!(inside)
      assert {:error, text} = remove(ctx, inside)
      assert text =~ "not"
    end

    test "with hold: false, a caller with no hands makes, lists, and removes a worktree",
         %{repo: repo} = ctx do
      task =
        Task.async(fn ->
          with {:ok, %{path: path}} <- create(ctx, repo, "free", nil, hold: false),
               {:ok, [_main, %{path: ^path}]} <- Worktree.list(repo, hold: false),
               do: remove(ctx, path, hold: false)
        end)

      assert Task.await(task, 60_000) == :ok
    end
  end

  # The add gets this long to start under load before its release.
  @load_add_ms 5_000

  @tag :slow
  test "an add past the deadline leaves no partial worktree, so a retry works",
       %{repo: repo, root: root} = ctx do
    # git runs this hook at the end of the add, with the checkout and the
    # branch made.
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
    assert {:ok, %{path: ^path}} = create(ctx, repo, "slow", nil)
  end

  defp repo(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init"])
    git!(dir, ["commit", "--allow-empty", "-m", "one"])
    dir
  end

  defp script(repo, text) do
    File.mkdir_p!(Path.join(repo, ".helyx"))
    File.write!(Path.join(repo, ".helyx/worktree-setup"), text)
  end

  defp project(repo, scripts) do
    File.mkdir_p!(Path.join(repo, ".helyx"))
    File.write!(Path.join(repo, ".helyx/project.json"), JSON.encode!(%{"scripts" => scripts}))
  end

  defp commit(repo, message) do
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", message])
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp git(dir, args) do
    {out, _status} =
      System.cmd("git", args, cd: dir, stderr_to_stdout: true)

    String.trim(out)
  end

  defp repo_dir(repo) do
    hash = repo |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
    Path.basename(repo) <> "-" <> binary_part(hash, 0, 8)
  end
end
