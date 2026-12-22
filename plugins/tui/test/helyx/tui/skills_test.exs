defmodule Helyx.TUI.SkillsTest do
  # Skills in the TUI: mount notices, `/name args` pass-through,
  # command separator parsing, and skill tool call line formatting.
  use ExUnit.Case, async: true

  alias ExRatatui.Event.{Key, Paste}
  alias Helyx.{Event, Message, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.TUI
  alias Helyx.TUI.{CallLine, Command, ViewModel}

  @moduletag :tmp_dir
  @name "probe-skill-471"

  test "mount orders scan/caller notices and sends /skill args as typed", %{tmp_dir: dir} do
    core = :"tui_skills_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
    File.mkdir_p!(Path.join(dir, ".git"))

    for {name, fm} <- [{@name, "description: Probe.\n"}, {"probe-bad-471", ""}] do
      folder = Path.join(dir, ".agents/skills/#{name}")
      File.mkdir_p!(folder)
      File.write!(Path.join(folder, "SKILL.md"), "---\nname: #{name}\n#{fm}---\nDo it.\n")
    end

    :ok = Fake.script(core, "skills", [["ok"]])
    {:ok, session} = Session.start(core, model: "fake/skills", cwd: dir)
    caller = "no log file for this run"
    link = Helyx.Test.TUIWire.link(session)
    tty = fn -> {:error, :no_tty} end
    {:ok, state} = TUI.mount(session: link, cwd: dir, notices: [caller], terminal_size_fn: tty)

    bad = Path.join(dir, ".agents/skills/probe-bad-471")
    notices = for {:notice, text} <- ViewModel.cells(state.vm), do: text
    assert "skill #{bad} is not loaded: the frontmatter has no description string" in notices
    assert List.last(notices) == caller and Enum.count(notices, &(&1 == caller)) == 1

    enter = %Key{code: "enter", kind: "press", modifiers: []}
    {:noreply, state} = TUI.handle_event(%Paste{content: "/#{@name} 730"}, state)
    {:noreply, state} = TUI.handle_event(enter, state)
    assert ExRatatui.textarea_get_value(state.composer.input) == ""

    assert_receive {:helyx_event, _sub,
                    %Event{type: :message_end, data: %{message: %Message{role: :user} = user}}},
                   5_000

    assert Message.text(user) == "/#{@name} 730"
  end

  test "commands require a separator so unknown slash words pass through" do
    for {input, expected} <- [
          {"/model", {:model, ""}},
          {"/model a/b", {:model, "a/b"}},
          {"/new", {:new, ""}},
          {"/new x", {:usage, :new}},
          {"/models", {:message, "/models"}},
          {"/models x", {:message, "/models x"}},
          {"/newsletter", {:message, "/newsletter"}},
          {"hello", {:message, "hello"}}
        ] do
      assert Command.parse(input) == expected
    end
  end

  test "skill tool calls format as skill: name and cap at 8,192 bytes" do
    call = %ToolCall{id: "c", name: "skill", arguments: %{"name" => "ship\nx"}}
    assert CallLine.line(call) == "⚙ skill: ship␤x"
    assert CallLine.line(%{call | arguments: %{"name" => 1}}) == "⚙ skill name=1"
    long = CallLine.line(%{call | arguments: %{"name" => String.duplicate("é\n", 5_000)}})
    assert byte_size(long) <= 8_192
  end
end
