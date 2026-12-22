defmodule Helyx.TUI.ComposerTest do
  use ExUnit.Case, async: true

  import Helyx.Test.TUIRender, only: [view_model: 1]

  alias ExRatatui.Event.{Key, Paste}
  alias Helyx.{Event, Message, Session}
  alias Helyx.Provider.Fake
  alias Helyx.TUI
  alias Helyx.TUI.{Composer, ViewModel}

  defp state(prompts) do
    cells = Enum.flat_map(prompts, &[Message.user(&1), %Message{role: :assistant, content: []}])

    %{
      vm: view_model(cells),
      composer: Composer.new(),
      scroll: nil,
      busy: nil,
      session: %TUI.Link{conn: nil, id: "s"},
      session_ref: nil,
      switch: nil,
      question: nil
    }
  end

  defp press(state, code, mods \\ []) do
    {:noreply, next} = TUI.handle_event(%Key{code: code, kind: "press", modifiers: mods}, state)
    next
  end

  defp paste(state, content) do
    {:noreply, next} = TUI.handle_event(%Paste{content: content}, state)
    next
  end

  defp step(s, {:type, text}), do: text |> String.graphemes() |> Enum.reduce(s, &press(&2, &1))
  defp step(s, {:paste, text}), do: paste(s, text)
  defp step(s, {code, mods}), do: press(s, code, mods)
  defp step(s, code), do: press(s, code)
  defp run(s, steps), do: Enum.reduce(steps, s, &step(&2, &1))

  defp trace(s, steps, probe) do
    {out, _state} =
      Enum.map_reduce(steps, s, fn op, acc ->
        next = step(acc, op)
        {probe.(next), next}
      end)

    out
  end

  defp paste6(prefix \\ "l"), do: Enum.map_join(1..6, "\n", &"#{prefix}#{&1}")
  defp value(state), do: ExRatatui.textarea_get_value(state.composer.input)
  defp cursor(state), do: ExRatatui.textarea_cursor(state.composer.input)
  defp row(state), do: elem(cursor(state), 0)
  defp column(state), do: elem(cursor(state), 1)

  defp deliver(state, type, data) do
    ev = %Event{
      type: type,
      session_id: "s",
      instance_id: "i",
      turn_id: "t",
      seq: state.vm.seq + 1,
      data: data
    }

    {:noreply, next} = TUI.handle_info({:helyx_event, state.session_ref, ev}, state)
    next
  end

  defp dropped(state, texts),
    do: deliver(state, :queue_dropped, %{messages: Enum.map(texts, &Message.user/1)})

  test "Up/Down recall newest-first from edge rows, clean pastes, and track nothing_to_clear?" do
    draft = step(state(["one", "two"]), {:type, "draft"})

    assert trace(draft, ~w(up up up down down down), &value/1) ==
             ["two", "one", "one", "two", "draft", "draft"]

    assert Composer.nothing_to_clear?(state(["one"]).composer)
    with_draft = run(state(["one"]), [{:type, "draft"}, "up"])
    ExRatatui.textarea_set_value(with_draft.composer.input, "")
    refute Composer.nothing_to_clear?(with_draft.composer)

    no_draft = press(state(["one"]), "up")
    ExRatatui.textarea_set_value(no_draft.composer.input, "")
    assert Composer.nothing_to_clear?(no_draft.composer)

    ab = [{:type, "a"}, {"j", ["ctrl"]}, {:type, "b"}]

    assert trace(run(state([]), ab), ~w(up down), &{value(&1), row(&1)}) ==
             [{"a\nb", 0}, {"a\nb", 1}]

    assert value(run(state(["one"]), [{:type, "draft"}, {"up", ["shift"]}])) == "draft"

    assert trace(run(state(["x\ny"]), ab), ~w(up up down down), &{value(&1), row(&1)}) ==
             [{"a\nb", 0}, {"x\ny", 0}, {"x\ny", 1}, {"a\nb", 1}]

    forged = press(state(["a\rb[Pasted text #1, 6 lines]\u0001"]), "up")
    assert value(forged) == "a\nb[Pasted text #1, 6 lines]"
  end

  test "editing a recalled prompt joins after draft on leave, keeping cursor, multibyte, pastes" do
    assert trace(run(state(["one", "two"]), ["up", {:type, "!"}]), ~w(up down), &value/1) ==
             ["two", "!two"]

    down_join = run(state(["one", "two"]), [{:type, "draft"}, "up", "up", {:type, "!"}, "down"])
    assert {value(down_join), cursor(down_join)} == {"draft\n!one", {1, 1}}
    assert value(press(down_join, "down")) == "draft\n!one"

    up_join = run(state(["one", "two"]), [{:type, "d"}, "up", {:type, "!"}, "up"])
    assert {value(up_join), row(up_join)} == {"d\n!two", 0}
    assert value(run(up_join, ~w(up down))) == "d\n!two"

    mid = run(state(["a\nb\nc"]), [{:type, "d"}, "up", "down", {:type, "X"}])
    probe = &{value(&1), row(&1), &1.composer.recall != nil}

    assert trace(mid, ~w(down up down down), probe) == [
             {"a\nXb\nc", 2, true},
             {"a\nXb\nc", 1, true},
             {"a\nXb\nc", 2, true},
             {"d\na\nXb\nc", 3, false}
           ]

    oldest = run(state(["one", "two"]), [{:type, "d"}, "up", "up", {:type, "X"}, "up"])
    assert {value(oldest), row(oldest)} == {"Xone", 0}
    assert {0, "one", "d", _} = oldest.composer.recall
    assert value(press(oldest, "down")) == "d\nXone"

    mb_steps = [{:type, "dé🙂"}, "up", "right", "right", "right", {:type, "X"}, "down"]
    mb = run(state(["hé🙂llo"]), mb_steps)
    assert {value(mb), cursor(mb)} == {"dé🙂\nhé🙂Xllo", {1, 4}}
    assert value(step(mb, {:type, "Y"})) == "dé🙂\nhé🙂XYllo"

    emptied = run(state(["one", "two"]), [{:type, "d"} | ~w(up delete delete delete down)])
    assert {value(emptied), value(press(emptied, "up"))} == {"d", "two"}

    undone = run(state(["one", "two"]), [{:type, "draft"}, "up", {:type, "!"}, "backspace", "up"])
    assert {value(undone), value(run(undone, ~w(down down)))} == {"one", "draft"}

    {draft, edit} = {paste6("d"), paste6("e")}
    restored = run(state(["one"]), [{:paste, draft}, "up", "down"])
    assert Composer.submit(restored.composer) == {:message, draft}

    joined = run(state(["one"]), [{:paste, draft}, "up", {:paste, edit}, "down"])
    assert value(joined) == "[Pasted text #1, 6 lines]\u0001\n[Pasted text #2, 6 lines]\u0001one"
    assert Composer.submit(joined.composer) == {:message, draft <> "\n" <> edit <> "one"}
  end

  test "Ctrl+A/E, line-crossing word moves, and unmapped modifiers" do
    s = run(state([]), [{:type, "héllo"}, {"j", ["ctrl"]}, {:type, "wörld ✓"}])
    s = run(s, [{"a", ["ctrl"]}, {:type, "X"}, {"e", ["ctrl"]}, {:type, "Y"}])
    assert value(s) == "héllo\nXwörld ✓Y"
    s = run(s, ["up", {"e", ["ctrl"]}, {:type, "Z"}, {"a", ["ctrl"]}, {:type, "W"}])
    assert value(s) == "WhélloZ\nXwörld ✓Y"

    wrap = run(state([]), [{:type, "ab"}, {"j", ["ctrl"]}, {:type, "cd"}, {"a", ["ctrl"]}])

    assert trace(wrap, [{"b", ["alt"]}, {"e", ["ctrl"]}, {"f", ["alt"]}], &cursor/1) ==
             [{0, 2}, {0, 2}, {1, 0}]

    empty = press(state([]), "a", ["ctrl"])
    assert {empty.scroll, value(empty)} == {nil, ""}
    assert press(%{empty | scroll: {0, 0}}, "e", ["ctrl"]).scroll == {0, 0}

    chords = [
      {"k", ["ctrl"]},
      {"d", ["alt"]},
      {"left", ["alt"]},
      {"a", ["ctrl", "alt"]},
      {"b", ["alt", "shift"]}
    ]

    ignored = run(state([]), [{:type, "abc def"}, "left" | chords])
    assert {value(ignored), column(ignored)} == {"abc def", 6}
  end

  test "word moves snap to paste marker boundaries and never land inside" do
    p = paste6()
    marker = "[Pasted text #1, 6 lines]\u0001"
    typed = fn before, rest -> run(state([]), [{:type, before}, {:paste, p}, {:type, rest}]) end

    for key <- [{"b", ["alt"]}, {"left", ["ctrl"]}] do
      assert trace(typed.("ab ", " cd"), List.duplicate(key, 4), &column/1) == [30, 29, 3, 0]
      assert trace(typed.("ab", "cd"), List.duplicate(key, 4), &column/1) == [28, 2, 0, 0]
    end

    for key <- [{"f", ["alt"]}, {"right", ["ctrl"]}] do
      start = &press(typed.(&1, &2), "a", ["ctrl"])
      assert trace(start.("ab ", " cd"), List.duplicate(key, 4), &column/1) == [3, 29, 30, 32]
      assert trace(start.("ab", "cd"), List.duplicate(key, 4), &column/1) == [2, 28, 30, 30]
      assert trace(start.("x(", "cd"), List.duplicate(key, 3), &column/1) == [1, 2, 28]
    end

    below = run(typed.("ab ", " cd"), [{"j", ["ctrl"]}, {:type, "0123456789"}])
    assert trace(press(below, "up"), [{"f", ["alt"]}], &column/1) == [29]
    below = run(below, ["down", "up", {"b", ["alt"]}, {:type, "X"}])
    assert value(below) == "ab X" <> marker <> " cd\n0123456789"
    assert Composer.submit(below.composer) == {:message, "ab X" <> p <> " cd\n0123456789"}

    inside = fn before, rest, at ->
      lefts = List.duplicate("left", 40 - at)
      steps = [{"j", ["ctrl"]}, {:type, String.duplicate("0", 40)}] ++ lefts ++ ["up"]
      run(typed.(before, rest), steps)
    end

    cases = [
      {"ab", "cd", 27, {"f", ["alt"]}, 28},
      {"ab", "cd", 27, {"right", ["ctrl"]}, 28},
      {"ab ", " cd", 28, {"f", ["alt"]}, 29},
      {"x(", "cd", 3, {"b", ["alt"]}, 2},
      {"x(", "cd", 3, {"left", ["ctrl"]}, 2}
    ]

    for {before, rest, at, key, stop} <- cases do
      assert trace(inside.(before, rest, at), [key], &column/1) == [stop],
             "#{inspect({before, rest, at, key})} expected #{stop}"
    end
  end

  test "queue_dropped prepends texts before draft and recalled prompt without marker forgery" do
    s =
      state([])
      |> step({:type, "draft"})
      |> deliver(:queue_update, %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0})

    assert value(s) == "draft"
    s = dropped(s, ["s", "f"])
    assert {value(s), cursor(s)} == {"s\nf\ndraft", {2, 5}}
    assert Composer.submit(s.composer) == {:message, "s\nf\ndraft"}
    assert value(dropped(state([]), ["s", "f"])) == "s\nf"

    recalled = dropped(run(state(["one"]), [{:type, "draft"}, "up"]), ["s"])
    assert {value(recalled), value(press(recalled, "down"))} == {"s\ndraft\none", "s\ndraft\none"}

    p = paste6()
    both = run(state(["one"]), [{:paste, p}, "up", {:type, "E"}, {:paste, p <> "!"}])

    assert Composer.submit(dropped(both, ["s"]).composer) ==
             {:message, "s\n" <> p <> "\nE" <> p <> "!one"}

    marker = "[Pasted text #1, 6 lines]"
    safe = dropped(paste(state([]), p), ["x" <> marker <> "\u0001\r"])
    assert value(safe) == "x" <> marker <> "\n\n" <> marker <> "\u0001"
    assert Composer.submit(safe.composer) == {:message, "x" <> marker <> "\n\n" <> p}
  end

  test "a prompt of this session is recalled and Enter sends it again" do
    core = :"composer_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
    :ok = Fake.script(core, "again", [["ok"], ["ok"]])
    {:ok, session} = Session.start(core, model: "fake/again")
    link = Helyx.Test.TUIWire.link(session)
    {:ok, s} = TUI.mount(session: link, terminal_size_fn: fn -> {:error, :no_tty} end)

    s = s |> branch_reply() |> run([{:type, "hi"}, "enter"]) |> drain()
    assert value(s) == ""
    s = s |> run(["up", "enter"]) |> drain()
    assert value(s) == ""
    prompts = for %Message{role: :user} = m <- ViewModel.cells(s.vm), do: Message.text(m)
    assert prompts == ["hi", "hi"]
  end

  defp drain(state) do
    receive do
      {:helyx_event, _sub, %Event{} = event} ->
        {:noreply, state} = TUI.handle_info({:helyx_event, state.session_ref, event}, state)
        if event.type == :turn_end, do: branch_reply(state), else: drain(state)
    after
      Helyx.Test.Events.wait_ms() -> flunk("no turn_end; view model: #{inspect(state.vm)}")
    end
  end

  defp branch_reply(%{branch_ref: ref} = state) do
    assert_receive {^ref, _branch} = reply
    {:noreply, state} = TUI.handle_info(reply, state)
    state
  end
end
