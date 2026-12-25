defmodule Helyx.Tool.SkillTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Message, Session, Sessions, Skills}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Tool.Skill

  @moduletag :tmp_dir

  # A name that no home folder of a test machine holds.
  @name "probe-skill-471"

  setup %{tmp_dir: dir} do
    folder = Path.join(dir, ".agents/skills/#{@name}")
    Enum.each([Path.join(dir, ".git"), folder], &File.mkdir_p!/1)
    body = "---\nname: #{@name}\ndescription: Probe.\n---\nDo it.\n"
    File.write!(Path.join(folder, "SKILL.md"), body)
    [skill] = Enum.filter(Skills.scan(dir, System.user_home!()).skills, &(&1.name == @name))
    %{skill: skill}
  end

  defp load_call do
    id = "c#{System.unique_integer([:positive])}"
    [%ToolCall{id: id, name: "skill", arguments: %{"name" => @name}}]
  end

  # Runs one scripted turn, drains events through :turn_end, and stops the session.
  defp run_turn(core, dir, prompt, responses) do
    model = "skill_#{System.unique_integer([:positive])}"
    :ok = Fake.script(core, model, responses ++ [["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
    {:ok, _snapshot, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, prompt)
    messages = Enum.map(of_type(collect_until(:turn_end), :tool_execution_end), & &1.message)
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)
    {session.id, messages}
  end

  test "loads skill once per transcript across repeats, slash commands, and child sessions", %{
    tmp_dir: dir,
    skill: skill
  } do
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [Fake, Helyx.Tool.Agent, Skill]
    opts = [name: core, plugins: plugins, sessions_dir: Path.join(dir, "sessions")]
    start_supervised!({Helyx.Core, opts}, id: core)

    # First load returns full text; second load in the same session returns a short note.
    {_id, [first, second]} = run_turn(core, dir, "go", [load_call(), load_call()])
    refute first.is_error
    assert Message.text(first) == Skills.text(skill)
    refute second.is_error
    assert Message.text(second) == Skills.note(skill)
    assert Message.text(second) =~ Path.join(skill.folder, "SKILL.md")

    # A slash-command expansion in the prompt already counts as a load.
    prompt = Skills.expand("/#{@name} 730", dir, System.user_home!())
    {_id, [expanded]} = run_turn(core, dir, prompt, [load_call()])
    assert Message.text(expanded) == Skills.note(skill)

    # docs/features/skills.md, decision 9: a child of agent has its own transcript.
    agent_args = %{"description" => "a task", "prompt" => "load it"}
    agent = %ToolCall{id: "a1", name: "agent", arguments: agent_args}

    {session_id, [parent_load, child_answer]} =
      run_turn(core, dir, "go", [load_call(), [agent], load_call(), ["child answer"]])

    assert Message.text(parent_load) == Skills.text(skill)
    assert Message.text(child_answer) == "child answer"

    {:ok, entries} =
      Helyx.Store.list_entries(Helyx.Core.store(core),
        session_id: Sessions.child_id(session_id, "a1")
      )

    child = Enum.map_join(entries, "\n", &JSON.encode!(&1.payload))

    assert child =~ "Do it."
    refute child =~ "is already loaded"
  end

  test "rejects missing, non-string, and unknown names with a 64-byte echo cap", %{tmp_dir: dir} do
    suffix = "; the skills are listed in the system prompt"
    x64 = String.duplicate("x", 64)

    # 64 bytes echo whole; 65+ bytes and 68 bytes of 4-byte chars are cut to 64.
    for {name, echo} <- [
          {x64, x64},
          {x64 <> "x", x64},
          {String.duplicate("x", 1_000), x64},
          {String.duplicate("😀", 17), String.duplicate("😀", 16)}
        ] do
      assert Skill.run(%{"name" => name}, dir) == {:error, "unknown skill: #{echo}#{suffix}"}
    end

    for {args, text} <- [{%{}, "name is required"}, {%{"name" => 1}, "name must be a string"}] do
      assert Skill.run(args, dir) == {:error, text}
    end
  end
end
