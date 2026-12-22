defmodule Helyx.ProtectedPathTest do
  use ExUnit.Case, async: true

  alias Helyx.ProtectedPath

  @moduletag :tmp_dir

  test "rejects protected .git, .helyx/safe_mode, traversal, and NUL paths", %{tmp_dir: dir} do
    git_paths = ~w(
      .git sub/.git a/b/c/.git sub/../.git/config
      .git/hooks .git/hooks/pre-commit .git/hooks/nested/run
      .git/config .git/config.worktree .git/commondir .git/gitdir
      .GIT/hooks/pre-commit .Git/Config .git/HOOKS/post-merge
      .git/worktrees/wt1/commondir .git/worktrees/wt1/gitdir
      .git/worktrees/wt1/config .git/worktrees/wt1/config.worktree
      .git/worktrees/wt1/hooks/post-checkout
      .git/modules/sub/hooks .git/modules/sub/hooks/pre-commit
      .git/modules/sub/config .git/modules/sub/config.worktree
      .git/modules/sub/gitdir .git/modules/a/modules/b/hooks/pre-push
    )

    safe_mode_paths = ~w(
      .helyx/safe_mode .helyx/SAFE_MODE .HELYX/Safe_Mode.tmp-99
      .helyx/safe_mode.tmp-1234 .helyx/safe_mode.tmp-abc
      nested/.helyx/safe_mode .helyx/worktrees/app/.helyx/safe_mode
      .helyx/.helyx/safe_mode
    )

    for rel <- git_paths, do: assert_rejected(Path.join(dir, rel), ".git", rel)
    for rel <- safe_mode_paths, do: assert_rejected(Path.join(dir, rel), "safe_mode", rel)
    assert_rejected(Path.join(dir, "ok" <> <<0>> <> "x"), "NUL", "NUL byte")
  end

  test "rejects file and directory symlink bypasses and symlink loops", %{tmp_dir: dir} do
    for sub <- [".git/hooks", ".helyx", "wt"], do: File.mkdir_p!(Path.join(dir, sub))
    File.write!(Path.join(dir, ".git/config"), "[core]\n")
    File.write!(Path.join(dir, ".helyx/safe_mode"), "safe\n")
    File.write!(Path.join(dir, "wt/.git"), "gitdir: ../main/.git/worktrees/wt\n")

    symlinks = [
      {"cfg_link", ".git/config", ["cfg_link"], ".git"},
      {"hook_link", ".git/hooks/pre-commit", ["hook_link"], ".git"},
      {"wt_git_link", "wt/.git", ["wt_git_link"], ".git"},
      {"sm_link", ".helyx/safe_mode", ["sm_link"], "safe_mode"},
      {"hooks_link", ".git/hooks", ["hooks_link/pre-commit"], ".git"},
      {"git_link", ".git", ~w(git_link git_link/config git_link/hooks/post-merge), ".git"},
      {"helyx_link", ".helyx", ~w(helyx_link/safe_mode helyx_link/safe_mode.tmp-99), "safe_mode"}
    ]

    for {link, target, checks, substr} <- symlinks do
      File.ln_s!(Path.join(dir, target), Path.join(dir, link))

      for rel <- checks do
        assert_rejected(Path.join(dir, rel), substr, "#{link} -> #{rel}")
      end
    end

    File.ln_s!("../.git/config", Path.join(dir, "wt/rel_cfg"))
    assert_rejected(Path.join(dir, "wt/rel_cfg"), ".git", "relative symlink")

    {a, b} = {Path.join(dir, "loop_a"), Path.join(dir, "loop_b")}
    File.ln_s!(b, a)
    File.ln_s!(a, b)
    assert_rejected(a, "symbolic links", "symlink loop")
  end

  test "allows normal repository, config, github, and .helyx files", %{tmp_dir: dir} do
    allowed = ~w(
      .gitignore .gitattributes .gitmodules .github/workflows/ci.yml
      .helyx/product.json .helyx/worktrees/wt1/lib/app.ex .helyx/safe_mode_docs.md
      config/config.exs lib/hooks/pre_commit.ex docs/gitdir.md README.md
    )

    for rel <- allowed do
      assert ProtectedPath.check(Path.join(dir, rel)) == :ok, rel
    end
  end

  defp assert_rejected(path, substr, label) do
    result = ProtectedPath.check(path)
    assert match?({:error, _}, result), "#{label}: expected error, got #{inspect(result)}"
    {:error, msg} = result
    assert msg =~ substr, "#{label}: expected #{inspect(substr)} in #{inspect(msg)}"
  end
end
