defmodule Helyx.TUI.QuestionTest do
  # Question picker in a live session and pure sync, layout, and ViewModel fold.
  use ExUnit.Case, async: true

  alias ExRatatui.Event.{Key, Paste}
  alias ExRatatui.Layout.Rect
  alias Helyx.{Event, Message, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.TUI
  alias Helyx.TUI.{Question, Search, ViewModel}

  import Helyx.Test.TUIRender, only: [view_model: 1]

  @moduletag :tmp_dir
  @ev %Event{type: :ask, session_id: "s", instance_id: "i", turn_id: "t", seq: 0, data: %{}}

  defp item(question, labels, multi? \\ false) do
    opts = Enum.map(labels, &%{"label" => &1, "description" => "about " <> &1})
    %{"question" => question, "header" => "Pick", "options" => opts, "multi_select" => multi?}
  end

  defp render_buf(widgets, width, height) do
    terminal = ExRatatui.init_test_terminal(width, height)
    :ok = ExRatatui.draw(terminal, widgets)
    ExRatatui.get_buffer_content(terminal)
  end

  describe "in a session" do
    setup %{tmp_dir: dir} do
      core = :"tui_core_#{System.unique_integer([:positive])}"
      spec = {Helyx.Core, name: core, plugins: [Fake, Helyx.Tool.Question], sessions_dir: dir}
      start_supervised!(spec)
      %{core: core}
    end

    defp asked(core, questions) do
      model = "q_#{System.unique_integer([:positive])}"
      call = %ToolCall{id: "q1", name: "question", arguments: %{"questions" => questions}}
      :ok = Fake.script(core, model, [[call], ["Done."]])
      {:ok, session} = Helyx.Test.SavedSession.start(core, "fake/#{model}")
      link = Helyx.Test.TUIWire.link(session)
      {:ok, state} = TUI.mount(session: link, terminal_size_fn: fn -> {80, 24} end)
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

    defp send_ev(state, ev) do
      {:noreply, state} = TUI.handle_event(ev, state)
      state
    end

    defp press(state, codes) when is_list(codes), do: Enum.reduce(codes, state, &press(&2, &1))
    defp press(state, code), do: send_ev(state, %Key{code: code, kind: "press", modifiers: []})
    defp type(state, text), do: press(state, String.graphemes(text))
    defp paste(state, text), do: send_ev(state, %Paste{content: text})

    defp result(state) do
      [{:tool, _, _, %Message{} = msg}] =
        for {:tool, _, _, _} = cell <- ViewModel.cells(state.vm), do: cell

      Message.text(msg)
    end

    defp screen(state, w, h), do: render_buf(TUI.render(state, %{width: w, height: h}), w, h)

    test "multi-question flow covers single, multi, typed Other, and sent lock", %{core: core} do
      qs = [
        item("Which one?", ~w(a b)),
        item("Which ones?", ~w(x y z), true),
        item("Why?", ~w(m n))
      ]

      state = asked(core, qs)
      first = screen(state, 80, 24)
      assert Enum.all?(["Pick 1/3", "Which one?", "› a  about a", "Other:"], &(first =~ &1))

      state = press(state, ~w(down enter))
      second = screen(state, 80, 24)
      assert second =~ "Pick 2/3" and second =~ "[ ] x"

      state = press(state, [" ", "down", "down", " "])
      assert screen(state, 80, 24) =~ "[x] z"

      state = state |> press("enter") |> type("bec") |> press("backspace")
      state = state |> type("ause") |> press("enter")
      assert screen(state, 80, 24) =~ "answer sent"
      assert press(state, "up") == state
      state = ended(state)
      assert state.question == nil

      assert result(state) ==
               "The user answered:\n\nQ: Which one?\nA: b\n\nQ: Which ones?\nA: x, z\n\n" <>
                 "Q: Why?\nA: other: beause"
    end

    test "multi-select handles empty Other, pasted marks, and unmarked Enter", %{core: core} do
      multi = [item("Which ones?", ~w(x y), true)]
      state = core |> asked(multi) |> press([" ", "down", "down"])
      assert press(state, "enter") == state
      state = state |> paste("one\ntwo") |> press("enter") |> ended()
      assert result(state) == "The user answered:\n\nQ: Which ones?\nA: x; other: one two"

      unmarked = core |> asked(multi) |> press(~w(down enter)) |> ended()
      assert result(unmarked) == "The user answered:\n\nQ: Which ones?\nA: y"
    end

    test "16 KiB cap blocks oversize answers and reserves room for later", %{core: core} do
      reason = "not sent: the answers are over 16 KiB"
      q1 = item("Which one?", ~w(a b))
      state = core |> asked([q1]) |> paste(String.duplicate("\"", 20_000))
      assert byte_size(state.question.other) == 16_384
      state = press(state, "enter")
      assert state.vm.reason == reason and state.question.at == 0
      assert Helyx.Test.Events.snapshot(%Session{id: state.session.id, core: core}).asks != []

      room = 16_384 - byte_size(~s({"answers":[{"other":"","selected":[]}]})) - 19
      two = core |> asked([q1, item("Why?", ~w(m n))]) |> paste(String.duplicate("o", room + 1))
      two = press(two, "enter")
      assert two.vm.reason == reason and two.question.at == 0

      two = press(two, ~w(backspace enter))
      assert two.question.at == 1
      assert two |> press("enter") |> ended() |> result() =~ "Q: Why?\nA: m"
    end

    test "external answer and Escape (even over search) close the picker", %{core: core} do
      q1 = [item("Which one?", ~w(a b))]
      state = asked(core, q1)
      assert [%{ask_id: id, call_id: "q1"}] = state.vm.asks
      assert state.question.ask_id == id
      session = %Session{id: state.session.id, core: core}
      :ok = Session.answer(session, id, %{"answers" => [%{"selected" => ["a"]}]})
      state = until(state, &(&1.question == nil))
      assert state.vm.asks == []
      assert result(ended(state)) == "The user answered:\n\nQ: Which one?\nA: a"

      long_q = [item(String.duplicate("word ", 199) <> "end?", ~w(a b c d))]
      long_state = asked(core, long_q)
      full = screen(long_state, 76, 14)
      assert Enum.all?(["› a  about a", "d  about d", "Other:"], &(full =~ &1))
      refute full =~ "end?"

      aborted = %{long_state | search: %Search{}} |> press("esc") |> ended()
      assert aborted.question == nil and result(aborted) == "aborted"
    end
  end

  describe "sync, layout, and view model" do
    defp sync(asks, current \\ nil),
      do: Question.sync(%{vm: %{view_model([]) | asks: asks}, question: current}).question

    defp draw(q, w, h), do: render_buf(Question.widgets(q, %Rect{width: w, height: h}), w, h)

    test "Question.sync skips invalid asks and resets picker on a new ask_id" do
      good = %{"questions" => [item("Which one?", ~w(a b))]}
      q_ask = &%{ask_id: &1, call_id: "q1", tool: "question", request: &2}
      bad = q_ask.("k1", %{"questions" => [%{"question" => 1}]})
      assert sync([bad]) == nil
      assert %Question{ask_id: "k2"} = sync([bad, q_ask.("k2", good)])

      moved = %{sync([q_ask.("k1", good)]) | cursor: 1, sent?: true}
      assert %Question{ask_id: "k2", cursor: 0, sent?: false} = sync([q_ask.("k2", good)], moved)
    end

    test "picker clips Other tail to width and cuts question rows before options" do
      text = String.duplicate("word ", 20) <> "lastword"
      req = %{"questions" => [item("Which one?", ~w(a b))]}
      ask = %{ask_id: "k1", call_id: "q1", tool: "question", request: req}
      state = %{question: sync([ask])}
      {:noreply, %{question: q}} = Question.handle(%Paste{content: text}, state)
      rendered = draw(q, 76, 10)
      assert rendered =~ "Other: " <> String.slice(text, -64..-1)
      refute rendered =~ String.slice(text, -65..-1)

      long = String.duplicate("word ", 199) <> "end?"
      long_q = sync([%{ask | request: %{"questions" => [item(long, ~w(a b c d))]}}])
      assert Question.rows(long_q, 76, 100) == 21 and Question.rows(long_q, 76, 10) == 9

      tight = draw(long_q, 76, Question.rows(long_q, 76, 12))
      assert Enum.all?(["› a  about a", "d  about d", "Other:"], &(tight =~ &1))
      refute tight =~ "end?"
    end

    test "ViewModel folds asks and loads them from a snapshot" do
      ask = %{ask_id: "k1", call_id: "c1", tool: "question", request: %{"questions" => []}}
      other = %{ask_id: "k2", call_id: "c2", tool: "other", request: %{}}

      vm =
        view_model([])
        |> ViewModel.apply(%{@ev | type: :ask, data: ask, seq: 1})
        |> ViewModel.apply(%{@ev | type: :ask, data: other, seq: 2})

      assert vm.asks == [ask, other]
      ended = %{@ev | type: :ask_end, data: %{ask_id: "k1", outcome: :ended}, seq: 3}
      assert ViewModel.apply(vm, ended).asks == [other]

      snapshot = %Snapshot{
        instance_id: "i",
        seq: 0,
        messages: [],
        turn: nil,
        model: "fake/m",
        queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
        persisting: true,
        usage: %Totals{},
        context: nil,
        asks: [other]
      }

      assert ViewModel.from_snapshot(snapshot).asks == [other]
    end
  end
end
