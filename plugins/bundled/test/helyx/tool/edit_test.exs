defmodule Helyx.Tool.EditTest do
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.Test.ToolRunner

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake, Helyx.Tool.Edit]})

    %{
      run: fn args ->
        ToolRunner.run_tool(core, %ToolCall{id: "c", name: "edit", arguments: args}, dir)
      end
    }
  end

  test "replaces exact and normalized matches and emits a diff block", %{tmp_dir: dir, run: run} do
    path = Path.join(dir, "b.txt")
    File.write!(path, Enum.map_join(1..12, "\n", &"l#{&1}") <> "\n")

    result = run.(%{"path" => "b.txt", "old_text" => "l10\n", "new_text" => "TEN\n"})
    refute result.is_error
    assert Helyx.Message.text(result) == "Edited b.txt"
    assert File.read!(path) =~ "l9\nTEN\nl11\n"

    assert [
             %{
               "kind" => "diff",
               "path" => "b.txt",
               "added" => 1,
               "removed" => 1,
               "hunks" => [hunk]
             }
           ] = result.ui_blocks

    assert hunk["old_start"] == 10 - Helyx.Diff.context_lines()
    changed = Enum.find_index(hunk["lines"], &String.starts_with?(&1, "-"))
    assert hunk["old_start"] + changed == 10
    assert Enum.at(hunk["lines"], changed + 1) == "+TEN"

    # Normalized match also produces a diff of the matched line.
    File.write!(path, "a\nb\nc\nx \u2018q\u2019 y\nz\n")
    norm = run.(%{"path" => "b.txt", "old_text" => "x 'q' y", "new_text" => "w"})
    refute norm.is_error
    assert [%{"kind" => "diff", "hunks" => [nhunk]}] = norm.ui_blocks
    nchanged = Enum.find_index(nhunk["lines"], &String.starts_with?(&1, "-"))
    assert nhunk["old_start"] + nchanged == 4
    assert Enum.at(nhunk["lines"], nchanged) == "-x \u2018q\u2019 y"
  end

  test "rejects bad inputs, missing/binary/dir/absent/ambiguous/overlapping files without touching disk",
       %{tmp_dir: dir, run: run} do
    File.write!(Path.join(dir, "raw.bin"), <<"a", 255, "b">>)
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\none\n")
    File.write!(Path.join(dir, "aaa.txt"), "aaa")
    File.mkdir!(Path.join(dir, "sub"))

    for {args, expected} <- [
          {%{"path" => "raw.bin", "old_text" => "a", "new_text" => "b"}, "binary file"},
          {%{"path" => "a.txt", "old_text" => "missing", "new_text" => "x"},
           "old_text not found in a.txt"},
          {%{"path" => "a.txt", "old_text" => "one", "new_text" => "x"},
           "old_text matches more than once in a.txt; make it unique"},
          {%{"path" => "aaa.txt", "old_text" => "aa", "new_text" => "x"},
           "old_text matches more than once in aaa.txt; make it unique"},
          {%{"path" => "a.txt", "old_text" => "", "new_text" => "x"},
           "old_text must be a string of at least 1 byte"},
          {%{"path" => "sub", "old_text" => "a", "new_text" => "b"},
           "cannot read sub: not a regular file (directory)"},
          {%{"path" => "nope", "old_text" => "a", "new_text" => "b"},
           "cannot read nope: no such file or directory"}
        ] do
      result = run.(args)
      assert result.is_error, inspect(args)
      assert result.ui_blocks == []
      assert Helyx.Message.text(result) =~ expected
    end

    assert File.read!(Path.join(dir, "raw.bin")) == <<"a", 255, "b">>
    assert File.read!(Path.join(dir, "a.txt")) == "one\ntwo\none\n"
    assert File.read!(Path.join(dir, "aaa.txt")) == "aaa"
  end

  describe "normalized match" do
    setup %{tmp_dir: dir, run: run} do
      edit = fn content, old, new ->
        File.write!(Path.join(dir, "n.txt"), content)
        result = run.(%{"path" => "n.txt", "old_text" => old, "new_text" => new})
        {result, File.read!(Path.join(dir, "n.txt"))}
      end

      %{edit: edit}
    end

    test "quotes, dashes, NFKC, trailing spaces, CRLF, BOM, and exact-wins precedence",
         %{edit: edit} do
      dash_cases =
        for dash <- [
              "\u2010",
              "\u2011",
              "\u2012",
              "\u2013",
              "\u2014",
              "\u2015",
              "\u2212",
              "\uFE58"
            ],
            do: {"x #{dash} y\n", "x - y", "ok", "ok\n"}

      cases =
        dash_cases ++
          [
            # Curly quotes both ways
            {"a \u2018x\u2019 \u201Cy\u201D\nkeep \u2019\n", "'x' \"y\"", "z",
             "a z\nkeep \u2019\n"},
            {"say 'hi'\n", "say \u2018hi\u2019", "bye", "bye\n"},
            # NFKC forms (decomposed é and NBSP)
            {"cafe\u0301\u00A0bar\n", "caf\u00E9 bar", "x", "x\n"},
            # Trailing spaces inside/after/before match
            {"keep  \nfoo \t\nbar\u00A0\nkeep\t\n", "foo\nbar  ", "new",
             "keep  \nnew\u00A0\nkeep\t\n"},
            {"x \u2018a\u2019   \nnext\n", "x 'a'", "y", "y   \nnext\n"},
            {"a\u2014  \nb\n", "-\nb", "-\nc", "a-\nc\n"},
            {"x  \n\u2018b\u2019\n", "\n'b'", "\nc", "x  \nc\n"},
            # Exact wins over normalized; ligature whole-grapheme match
            {"a - b\na \u2013 b\n", "a - b", "x", "x\na \u2013 b\n"},
            {"\uFB01x\n", "fix", "y", "y\n"},
            # CRLF preserved in normalized path; exact path writes verbatim; LF stays LF
            {"one\r\ntwo \r\nthree\r\nmixed\nend\r\n", "two\nthree\n", "2\n3\n",
             "one\r\n2\r\n3\r\nmixed\nend\r\n"},
            {"one\r\ntwo\r\n", "two", "2\n2b\r\n2c", "one\r\n2\n2b\r\n2c\r\n"},
            {"a\r\nfoo\r\nz\r\n", "\nfoo", "", "a\r\r\nz\r\n"},
            {"\u2018one\u2019\ntwo\r\n", "'one'", "1\n1b", "1\n1b\ntwo\r\n"},
            # BOM preserved at start, replaced when in old_text, literal U+FEFF in middle
            {"\uFEFFa \u2014 b\nc\n", "a - b", "x", "\uFEFFx\nc\n"},
            {"\uFEFFab\n", "ab", "x", "\uFEFFx\n"},
            {"\uFEFFab\ncd\n", "\uFEFFab", "x", "x\ncd\n"},
            {"\uFEFFa \u2014 b\n", "\uFEFFa - b", "\uFEFFx", "\uFEFFx\n"},
            {"b\uFEFFb\n", "\uFEFFb", "c", "bc\n"}
          ]

      for {content, old, new, expected} <- cases do
        {result, after_edit} = edit.(content, old, new)
        refute result.is_error, inspect({content, old})
        assert after_edit == expected
      end
    end

    test "rejects ambiguous, overlapping, whitespace-only, grapheme-splitting, and absent normalized matches",
         %{edit: edit} do
      for {content, old, expected_err} <- [
            {"a \u2013 b\na \u2014 b\n", "a - b", "matches more than once"},
            {"\u2013\u2014\u2212", "--", "matches more than once"},
            {"ab\n", "  ", "old_text not found"},
            {"\uFB01x\n", "ix", "old_text not found"},
            {"\u2018x\u0600 \nnext\n", "'x\u0600", "old_text not found"},
            {"a \u2014 b\n", "a + b", "old_text not found"}
          ] do
        {result, after_edit} = edit.(content, old, "x")
        assert result.is_error, inspect({content, old})
        assert Helyx.Message.text(result) =~ expected_err
        assert after_edit == content
      end
    end

    test "matches across the 64 KiB normalization chunk boundary", %{edit: edit} do
      for pad <- 65_530..65_540 do
        filler = String.duplicate("x", pad - 1) <> "\n"
        content = filler <> "a \u2014\u00E9 b  \nc\u2019\n"
        {result, after_edit} = edit.(content, "a -\u00E9 b\nc'", "z")
        refute result.is_error, inspect(pad)
        assert after_edit == filler <> "z\n"
      end
    end
  end

  describe "protected paths" do
    test "blocks editing .git worktree files, hooks/config/submodules, .helyx/safe_mode, and symlink bypasses",
         %{tmp_dir: dir, run: run} do
      File.mkdir_p!(Path.join([dir, ".git", "hooks"]))
      File.mkdir_p!(Path.join([dir, ".git", "modules", "sub", "hooks"]))
      File.mkdir_p!(Path.join(dir, ".helyx"))
      File.write!(Path.join([dir, ".git", "hooks", "pre-commit"]), "hook\n")
      File.write!(Path.join([dir, ".git", "config"]), "[core]\n")
      File.write!(Path.join([dir, ".git", "modules", "sub", "hooks", "pre-commit"]), "subhook\n")
      File.write!(Path.join([dir, ".git", "modules", "sub", "config"]), "[core]\n")
      File.write!(Path.join([dir, ".helyx", "safe_mode"]), "safe\n")
      File.ln_s!(Path.join([dir, ".git", "config"]), Path.join(dir, "cfg_link"))
      File.ln_s!(Path.join([dir, ".git", "hooks"]), Path.join(dir, "hooks_dir_link"))
      File.ln_s!(Path.join([dir, ".helyx", "safe_mode"]), Path.join(dir, "safe_link"))

      wt_dir = Path.join(dir, "wt")
      File.mkdir_p!(wt_dir)
      File.write!(Path.join(wt_dir, ".git"), "gitdir: ../main/.git/worktrees/wt1\n")

      for {path, old} <- [
            {"wt/.git", "gitdir:"},
            {".git/hooks/pre-commit", "hook"},
            {".git/config", "[core]"},
            {".git/modules/sub/hooks/pre-commit", "subhook"},
            {".git/modules/sub/config", "[core]"},
            {".helyx/safe_mode", "safe"},
            {"cfg_link", "[core]"},
            {"hooks_dir_link/pre-commit", "hook"},
            {"safe_link", "safe"}
          ] do
        full = Path.join(dir, path)
        before = File.read!(full)
        result = run.(%{"path" => path, "old_text" => old, "new_text" => "evil"})
        assert result.is_error, path
        assert result.ui_blocks == []
        assert Helyx.Message.text(result) =~ "cannot edit #{path}:"
        assert File.read!(full) == before
      end

      # Normal dot-git-like, github, .helyx, and config files remain editable.
      for path <- [
            ".gitignore",
            ".github/workflows/ci.yml",
            ".helyx/product.json",
            "config/config.exs"
          ] do
        full = Path.join(dir, path)
        File.mkdir_p!(Path.dirname(full))
        File.write!(full, "before\n")
        result = run.(%{"path" => path, "old_text" => "before", "new_text" => "after"})
        refute result.is_error, path
        assert File.read!(full) == "after\n"
      end
    end
  end
end
