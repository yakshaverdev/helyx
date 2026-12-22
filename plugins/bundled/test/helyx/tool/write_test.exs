defmodule Helyx.Tool.WriteTest do
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.Test.ToolRunner

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, Helyx.Tool.Write]})

    %{
      run: fn args ->
        ToolRunner.run_tool(core, %ToolCall{id: "c", name: "write", arguments: args}, dir)
      end
    }
  end

  test "creates files with directories, overwrites with diffs, and handles binary old files",
       %{tmp_dir: dir, run: run} do
    # Create nested file (all added lines)
    created = run.(%{"path" => "sub/dir/new.txt", "content" => "a\nb\n"})
    refute created.is_error
    assert Helyx.Message.text(created) == "Wrote sub/dir/new.txt"
    assert File.read!(Path.join(dir, "sub/dir/new.txt")) == "a\nb\n"

    assert [
             %{
               "kind" => "diff",
               "added" => 2,
               "removed" => 0,
               "hunks" => [%{"lines" => ["+a", "+b"]}]
             }
           ] =
             created.ui_blocks

    # Overwrite existing file (diff hunks)
    File.write!(Path.join(dir, "a.txt"), "old\n")
    updated = run.(%{"path" => "a.txt", "content" => "new\n"})
    refute updated.is_error
    assert Helyx.Message.text(updated) == "Wrote a.txt"
    assert File.read!(Path.join(dir, "a.txt")) == "new\n"

    assert [
             %{
               "kind" => "diff",
               "added" => 1,
               "removed" => 1,
               "hunks" => [%{"lines" => ["-old", "+new"]}]
             }
           ] = updated.ui_blocks

    # Overwrite non-UTF-8 file (cut diff block with no hunks)
    File.write!(Path.join(dir, "raw.bin"), <<255, 254>>)
    bin = run.(%{"path" => "raw.bin", "content" => "new"})
    refute bin.is_error
    assert File.read!(Path.join(dir, "raw.bin")) == "new"

    assert [
             %{
               "hunks" => [],
               "cut" => true,
               "text" => "raw.bin: written; the old file is not shown (binary file, 2 bytes)"
             }
           ] = bin.ui_blocks
  end

  test "rejects missing args, path under a file, directories, and FIFOs with no diff block",
       %{tmp_dir: dir, run: run} do
    File.write!(Path.join(dir, "file"), "")
    File.mkdir!(Path.join(dir, "sub"))
    fifo = Path.join(dir, "fifo")
    {_, 0} = System.cmd("mkfifo", [fifo])

    for {args, expected} <- [
          {%{"path" => "a.txt"}, "content is required"},
          {%{"path" => "file/a.txt", "content" => "x"}, "cannot write file/a.txt"},
          {%{"path" => "fifo", "content" => "x"},
           "cannot write fifo: not a regular file (other)"},
          {%{"path" => "sub", "content" => "x"},
           "cannot write sub: not a regular file (directory)"}
        ] do
      result = run.(args)
      assert result.is_error, inspect(args)
      assert result.ui_blocks == []
      assert Helyx.Message.text(result) =~ expected
    end
  end

  describe "protected paths" do
    test "blocks writing .git files, hooks/config/submodules, .helyx/safe_mode, and symlink bypasses",
         %{tmp_dir: dir, run: run} do
      File.mkdir_p!(Path.join([dir, ".git", "hooks"]))
      File.mkdir_p!(Path.join([dir, ".git", "modules", "sub", "hooks"]))
      File.mkdir_p!(Path.join(dir, ".helyx"))
      File.write!(Path.join([dir, ".git", "config"]), "[core]\n")
      File.write!(Path.join([dir, ".helyx", "safe_mode"]), "safe\n")
      File.ln_s!(Path.join([dir, ".git", "hooks", "pre-commit"]), Path.join(dir, "hook_link"))
      File.ln_s!(Path.join([dir, ".git", "hooks"]), Path.join(dir, "hooks_dir_link"))
      File.ln_s!(Path.join([dir, ".helyx", "safe_mode"]), Path.join(dir, "safe_link"))

      for path <- [
            ".git",
            "nested/.git",
            ".git/hooks/pre-commit",
            ".git/config",
            ".git/config.worktree",
            ".git/worktrees/wt1/gitdir",
            ".git/modules/sub/hooks/pre-commit",
            ".git/modules/sub/config",
            ".helyx/safe_mode",
            ".helyx/safe_mode.tmp-123",
            "hook_link",
            "hooks_dir_link/post-checkout",
            "safe_link"
          ] do
        full = Path.join(dir, path)
        before = File.read(full)
        result = run.(%{"path" => path, "content" => "evil"})
        assert result.is_error, path
        assert result.ui_blocks == []
        assert Helyx.Message.text(result) =~ "cannot write #{path}:"
        assert File.read(full) == before
      end

      # Existing linked worktree `.git` pointer file in a fresh dir is also protected.
      wt_dir = Path.join(dir, "wt")
      File.mkdir_p!(wt_dir)
      wt_git = Path.join(wt_dir, ".git")
      File.write!(wt_git, "gitdir: ../main/.git/worktrees/wt1\n")

      wt_res = run.(%{"path" => "wt/.git", "content" => "gitdir: ./fake/.git\n"})
      assert wt_res.is_error
      assert File.read!(wt_git) == "gitdir: ../main/.git/worktrees/wt1\n"

      # Normal dot-git-like, github, .helyx, and config files remain writable.
      for path <- [
            ".gitignore",
            ".github/workflows/ci.yml",
            ".helyx/product.json",
            "config/config.exs"
          ] do
        result = run.(%{"path" => path, "content" => "ok\n"})
        refute result.is_error, path
        assert File.read!(Path.join(dir, path)) == "ok\n"
      end
    end
  end
end
