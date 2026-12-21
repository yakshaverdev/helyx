defmodule Helyx.ProtectedPathTest do
  use ExUnit.Case, async: true

  alias Helyx.ProtectedPath

  @moduletag :tmp_dir

  describe "direct protected paths" do
    test "rejects .git files in root or subdirectories", %{tmp_dir: dir} do
      for rel <- [".git", "sub/.git", "a/b/c/.git"] do
        assert {:error, msg} = ProtectedPath.check(Path.join(dir, rel)), rel
        assert msg =~ ".git"
      end
    end

    test "rejects .git hooks, config, config.worktree, and gitdir across repos, worktrees, and submodules",
         %{tmp_dir: dir} do
      for rel <- [
            ".git/hooks",
            ".git/hooks/pre-commit",
            ".git/hooks/nested/run",
            ".git/config",
            ".git/config.worktree",
            ".git/commondir",
            ".git/gitdir",
            ".git/worktrees/wt1/commondir",
            ".git/worktrees/wt1/gitdir",
            ".GIT/hooks/pre-commit",
            ".Git/Config",
            ".git/HOOKS/post-merge",
            ".git/worktrees/wt1/config",
            ".git/worktrees/wt1/config.worktree",
            ".git/worktrees/wt1/hooks/post-checkout",
            ".git/modules/sub/hooks/pre-commit",
            ".git/modules/sub/hooks",
            ".git/modules/sub/config",
            ".git/modules/sub/config.worktree",
            ".git/modules/sub/gitdir",
            ".git/modules/a/modules/b/hooks/pre-push"
          ] do
        assert {:error, msg} = ProtectedPath.check(Path.join(dir, rel)), rel
        assert msg =~ ".git"
      end
    end

    test "rejects .helyx/safe_mode and safe_mode.tmp-* markers", %{tmp_dir: dir} do
      for rel <- [
            ".helyx/safe_mode",
            ".helyx/SAFE_MODE",
            ".HELYX/Safe_Mode.tmp-99",
            ".helyx/safe_mode.tmp-1234",
            ".helyx/safe_mode.tmp-abc",
            "nested/.helyx/safe_mode",
            ".helyx/worktrees/app/.helyx/safe_mode",
            ".helyx/.helyx/safe_mode"
          ] do
        assert {:error, msg} = ProtectedPath.check(Path.join(dir, rel)), rel
        assert msg =~ "safe_mode"
      end
    end

    test "rejects paths containing NUL bytes", %{tmp_dir: dir} do
      assert {:error, msg} = ProtectedPath.check(Path.join(dir, "ok" <> <<0>> <> "x"))
      assert msg =~ "NUL"
    end
  end

  describe "symlink bypasses" do
    test "rejects file symlinks pointing to protected paths (existing or dangling)", %{
      tmp_dir: dir
    } do
      File.mkdir_p!(Path.join([dir, ".git", "hooks"]))
      File.mkdir_p!(Path.join(dir, ".helyx"))
      File.write!(Path.join([dir, ".git", "config"]), "[core]\n")
      File.write!(Path.join([dir, ".helyx", "safe_mode"]), "safe\n")

      # Existing target symlink
      config_link = Path.join(dir, "cfg_link")
      File.ln_s!(Path.join([dir, ".git", "config"]), config_link)
      assert {:error, _} = ProtectedPath.check(config_link)

      # Dangling symlink to hook
      hook_link = Path.join(dir, "hook_link")
      File.ln_s!(Path.join([dir, ".git", "hooks", "pre-commit"]), hook_link)
      assert {:error, _} = ProtectedPath.check(hook_link)

      # Symlink to .git worktree file
      wt_dir = Path.join(dir, "wt")
      File.mkdir_p!(wt_dir)
      File.write!(Path.join(wt_dir, ".git"), "gitdir: ../main/.git/worktrees/wt\n")
      wt_git_link = Path.join(dir, "wt_git_link")
      File.ln_s!(Path.join(wt_dir, ".git"), wt_git_link)
      assert {:error, _} = ProtectedPath.check(wt_git_link)

      # Symlink to .helyx/safe_mode
      sm_link = Path.join(dir, "sm_link")
      File.ln_s!(Path.join([dir, ".helyx", "safe_mode"]), sm_link)
      assert {:error, _} = ProtectedPath.check(sm_link)
    end

    test "rejects directory symlinks traversing into protected paths", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join([dir, ".git", "hooks"]))
      File.mkdir_p!(Path.join(dir, ".helyx"))

      hooks_link = Path.join(dir, "hooks_link")
      File.ln_s!(Path.join([dir, ".git", "hooks"]), hooks_link)
      assert {:error, _} = ProtectedPath.check(Path.join(hooks_link, "pre-commit"))

      git_link = Path.join(dir, "git_link")
      File.ln_s!(Path.join(dir, ".git"), git_link)
      assert {:error, _} = ProtectedPath.check(git_link)
      assert {:error, _} = ProtectedPath.check(Path.join(git_link, "config"))
      assert {:error, _} = ProtectedPath.check(Path.join([git_link, "hooks", "post-merge"]))

      helyx_link = Path.join(dir, "helyx_link")
      File.ln_s!(Path.join(dir, ".helyx"), helyx_link)
      assert {:error, _} = ProtectedPath.check(Path.join(helyx_link, "safe_mode"))
      assert {:error, _} = ProtectedPath.check(Path.join(helyx_link, "safe_mode.tmp-99"))
    end

    test "rejects symlink loops instead of hanging or bypassing", %{tmp_dir: dir} do
      a = Path.join(dir, "loop_a")
      b = Path.join(dir, "loop_b")
      File.ln_s!(b, a)
      File.ln_s!(a, b)

      assert {:error, msg} = ProtectedPath.check(a)
      assert msg =~ "symbolic links"
    end
  end

  describe "allowed paths" do
    test "allows normal repository, config, github, and .helyx files", %{tmp_dir: dir} do
      for rel <- [
            ".gitignore",
            ".gitattributes",
            ".gitmodules",
            ".github/workflows/ci.yml",
            ".helyx/product.json",
            ".helyx/worktrees/wt1/lib/app.ex",
            ".helyx/safe_mode_docs.md",
            "config/config.exs",
            "lib/hooks/pre_commit.ex",
            "docs/gitdir.md",
            "README.md"
          ] do
        assert :ok == ProtectedPath.check(Path.join(dir, rel)), rel
      end
    end
  end
end
