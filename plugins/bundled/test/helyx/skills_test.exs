defmodule Helyx.SkillsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Helyx.Message
  alias Helyx.Skills

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    cwd = Path.join(repo, "sub")
    home = Path.join(dir, "home")
    for path <- [Path.join(repo, ".git"), cwd, home], do: File.mkdir_p!(path)
    %{repo: repo, cwd: cwd, home: home}
  end

  defp write_raw(root, name, content) do
    dir = Path.join([root, ".agents/skills", name])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "SKILL.md"), content)
    dir
  end

  defp skill(root, name, fm \\ nil, body \\ "Body.\n") do
    fm = fm || "name: #{name}\ndescription: Does #{name}.\n"
    write_raw(root, name, "---\n#{fm}---\n#{body}")
  end

  defp names(scan), do: Enum.map(scan.skills, & &1.name)

  defp exact_bytes(n), do: String.duplicate("é", div(n, 2)) <> String.duplicate("x", rem(n, 2))

  defp assert_rejected(notices, cases) do
    assert length(notices) == length(cases)

    for {name, reason} <- cases do
      notice = Enum.find(notices, &String.contains?(&1, "/#{name} is not loaded:"))
      assert is_binary(notice) and notice =~ reason, name
    end
  end

  test "discovers nearest-first to git root, follows symlinks, formats catalog", ctx do
    %{tmp_dir: dir, repo: repo, cwd: cwd, home: home} = ctx
    assert Skills.scan(cwd, home) == %{skills: [], catalog: nil, notices: []}

    for {root, name} <- [{cwd, "near"}, {repo, "far"}, {home, "mine"}, {dir, "above"}],
        do: skill(root, name)

    target = skill(Path.join(dir, "store"), "linked")
    File.ln_s!(target, Path.join(cwd, ".agents/skills/linked"))

    scan = Skills.scan(cwd, home)
    assert names(scan) == ["linked", "near", "far", "mine"]
    assert scan.notices == []

    expected =
      "## Skills\n\nEach skill below is a folder of instructions for one kind of task. " <>
        "When a task matches a skill, load it with the skill tool before you start, " <>
        "and follow it.\n\n- linked: Does linked.\n- near: Does near.\n- far: Does far.\n" <>
        "- mine: Does mine."

    assert scan.catalog == expected
  end

  test "handles worktree .git, no-git roots, above-home order, and folder dedup", ctx do
    %{tmp_dir: dir, repo: repo, home: home} = ctx
    tree = Path.join(repo, "tree")
    File.mkdir_p!(tree)
    File.write!(Path.join(tree, ".git"), "gitdir: elsewhere\n")
    for {root, name} <- [{repo, "outer"}, {tree, "inner"}], do: skill(root, name)
    assert names(Skills.scan(tree, home)) == ["inner"]

    plain = Path.join(dir, "plain")
    work = Path.join(plain, "work")
    File.mkdir_p!(work)
    for {root, name} <- [{plain, "mine"}, {work, "near"}], do: skill(root, name)
    above = skill(dir, "ship")
    mine_ship = skill(plain, "ship")

    scan = Skills.scan(work, plain)
    assert names(scan) == ["near", "ship", "mine"]
    assert Enum.find(scan.skills, &(&1.name == "ship")).folder == above
    assert scan.notices == ["skill #{mine_ship} is hidden by #{above}"]

    # Repo skills folder symlinked to the user skills folder loads once.
    dup = Path.join(dir, "dup")
    for sub <- [".git", ".agents"], do: File.mkdir_p!(Path.join(dup, sub))
    skill(home, "only")
    File.ln_s!(Path.join(home, ".agents/skills"), Path.join(dup, ".agents/skills"))
    assert %{skills: [%{name: "only"}], notices: []} = Skills.scan(dup, home)
  end

  test "shadows duplicates with capped notices; broken skills do not hide", ctx do
    %{repo: repo, cwd: cwd, home: home} = ctx
    [near, far, mine] = for root <- [cwd, repo, home], do: skill(root, "ship")
    broken = skill(cwd, "fallback", "name: fallback\n")
    fallback = skill(home, "fallback")

    scan = Skills.scan(cwd, home)
    loaded = Enum.map(scan.skills, &{&1.name, &1.folder})
    assert loaded == [{"ship", near}, {"fallback", fallback}]

    assert scan.notices == [
             "skill #{broken} is not loaded: the frontmatter has no description string",
             "skill #{far} is hidden by #{near}",
             "skill #{mine} is hidden by #{near}"
           ]

    deep = Path.join([repo | List.duplicate(String.duplicate("é", 60), 6)])
    deep_near = skill(deep, "ship")
    [notice | _] = Skills.scan(deep, home).notices
    raw = "skill #{far} is hidden by #{deep_near}"

    assert byte_size(raw) > 1_024
    assert byte_size(notice) <= 1_024 and String.valid?(notice)
    assert String.starts_with?(raw, notice)
  end

  test "reads folded YAML and rejects invalid or unsafe frontmatter", %{cwd: cwd, home: home} do
    folded =
      "name: ok\ndescription: >\n  Folded: with a colon\n  on two lines\nlicense: MIT\n" <>
        "metadata:\n  version: \"1.0\"\nallowed-tools:\n  - Read\nwhen_to_use: x\n"

    skill(cwd, "ok", folded)

    bomb =
      Enum.map_join(1..8, "", fn l ->
        "l#{l}: &l#{l}\n" <> String.duplicate("  - *l#{l - 1}\n", 10)
      end)

    deep = String.duplicate("[", 30_000) <> String.duplicate("]", 30_000)
    bomb_yaml = "name: bomb\ndescription: x\nl0: &l0 [x]\n" <> bomb <> "x: #{deep}\n"
    unsafe = "frontmatter cannot use YAML anchors, aliases, or tags"

    bad_names =
      for b <- ["d-", "-e", "f--g", "Hh"], do: {b, "name: #{b}\ndescription: x\n", "1 to 64"}

    invalid =
      [
        {"a", "description: x\n", "no name string"},
        {"c", "name: other\ndescription: x\n", "not the folder name"},
        {"i", "name: i\ndescription: \"\"\n", "no description string"},
        {"k", "- a list\n", "YAML mapping"},
        {"bomb", bomb_yaml, unsafe},
        {"raw", "name: raw\ndescription: !!binary /w==\n", unsafe},
        {"anchor", "name: &a anchor\ndescription: x\n", unsafe},
        {"alias", "name: alias\ndescription: *a\n", unsafe}
      ] ++ bad_names

    for {name, yaml, _} <- invalid, do: skill(cwd, name, yaml)

    scan = Skills.scan(cwd, home)
    assert [%{name: "ok", description: "Folded: with a colon on two lines\n"}] = scan.skills
    assert String.ends_with?(scan.catalog, "\n- ok: Folded: with a colon on two lines ")
    assert_rejected(scan.notices, Enum.map(invalid, &{elem(&1, 0), elem(&1, 2)}))
  end

  property "a scan of any frontmatter gives skills or notices", %{cwd: cwd, home: home} do
    chars = Enum.concat([?a..?c, ~c":-'\"|>&*!#[]{}\\ \t\n12+"])

    check all(yaml <- StreamData.string(chars, max_length: 120), max_runs: 100) do
      skill(cwd, "gen", "name: gen\ndescription: " <> yaml <> "\n")
      %{skills: skills, notices: notices} = Skills.scan(cwd, home)
      assert length(skills) + length(notices) == 1
    end
  end

  test "enforces field/file-size bounds and drops invalid files", %{cwd: cwd, home: home} do
    {long64, long65} = {String.duplicate("a", 64), String.duplicate("b", 65)}
    for name <- [long64, long65], do: skill(cwd, name)
    skill(cwd, "d-ok", "name: d-ok\ndescription: #{String.duplicate("é", 1_024)}\n")
    skill(cwd, "d-bad", "name: d-bad\ndescription: #{String.duplicate("é", 1_025)}\n")

    for {name, size} <- [{"f-ok", 65_536}, {"f-bad", 65_537}] do
      h = "---\nname: #{name}\ndescription: x\n---\n"
      dir = write_raw(cwd, name, h <> exact_bytes(size - byte_size(h)))
      assert File.stat!(Path.join(dir, "SKILL.md")).size == size, name
    end

    write_raw(cwd, "bin-md", <<"---\nname: b\ndescription: ", 0xFF, "\n---\n">>)

    root = Path.join(cwd, ".agents/skills")
    for p <- ["dir-md/SKILL.md", "dangling", "empty-dir"], do: File.mkdir_p!(Path.join(root, p))
    File.ln_s!(Path.join(root, "missing"), Path.join([root, "dangling", "SKILL.md"]))
    File.write!(Path.join(root, "README"), "x")

    scan = Skills.scan(cwd, home)
    assert names(scan) == Enum.sort([long64, "d-ok", "f-ok"])

    assert_rejected(scan.notices, [
      {long65, "the name must be 1 to 64"},
      {"d-bad", "the description is over 1024 characters"},
      {"f-bad", "over the 65536-byte limit"},
      {"dir-md", "not a regular file (directory)"},
      {"bin-md", "binary file, 31 bytes"}
    ])
  end

  test "reads at most 200 skill folders, dropping user folders first", %{cwd: cwd, home: home} do
    for i <- 1..199, do: skill(cwd, "p#{String.pad_leading("#{i}", 3, "0")}", "name: x\n")
    for {root, name} <- [{cwd, "z-last"}, {home, "mine"}, {home, "more"}], do: skill(root, name)

    scan = Skills.scan(cwd, home)
    assert names(scan) == ["z-last"]
    assert length(scan.notices) == 200
    assert List.last(scan.notices) == "2 more skill folders were not read: at most 200"

    File.rm_rf!(Path.join(home, ".agents/skills/more"))
    notice = List.last(Skills.scan(cwd, home).notices)
    assert notice == "1 more skill folders were not read: at most 200"

    File.rm_rf!(Path.join(home, ".agents/skills/mine"))
    assert length(Skills.scan(cwd, home).notices) == 199
  end

  test "caps catalog at 16,384 bytes and reports omitted skills", %{cwd: cwd, home: home} do
    skill(cwd, "s05", "name: s05\ndescription: c\n")
    budget = 16_384 - (byte_size(Skills.scan(cwd, home).catalog) - byte_size("\n- s05: c"))

    desc = fn bytes ->
      String.duplicate("😀", div(bytes, 4)) <> String.duplicate("a", rem(bytes, 4))
    end

    last = budget - 4 * 8 - 3 * 4_040
    for i <- 1..3, do: skill(cwd, "s0#{i}", "name: s0#{i}\ndescription: #{desc.(4_040)}\n")
    skill(cwd, "s04", "name: s04\ndescription: #{desc.(last)}\n")

    scan = Skills.scan(cwd, home)
    assert names(scan) == ["s01", "s02", "s03", "s04"]
    assert byte_size(scan.catalog) == 16_384
    assert scan.notices == ["1 skills were left out: the skill list has at most 16384 bytes"]

    skill(cwd, "s04", "name: s04\ndescription: #{desc.(last + 1)}\n")
    assert names(Skills.scan(cwd, home)) == ["s01", "s02", "s03"]
  end

  test "formats load text, caps folder path, and fits 64 KiB emojis", %{cwd: cwd, home: home} do
    dir = skill(cwd, "ship", nil, Enum.map_join(1..2_500, "\n", &"line #{&1}"))
    [loaded] = Skills.scan(cwd, home).skills
    text = Skills.text(loaded)

    prefix =
      "<skill name=\"ship\">\nFolder: #{dir} (relative paths in this skill resolve against it)" <>
        "\n\n---\nname: ship\n"

    assert String.starts_with?(text, prefix)
    assert text =~ "[truncated: showing lines 1-2000 of 2504; read again with offset 2001]"
    assert String.ends_with?(text, "\n</skill>")
    assert byte_size(text) < Message.max_result_bytes()

    for {folder, shown} <- [{2_048, 2_048}, {2_049, 2_048}] do
      capped = Skills.text(%{loaded | folder: String.duplicate("é", folder)})
      assert capped =~ "\nFolder: #{String.duplicate("é", shown)} (relative paths", "#{folder}"
    end

    head = "---\nname: a\ndescription: x\n---\n"
    write_raw(cwd, "a", head <> String.duplicate("😀", div(65_536 - byte_size(head), 4)))
    [emoji_skill | _] = Skills.scan(cwd, home).skills
    assert emoji_skill.name == "a"
    assert byte_size(Skills.text(emoji_skill)) <= Message.max_result_bytes()
  end

  test "checks loaded? and expands /skill commands", %{cwd: cwd, home: home} do
    skill(cwd, "implement")
    [loaded] = Skills.scan(cwd, home).skills
    text = Skills.text(loaded)
    call = %Message.ToolCall{id: "c", name: "skill", arguments: %{}}
    read_call = %{call | name: "read"}

    for {label, msgs, name, expected} <- [
          {"user message", [Message.user(text)], "implement", true},
          {"ok skill result", [Message.tool_result(call, {:ok, text})], "implement", true},
          {"error skill result", [Message.tool_result(call, {:error, text})], "implement", false},
          {"other tool", [Message.tool_result(read_call, {:ok, text})], "implement", false},
          {"prefix name", [Message.user(text)], "implemen", false},
          {"leading text", [Message.user("x" <> text)], "implement", false},
          {"empty", [], "implement", false}
        ] do
      assert Skills.loaded?(msgs, name) == expected, label
    end

    for {input, expected} <- [
          {"/implement 730", text <> "\n\n730"},
          {"  /implement\n\n730 and more\n", text <> "\n\n730 and more"},
          {"/implement", text},
          {"/implement   ", text}
        ] do
      assert Skills.expand(input, cwd, home) == expected, inspect(input)
    end

    for bad <- ["/implements 1", "/other", "implement", "say /implement"] do
      assert Skills.expand(bad, cwd, home) == nil, bad
    end
  end
end
