defmodule Helyx.TUI.ApprovalTest do
  # Approval picker in a live session and pure selection/layout rules.
  # Not async: `:approval_hook` on `:helyx_plugins` is global application env.
  use ExUnit.Case, async: false

  alias ExRatatui.Event.{Key, Paste}
  alias ExRatatui.Layout.Rect
  alias Helyx.{Event, Message, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.TUI
  alias Helyx.TUI.{Approval, Question, ViewModel}

  import Helyx.Test.TUIRender, only: [texts: 1, view_model: 1]

  @moduletag :tmp_dir
  @base %{"kind" => "approval", "text" => "allow bash?", "tool" => "bash", "arguments" => "{}"}
  @ev %Event{
    type: :turn_start,
    session_id: "s",
    instance_id: "i",
    turn_id: "t",
    seq: 0,
    data: %{}
  }

  defp ask(id, request), do: %{ask_id: id, call_id: "c1", tool: "gate", request: request}
  defp approval(fields \\ %{}), do: Map.merge(@base, fields)

  defp picked(asks),
    do: Question.sync(%{vm: %{view_model([]) | asks: asks}, question: nil}).question

  defp body_rows(text, match), do: text |> String.split("\n") |> Enum.filter(&(&1 =~ match))

  defp render_buf(widgets, width, height) do
    terminal = ExRatatui.init_test_terminal(width, height)
    :ok = ExRatatui.draw(terminal, widgets)
    ExRatatui.get_buffer_content(terminal)
  end

  describe "in a session" do
    setup %{tmp_dir: dir} do
      on_exit(fn -> Application.delete_env(:helyx_plugins, :approval_hook) end)
      core = :"tui_approval_#{System.unique_integer([:positive])}"
      plugins = [Fake, Helyx.Tool.Read, Helyx.Hook.Approval]
      spec = {Helyx.Core, name: core, plugins: plugins, sessions_dir: Path.join(dir, "sessions")}
      start_supervised!(spec)
      File.write!(Path.join(dir, "a.txt"), "the file\n")
      %{core: core}
    end

    defp asked(core, dir, path \\ "a.txt") do
      model = "a_#{System.unique_integer([:positive])}"
      call = %ToolCall{id: "r1", name: "read", arguments: %{"path" => path}}
      :ok = Fake.script(core, model, [[call], ["Done."]])
      opts = [model: "fake/#{model}", cwd: dir, sessions_dir: Path.join(dir, "sessions")]
      {:ok, session} = Session.start(core, opts)
      link = Helyx.Test.TUIWire.link(session)
      {:ok, state} = TUI.mount(session: link, terminal_size_fn: fn -> {80, 24} end, cwd: dir)
      assert_receive {ref, _branch} when ref == state.branch_ref
      :ok = Session.prompt(session, "go")
      until(state, &(&1.question != nil))
    end

    defp until(state, done?) do
      if done?.(state) do
        state
      else
        assert_receive {:helyx_event, _sub, %Event{}} = message, 5_000
        {:noreply, state} = TUI.handle_info(message, state)
        until(state, done?)
      end
    end

    defp ended(state) do
      %{branch_ref: ref} = state = until(state, &(not &1.vm.running?))
      assert_receive {^ref, _branch}
      state
    end

    defp press(state, codes) when is_list(codes), do: Enum.reduce(codes, state, &press(&2, &1))

    defp press(state, code) do
      {:noreply, state} = TUI.handle_event(%Key{code: code, kind: "press", modifiers: []}, state)
      state
    end

    defp result(state) do
      [{:tool, _, _, %Message{} = msg}] =
        for {:tool, _, _, _} = cell <- ViewModel.cells(state.vm), do: cell

      Message.text(msg)
    end

    defp screen(state, w, h), do: render_buf(TUI.render(state, %{width: w, height: h}), w, h)

    defp assert_outcome(text, :allowed), do: assert(text =~ "the file")
    defp assert_outcome(text, :aborted), do: refute(text =~ "the file")

    defp assert_outcome(text, :denied) do
      assert text == "the hook Helyx.Hook.Approval denied the call: the user denied the call"
    end

    test "picker allows, denies, aborts, and ignores noise", %{core: core, tmp_dir: dir} do
      state = asked(core, dir)
      assert %Approval{cursor: 0} = state.question
      text = screen(state, 80, 24)
      expected = ["allow read?", ~s({"path":"a.txt"}), "› Allow  (y)", "  Deny  (n)"]
      assert Enum.all?(expected, &(text =~ &1))

      assert {:noreply, ^state} = TUI.handle_event(%Paste{content: "y"}, state)
      assert press(state, "x") == state

      state = press(state, "enter")
      assert screen(state, 80, 24) =~ "answer sent"
      assert press(state, "n") == state
      state = ended(state)
      assert state.question == nil
      assert_outcome(result(state), :allowed)

      for {codes, outcome} <- [
            {~w(down enter), :denied},
            {~w(down up n), :denied},
            {~w(y), :allowed},
            {~w(esc), :aborted}
          ] do
        final = core |> asked(dir) |> press(codes) |> ended()
        assert final.question == nil
        assert_outcome(result(final), outcome)
      end
    end

    test "short screens and long args preserve options and cap at 8 rows", %{
      core: core,
      tmp_dir: dir
    } do
      short = asked(core, dir, String.duplicate("a", 900) <> "_TAIL_rm_rf")

      full = screen(short, 80, 40)
      assert length(Enum.filter(body_rows(full, "│"), &(&1 =~ "aaaa"))) == 8
      assert full =~ "… more arguments" and full =~ "Allow  (y)" and full =~ "Deny  (n)"
      refute full =~ "_TAIL_rm_rf"

      for height <- 5..12 do
        rendered = screen(short, 80, height)
        box = rendered |> body_rows("│") |> Enum.join("\n")
        assert box =~ "Allow  (y)" and box =~ "Deny  (n)", "height #{height}: #{rendered}"
        assert box =~ "_TAIL_rm_rf" or box =~ "… more arguments", "height #{height}: #{rendered}"
      end

      at_8 = screen(short, 80, 8)
      assert at_8 =~ "… more arguments"
      refute at_8 =~ "│{\"path\""
      short |> press("n") |> ended()
    end
  end

  describe "selection and layout" do
    defp draw(fields, width, height) do
      picker = Approval.new(%{ask_id: "x", request: approval(fields)})
      area = %Rect{width: width, height: height}
      {picker, render_buf(Approval.widgets(picker, area), width, height)}
    end

    test "valid approvals pick in order; malformed fail closed" do
      for {fields, cut?} <- [
            {%{}, false},
            {%{"provider" => nil}, false},
            {%{"provider" => "codex"}, false},
            {%{"cut" => true}, true}
          ] do
        assert %Approval{ask_id: "x", title: "allow bash?", text: "{}", cut?: ^cut?} =
                 picked([ask("x", approval(fields))])
      end

      opts = [%{"label" => "a", "description" => ""}, %{"label" => "b", "description" => ""}]
      q = %{"question" => "Which?", "header" => "Pick", "options" => opts}
      form = %{"kind" => "form", "text" => "1 question", "questions" => [q]}
      assert %Question{ask_id: "f"} = picked([ask("f", form), ask("x", approval())])
      assert %Approval{ask_id: "x"} = picked([ask("x", approval()), ask("f", form)])

      call = %ToolCall{id: "c1", name: "bash", arguments: %{}}
      msg = %Message{role: :assistant, content: [call], model: "m", stop_reason: :tool_use}

      bad_reqs = [
        Map.delete(@base, "tool"),
        Map.delete(@base, "arguments"),
        approval(%{"tool" => 1}),
        approval(%{"arguments" => %{}}),
        approval(%{"provider" => 1})
      ]

      for broken <- bad_reqs do
        bad = ask("u", broken)
        refute Question.picker?(bad)
        assert picked([bad]) == nil
        assert %Approval{ask_id: "g"} = picked([bad, ask("g", approval())])

        vm =
          [{:turn_start, %{}}, {:message_end, %{message: msg}}, {:ask, bad}]
          |> Enum.with_index(1)
          |> Enum.reduce(view_model([]), fn {{t, d}, s}, acc ->
            ViewModel.apply(acc, %{@ev | type: t, seq: s, data: d})
          end)

        assert texts(vm) == ["⚙ bash", "… awaiting result", "  ▪ allow bash?"]
      end
    end

    test "args cap at 16 KiB and title sanitizes at 1,024 bytes" do
      at_args = String.duplicate("é", 8_192)
      at_title = String.duplicate("t", 1_024)
      split = "t" <> String.duplicate("é", 512)
      kept = "t" <> String.duplicate("é", 511)

      assert %Approval{text: ^at_args, cut?: false} =
               picked([ask("x", approval(%{"arguments" => at_args}))])

      assert %Approval{text: ^at_args, cut?: true} =
               picked([ask("x", approval(%{"arguments" => at_args <> "a"}))])

      dirty = "allow\nbash\e[31m?" <> String.duplicate("t", 70_000)
      %Approval{title: shown} = picked([ask("x", approval(%{"text" => dirty}))])
      refute shown =~ ~r/[\n\e]/
      assert byte_size(shown) <= 1_024

      for {t, want} <- [{at_title, at_title}, {at_title <> "u", at_title}, {split, kept}] do
        assert %Approval{title: ^want} = picked([ask("x", approval(%{"text" => t}))])
      end
    end

    test "layout adapts to 8-row cap, cut flag, and tight heights" do
      x8 = String.duplicate("x", 78 * 8)
      x500 = String.duplicate("x", 500)
      more = "… more arguments"
      {picker, _} = draw(%{"arguments" => x500}, 80, 5)
      assert Enum.all?(3..5, &(Approval.rows(picker, 80, &1) == 5))
      long = Approval.new(%{ask_id: "x", request: approval(%{"arguments" => x8 <> "x"})})
      assert Approval.rows(long, 80, 38) == 13

      cases = [
        {%{"arguments" => x8}, 20, 8, [], [more]},
        {%{"arguments" => x8 <> "x"}, 20, 8, [more], []},
        {%{"arguments" => "x", "cut" => true}, 20, 1, [more], []},
        {%{"arguments" => x500}, 5, 0, [more, "Allow  (y)", "Deny  (n)"], []},
        {%{"arguments" => "x"}, 5, 1, [], [more]},
        {%{"arguments" => x500}, 4, 0, ["│" <> more, "│› Allow  (y)    Deny  (n)"], []},
        {%{"arguments" => "x"}, 4, 1, [], [more]},
        {%{"arguments" => "x"}, 3, 0, ["│" <> more <> "  › Allow  (y)    Deny  (n)"], []}
      ]

      for {fields, height, rows, included, excluded} <- cases do
        {_picker, text} = draw(fields, 80, height)
        assert length(body_rows(text, "│x")) == rows
        assert Enum.all?(included, &(text =~ &1))
        refute Enum.any?(excluded, &(text =~ &1))
      end
    end
  end
end
