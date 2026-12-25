defmodule Helyx.SlashCommandsTest do
  use ExUnit.Case, async: true

  alias Helyx.SlashCommands
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  defp write_file!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp skill_md(name, desc, extra \\ "") do
    """
    ---
    name: #{name}
    description: #{desc}
    #{extra}---
    Skill body.
    """
  end

  test "discovers shared skills, provider-specific disk commands/skills, and runtime commands",
       %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    repo = Path.join(dir, "repo")
    nested = Path.join(repo, "sub/pkg")
    File.mkdir_p!(Path.join(repo, ".git"))
    File.mkdir_p!(nested)

    # Shared .agents/skills (project + user) + invalid mismatched folder name rejected
    write_file!(
      Path.join(repo, ".agents/skills/shared-skill/SKILL.md"),
      skill_md("shared-skill", "Shared project skill")
    )

    write_file!(
      Path.join(repo, ".agents/skills/old-name/SKILL.md"),
      skill_md("mismatched", "Should be rejected by shared skill validation")
    )

    write_file!(
      Path.join(home, ".agents/skills/user-skill/SKILL.md"),
      skill_md("user-skill", "Shared user skill")
    )

    # Claude Code commands: nested colon-separated, unquoted bracket hints, deep folder, unsafe YAML
    write_file!(
      Path.join(repo, ".claude/commands/git/commit.md"),
      "---\ndescription: Create a git commit\nargument-hint: [message]\n---\nBody"
    )

    write_file!(
      Path.join(repo, ".claude/commands/pr.md"),
      "---\r\ndescription: Open PR\r\nargument-hint: [pr-number] [priority]\r\n---\r\nBody"
    )

    write_file!(
      Path.join(repo, ".claude/commands/a/b/c/d/e/too-deep.md"),
      "---\ndescription: Beyond max depth\n---\nBody"
    )

    write_file!(
      Path.join(repo, ".claude/commands/z.md"),
      "---\ndescription: Sibling after deep folder\n---\nBody"
    )

    write_file!(
      Path.join(home, ".claude/commands/plain.md"),
      "No frontmatter command"
    )

    write_file!(
      Path.join(home, ".claude/skills/claude-skill/SKILL.md"),
      skill_md("claude-skill", "Claude user skill", "argument-hint: [a] [b]\n")
    )

    write_file!(
      Path.join(repo, ".claude/commands/unsafe.md"),
      "---\na: &anchor\n  x: 1\ndescription: *anchor\n---\nBody"
    )

    # OpenCode commands & skills
    write_file!(
      Path.join(repo, ".opencode/commands/ship.md"),
      "---\ndescription: Ship changes\n---\nBody"
    )

    write_file!(
      Path.join(home, ".config/opencode/skills/oc-skill/SKILL.md"),
      skill_md("oc-skill", "OpenCode skill")
    )

    # Antigravity skills
    write_file!(
      Path.join(home, ".gemini/config/skills/agy-skill/SKILL.md"),
      skill_md("agy-skill", "Antigravity skill")
    )

    # Claude Code sees shared + claude commands/skills, nested git:commit with hint, unsafe falls back to empty desc.
    claude = SlashCommands.list(nil, nested, provider: "claude-code", home: home)
    by_name = Map.new(claude, &{&1["name"], &1})

    assert by_name["shared-skill"] == %{
             "name" => "shared-skill",
             "description" => "Shared project skill",
             "source" => "skill"
           }

    assert by_name["user-skill"]["source"] == "skill"

    assert by_name["git:commit"] == %{
             "name" => "git:commit",
             "description" => "Create a git commit",
             "hint" => "[message]",
             "source" => "command"
           }

    assert by_name["pr"] == %{
             "name" => "pr",
             "description" => "Open PR",
             "hint" => "[pr-number] [priority]",
             "source" => "command"
           }

    assert by_name["z"]["description"] == "Sibling after deep folder"
    refute Map.has_key?(by_name, "a:b:c:d:e:too-deep")
    assert by_name["plain"] == %{"name" => "plain", "description" => "", "source" => "command"}

    assert by_name["claude-skill"] == %{
             "name" => "claude-skill",
             "description" => "Claude user skill",
             "hint" => "[a] [b]",
             "source" => "skill"
           }

    assert by_name["unsafe"]["description"] == ""
    refute Map.has_key?(by_name, "mismatched")
    refute Map.has_key?(by_name, "old-name")
    refute Map.has_key?(by_name, "ship")

    # Codex sees shared .agents/skills (expanded by Helyx) and not Claude/OpenCode commands.
    codex =
      Map.new(SlashCommands.list(nil, nested, provider: "codex", home: home), &{&1["name"], &1})

    assert codex["shared-skill"]["source"] == "skill"
    refute Map.has_key?(codex, "git:commit")

    # OpenCode sees shared + opencode + claude skills.
    oc =
      Map.new(
        SlashCommands.list(nil, nested, provider: "opencode", home: home),
        &{&1["name"], &1}
      )

    assert oc["ship"]["source"] == "command"
    assert oc["oc-skill"]["source"] == "skill"
    assert oc["claude-skill"]["source"] == "skill"

    # Antigravity sees shared + ~/.gemini/config/skills.
    agy =
      Map.new(
        SlashCommands.list(nil, nested, provider: "antigravity", home: home),
        &{&1["name"], &1}
      )

    assert agy["agy-skill"]["source"] == "skill"

    # nil cwd still returns user-home commands/skills without crashing.
    home_only =
      Map.new(
        SlashCommands.list(nil, nil, provider: "claude-code", home: home),
        &{&1["name"], &1}
      )

    assert home_only["user-skill"]["source"] == "skill"
    assert home_only["claude-skill"]["source"] == "skill"
    refute Map.has_key?(home_only, "shared-skill")
  end

  test "commands.list WebSocket op serves disk + runtime harness commands and rejects bad cwd",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "proj")
    File.mkdir_p!(Path.join(repo, ".git"))

    write_file!(
      Path.join(repo, ".agents/skills/local-skill/SKILL.md"),
      skill_md("local-skill", "Project local skill")
    )

    core = :"cmd_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]})
    transport = start_supervised!({WebSocket, core: core, port: 0})
    port = WebSocket.port(transport)

    # Record runtime harness-advertised commands (both Claude bare strings and ACP maps)
    :ok =
      SlashCommands.record(core, "claude-code", repo, [
        "/compact",
        "plugin:deploy",
        "bad name with spaces",
        %{
          "name" => "local-skill",
          "description" => "Should not overwrite disk desc",
          "input" => %{"hint" => "[arg]"}
        },
        %{
          "name" => "review-pr",
          "description" => "Review a pull request",
          "input" => %{"hint" => "<pr>"}
        },
        %{
          "name" => "malformed-input",
          "description" => "Handles non-map input safely",
          "input" => "not-a-map"
        }
      ])

    socket = Client.open(port)
    on_exit(fn -> :gen_tcp.close(socket) end)

    assert %{"ok" => true, "result" => %{"commands" => commands}} =
             Client.request(socket, "1", "commands.list", %{
               "cwd" => repo,
               "provider" => "claude-code"
             })

    by_name = Map.new(commands, &{&1["name"], &1})

    assert by_name["compact"] == %{
             "name" => "compact",
             "description" => "",
             "source" => "harness"
           }

    assert by_name["plugin:deploy"]["source"] == "harness"

    assert by_name["review-pr"] == %{
             "name" => "review-pr",
             "description" => "Review a pull request",
             "hint" => "<pr>",
             "source" => "harness"
           }

    assert by_name["malformed-input"] == %{
             "name" => "malformed-input",
             "description" => "Handles non-map input safely",
             "source" => "harness"
           }

    # Disk entry keeps its description and source, while getting enriched with runtime hint.
    assert by_name["local-skill"] == %{
             "name" => "local-skill",
             "description" => "Project local skill",
             "hint" => "[arg]",
             "source" => "skill"
           }

    refute Map.has_key?(by_name, "bad name with spaces")

    # Runtime commands are isolated by provider and cwd.
    assert %{"ok" => true, "result" => %{"commands" => other_cmds}} =
             Client.request(socket, "2", "commands.list", %{
               "cwd" => repo,
               "provider" => "codex"
             })

    refute Enum.any?(other_cmds, &(&1["name"] == "plugin:deploy"))

    # Invalid or missing cwd is rejected cleanly.
    assert %{"ok" => false, "error" => %{"code" => "invalid_cwd"}} =
             Client.request(socket, "3", "commands.list", %{"cwd" => "relative/path"})

    assert %{"ok" => false, "error" => %{"code" => "invalid_cwd"}} =
             Client.request(socket, "3b", "commands.list", %{
               "cwd" => Path.join(dir, "does_not_exist")
             })

    # Omitting cwd succeeds.
    assert %{"ok" => true, "result" => %{"commands" => list}} =
             Client.request(socket, "4", "commands.list", %{})

    assert is_list(list)

    # Concurrent runtime command writes do not lose entries, and cores isolate their 64-entry caps.
    other_core = :"cmd_core_other_#{System.unique_integer([:positive])}"
    dirs = for i <- 1..16, do: Path.join(dir, "w#{i}")

    dirs
    |> Enum.with_index(1)
    |> Task.async_stream(
      fn {d, i} -> SlashCommands.record(core, "claude-code", d, ["cmd-#{i}"]) end,
      max_concurrency: 16
    )
    |> Stream.run()

    for {d, i} <- Enum.with_index(dirs, 1) do
      assert [%{"name" => "cmd-" <> n}] = SlashCommands.cached(core, "claude-code", d)
      assert n == Integer.to_string(i)
    end

    for i <- 1..70 do
      SlashCommands.record(other_core, "claude-code", Path.join(dir, "o#{i}"), ["other-#{i}"])
    end

    assert [%{"name" => "cmd-1"}] = SlashCommands.cached(core, "claude-code", hd(dirs))
  end
end
