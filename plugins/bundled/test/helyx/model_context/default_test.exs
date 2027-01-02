defmodule Helyx.ModelContext.DefaultTest do
  use ExUnit.Case, async: true

  alias Helyx.Message
  alias Helyx.ModelContext.Default

  @moduletag :tmp_dir

  @max_total_bytes 2 * Helyx.Text.max_bytes()
  @max_value_bytes 4_096
  @max_carried_bytes 32_768
  @model %Helyx.ModelRef{provider: "fake", model: "m1"}

  # The chain starts at the filesystem root, so tests assert only on files
  # under their own temporary directory.

  defp system(home, cwd, opts \\ []) do
    opts = Keyword.merge([cwd: cwd, home: home, model: @model, session_id: "s1"], opts)
    Helyx.Context.system_text(Default.build(%Helyx.Context{}, opts))
  end

  defp write!(dir, rel, content) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp count(system, text), do: length(String.split(system, text)) - 1

  test "loads context files in order by precedence, deduping and skipping unreadable",
       %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    cwd = Path.join(dir, "code/empty/proj")
    File.mkdir_p!(Path.join(dir, "code/AGENTS.override.md"))
    write!(home, ".helyx/AGENTS.md", "global rules")
    write!(dir, "AGENTS.md", "top agents")
    write!(dir, "CLAUDE.md", "top claude")
    write!(dir, "code/CLAUDE.md", "code claude")
    write!(cwd, "AGENTS.override.md", "proj override")
    write!(cwd, "AGENTS.md", "proj agents")
    write!(cwd, "CLAUDE.md", "proj claude")

    built = system(home, cwd)
    assert built =~ "You are a helpful assistant."
    assert built =~ "## #{Path.join(home, ".helyx/AGENTS.md")}\n\nglobal rules"
    assert built =~ "## #{Path.join(cwd, "AGENTS.override.md")}\n\nproj override"
    assert built =~ ~r/global rules.*top agents.*code claude.*proj override/s
    assert count(built, "## #{dir}") == 4
    for skip <- ["top claude", "proj agents", "proj claude"], do: refute(built =~ skip, skip)

    assert count(system(home, Path.join(home, ".helyx")), "global rules") == 1

    sym_cwd = Path.join(dir, "sym")
    File.mkdir_p!(sym_cwd)
    File.ln_s!(Path.join(dir, "AGENTS.md"), Path.join(sym_cwd, "AGENTS.md"))
    sym_built = system(home, sym_cwd)
    assert count(sym_built, "top agents") == 1
    assert sym_built =~ "## #{Path.join(dir, "AGENTS.md")}\n\ntop agents"

    bad = Path.join(dir, "bad")
    write!(bad, "AGENTS.override.md", <<0xFF, 0xFE, "not utf8">>)
    write!(bad, "AGENTS.md", "bad fallback")
    write!(bad, "code/CLAUDE.md", "bad code")
    bad_built = system(home, Path.join(bad, "code"))
    assert bad_built =~ "bad code"

    refute bad_built =~ "bad fallback" or
             bad_built =~ "## #{Path.join(bad, "AGENTS.override.md")}"
  end

  test "truncates long context files and drops farthest files past the total byte cap",
       %{tmp_dir: dir} do
    trunc_dir = Path.join(dir, "trunc")
    write!(trunc_dir, "AGENTS.md", Enum.map_join(1..3_000, "\n", &"line #{&1}"))
    trunc = system(Path.join(dir, "home"), trunc_dir)
    assert trunc =~ "line 1\n" and not (trunc =~ "line 3000")
    assert trunc =~ ~r/\[truncated: showing lines 1-\d+ of 3000; read again with offset \d+\]/

    evict_dir = Path.join(dir, "evict")
    home = Path.join(evict_dir, "home")
    cwd = Path.join(evict_dir, "a/b/c")
    big = fn tag -> tag <> "\n" <> String.duplicate("x", Helyx.Text.max_bytes() - 1_000) end
    write!(home, ".helyx/AGENTS.md", "global rules")
    write!(evict_dir, "a/AGENTS.md", big.("a rules"))
    write!(evict_dir, "a/b/AGENTS.md", big.("b rules"))
    write!(cwd, "AGENTS.md", big.("c rules"))

    evicted = system(home, cwd)
    assert evicted =~ ~r/b rules.*c rules/s
    refute evicted =~ "a rules" or evicted =~ "global rules"

    [static_evicted, _session] =
      Default.build(%Helyx.Context{}, cwd: cwd, home: home, model: @model, session_id: "s1").system

    [base, _] = String.split(static_evicted, "\n\n## /", parts: 2)
    assert byte_size(static_evicted) - byte_size(base) <= @max_total_bytes

    for {extra, kept_far?} <- [{0, true}, {1, false}] do
      sub = Path.join(dir, "cap_#{extra}")
      cost = fn rel -> byte_size("## #{Path.join(sub, rel)}\n\n") + 2 end
      near_content = String.duplicate("é", 25_500)
      near_bytes = byte_size(near_content) + cost.("near/AGENTS.md")
      far_bytes = @max_total_bytes + extra - near_bytes - cost.("AGENTS.md")
      assert far_bytes <= Helyx.Text.max_bytes()
      write!(sub, "AGENTS.md", "far " <> String.duplicate("x", far_bytes - 4))
      write!(sub, "near/AGENTS.md", near_content)

      [static_built, _session] =
        Default.build(%Helyx.Context{},
          cwd: Path.join(sub, "near"),
          home: Path.join(sub, "home"),
          model: @model,
          session_id: "s1"
        ).system

      assert static_built =~ "far x" == kept_far? and static_built =~ "é", "extra=#{extra}"

      if extra == 0 do
        [prompt_base, _] = String.split(static_built, "\n\n## /", parts: 2)
        assert byte_size(static_built) - byte_size(prompt_base) == @max_total_bytes
      end
    end
  end

  test "user_text/2 expands a skill command of cwd and leaves other text unchanged",
       %{tmp_dir: dir} do
    cwd = Path.join(dir, "proj")
    home = Path.join(dir, "home")
    File.mkdir_p!(Path.join(cwd, ".git"))
    write!(cwd, ".agents/skills/ship/SKILL.md", "---\nname: ship\ndescription: Ship.\n---\nGo.\n")
    [skill] = Helyx.Skills.scan(cwd, home).skills
    load = Helyx.Skills.text(skill)

    for {input, expected} <- [
          {"/ship 730", load <> "\n\n730"},
          {"/ship", load},
          {"/none 730", "/none 730"},
          {"say /ship", "say /ship"}
        ] do
      assert Default.user_text(input, cwd: cwd, home: home) == expected, input
    end
  end

  describe "docs, session, and skills sections" do
    @topics [{"setup", ["README.md", "docs/setup.md"]}]

    defp docs_root!(dir) do
      root = Path.join(dir, "helyx")
      write!(root, "README.md", "readme")
      root
    end

    defp value(system, label) do
      [line] = for line <- String.split(system, "\n"), line =~ ~r/^#{label}: /, do: line
      String.replace_prefix(line, label <> ": ", "")
    end

    test "orders docs, session, and skills sections and enforces docs requirements and store cap",
         %{tmp_dir: dir} do
      root = docs_root!(dir)
      home = Path.join(dir, "home")
      write!(dir, "AGENTS.md", "proj rules")

      full =
        system(home, dir,
          base_prompt: "Custom prompt",
          docs_root: root,
          docs_map: @topics,
          docs_rule: "Read on request.",
          session_dir: Path.join(dir, "sessions/proj")
        )

      for line <- [
            "README: #{root}/README.md\n",
            "Docs: #{root}/docs/\n"
          ] do
        assert full =~ line, line
      end

      order = ~r/\ACustom prompt\n\n## Docs\n\nRead on request\..*proj rules.*## This session/s
      assert full =~ order
      [_, section] = Regex.run(~r/\n\n(## This session\n.*)\z/s, full)

      assert section ==
               "## This session\n\nWorking directory: #{dir}\nModel: fake/m1\nSession id: s1\n" <>
                 "Session directory: #{dir}/sessions/proj"

      no_rule = system(dir, dir, docs_root: root, docs_map: @topics)
      assert no_rule =~ "## Docs\n\nDocs root: #{root}\n"
      assert no_rule =~ "- setup: README.md, docs/setup.md\n\n## "

      plain = system(home, dir)

      assert String.starts_with?(
               plain,
               "You are a helpful assistant. Work with the tools provided."
             )

      assert plain =~ "## This session" and plain =~ "Session directory: not saved"

      largest =
        byte_size(plain) + 4 * @max_value_bytes + Helyx.Skills.max_catalog_bytes() +
          @max_total_bytes + 64

      assert largest < Helyx.Store.max_system_bytes()

      bad_root = Path.join(dir, "bad_helyx")
      File.mkdir_p!(Path.join(bad_root, "README.md"))

      for {label, opts} <- [
            {"missing map", [docs_root: root]},
            {"missing root", [docs_map: @topics]},
            {"non-regular README", [docs_root: bad_root, docs_map: @topics]}
          ] do
        built = system(home, dir, opts)
        refute built =~ "## Docs", label
        assert built =~ "## This session", label
      end

      cwd = Path.join(dir, "repo")
      File.mkdir_p!(Path.join(cwd, ".git"))
      write!(cwd, ".agents/skills/probe/SKILL.md", "---\nname: probe\ndescription: Probe.\n---\n")

      build_tools = fn tools ->
        opts = [cwd: cwd, home: home, model: @model, session_id: "s1"]
        Default.build(%Helyx.Context{tools: tools}, opts)
      end

      skill_tool = %{name: "skill", description: "", parameters: %{}}
      built_skill = build_tools.([skill_tool])
      with_skill = Helyx.Context.system_text(built_skill)

      # Static workspace sections (including Skills) precede per-session metadata as a separate block
      # so multiple sessions in the same workspace share the cached prefix.
      assert [static_block, session_block] = built_skill.system
      assert static_block =~ "## Skills" and static_block =~ "- probe: Probe."
      refute static_block =~ "## This session"
      assert session_block =~ "## This session"
      assert count(with_skill, "## Skills") == 1

      built_other_session =
        Default.build(%Helyx.Context{tools: [skill_tool]},
          cwd: cwd,
          home: home,
          model: @model,
          session_id: "s2"
        )

      assert hd(built_other_session.system) == static_block

      # An empty base_prompt in an empty workspace omits the empty static block instead of emitting "".
      empty_dir = Path.join(dir, "empty_ws")
      File.mkdir_p!(empty_dir)

      empty_built =
        Default.build(%Helyx.Context{},
          cwd: nil,
          home: empty_dir,
          model: @model,
          session_id: "s-empty",
          base_prompt: ""
        )

      assert [only_session] = empty_built.system
      assert only_session =~ "## This session"
      assert {:ok, _} = Helyx.Session.Stream.prepare(nil, nil, empty_built, [])

      refute Helyx.Context.system_text(
               build_tools.([%{name: "read", description: "", parameters: %{}}])
             ) =~
               "## Skills"

      File.rm_rf!(Path.join(cwd, ".agents"))
      refute Helyx.Context.system_text(build_tools.([skill_tool])) =~ "## Skills"
    end

    test "sanitizes line breaks and invalid UTF-8 and caps values on whole UTF-8 characters",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      exact = String.duplicate("a", @max_value_bytes)
      under = String.duplicate("a", @max_value_bytes - 1)

      for {label, id, expected} <- [
            {"under cap", under, under},
            {"exact cap", exact, exact},
            {"over cap", exact <> "b", exact},
            {"multibyte exact", String.duplicate("é", 2_049), String.duplicate("é", 2_048)},
            {"multibyte split", "a" <> String.duplicate("é", 2_048),
             "a" <> String.duplicate("é", 2_047)}
          ] do
        assert value(system(home, dir, session_id: id), "Session id") == expected, label
      end

      invalid = system(home, dir, session_dir: <<"/x", 0xFF, "\ny">>)
      assert value(invalid, "Session directory") == "/x y"

      cwd = Path.join(dir, "a\r\nb\nc\rd\ve\ff\u0085g\u2028h\u2029i")
      breaks = system(home, cwd, docs_root: docs_root!(dir))
      assert value(breaks, "Working directory") == Path.join(dir, "a b c d e f g h i")
      assert breaks =~ "\n## This session\n\nWorking directory: "
    end
  end

  describe "the skills loaded before a summary" do
    defp user(id, text), do: %{Message.user(text) | id: id}
    defp summary(id), do: %Helyx.Summary{text: "old", first_kept_id: id, tokens_before: 1}

    defp load(name, body \\ "body"),
      do: ~s(<skill name="#{name}">\nFolder: /f\n\n#{body}\n</skill>)

    defp skill_result(id, text, is_error \\ false) do
      call = %Message.ToolCall{id: "c-" <> id, name: "skill", arguments: %{}}
      %{Message.tool_result(call, if(is_error, do: {:error, text}, else: {:ok, text})) | id: id}
    end

    defp messages(list, sum, dir) do
      opts = [cwd: dir, home: dir, model: @model, session_id: "s1", summary: sum]
      Default.build(%Helyx.Context{messages: list}, opts).messages
    end

    defp carried_text(list, dir) do
      list |> messages(summary("k"), dir) |> Enum.at(-2) |> Message.text()
    end

    test "carries summarized skills newest-first, integrates with Summary, and skips excluded",
         %{tmp_dir: dir} do
      before = [
        user("u0", load("ship", "first-text")),
        user("u1", load("ship", "second-text") <> "\n\n730"),
        skill_result("r1", load("tdd")),
        user("u2", "go on")
      ]

      kept = [user("u3", "next")]
      result = messages(before ++ kept, summary("u3"), dir)
      {built, [carried | ^kept]} = Enum.split(result, 4)

      assert built == before and carried.role == :user and carried.id == nil
      text = Message.text(carried)

      assert text =~
               ~r/\A.*\n\n<skill name="tdd">.*<\/skill>\n\n<skill name="ship">.*<\/skill>\z/s

      assert text =~ "second-text" and count(text, ~s(<skill name="ship">)) == 1
      refute text =~ "first-text" or text =~ "730"

      compacted =
        Helyx.Compaction.Summary.compact(%Helyx.Context{messages: result},
          summary: summary("u3"),
          trigger: nil
        )

      assert [framed, carried_out, "next"] = Enum.map(compacted.messages, &Message.text/1)
      assert framed =~ "<summary>" and carried_out =~ ~s(<skill name="ship">)

      basic = [user("u1", load("ship")), user("u2", "next")]
      read_call = %Message.ToolCall{id: "c", name: "read", arguments: %{}}
      other_tool = %{Message.tool_result(read_call, {:ok, load("b")}) | id: "r2"}

      excluded = [
        user("u1", load("a")),
        skill_result("r1", load("c"), true),
        other_tool,
        user("u2", "next"),
        skill_result("r3", load("a"))
      ]

      for {label, list, sum} <- [
            {"nil summary", basic, nil},
            {"cut at first", basic, summary("u1")},
            {"missing id", basic, summary("gone")},
            {"reloaded, error, other tool", excluded, summary("u2")}
          ] do
        assert messages(list, sum, dir) == list, label
      end
    end

    test "caps carried skills at 5 bodies and #{@max_carried_bytes} bytes with exact boundary",
         %{tmp_dir: dir} do
      big = load("big", String.duplicate("x", @max_carried_bytes))
      small = for n <- 1..6, do: user("u#{n}", load("s#{n}"))
      text = carried_text([user("u0", big) | small] ++ [user("k", "next")], dir)

      for n <- 2..6, do: assert(text =~ ~s(<skill name="s#{n}">), "s#{n}")
      refute text =~ ~s(<skill name="s1">) or text =~ ~s(<skill name="big">)
      assert text =~ ~r/\bs1\b.*load it again/ and text =~ ~r/\bbig\b.*load it again/

      bodies = for n <- 1..5, do: user("b#{n}", load("b#{n}", String.duplicate("y", 6_000)))
      names = for n <- 1..1_000, do: user("n#{n}", load("name-#{n}"))
      many = carried_text(names ++ bodies ++ [user("k", "next")], dir)
      assert byte_size(many) <= @max_carried_bytes and count(many, "<skill name=") == 5

      named =
        for [_, n] <- Regex.scan(~r/The skill name-(\d+) was loaded too/, many),
            do: String.to_integer(n)

      assert [1_000 | _] = named
      assert named == Enum.to_list(1_000..List.last(named)//-1) and List.last(named) > 1

      carried = &carried_text([user("u1", &1), user("k", "next")], dir)
      tiny = load("x")
      intro = byte_size(carried.(tiny)) - byte_size(tiny) - 2
      fill = String.duplicate("z", @max_carried_bytes - intro - 2 - byte_size(tiny) + 4)

      exact = load("x", fill)
      assert byte_size(carried.(exact)) == @max_carried_bytes and carried.(exact) =~ exact

      over = carried.(load("x", fill <> "z"))
      refute over =~ ~s(<skill name="x">)
      assert over =~ "The skill x was loaded too"
    end
  end
end
