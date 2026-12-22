defmodule Helyx.TUI.SelectionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO, only: [with_io: 1]
  import Helyx.Test.TUIRender

  alias ExRatatui.Event.Mouse
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Widgets.Block
  alias Helyx.Message
  alias Helyx.TUI.{Selection, Transcript}

  @area %Rect{x: 2, y: 0, width: 20, height: 5}

  defp state(cells), do: %{selection: nil, vm: view_model(cells), scroll: nil}
  defp assistant(text), do: %Message{role: :assistant, content: [%Message.Text{text: text}]}

  defp mouse(state, kind, x, y, area \\ @area) do
    event = %Mouse{kind: kind, button: "left", x: x, y: y}
    {answer, written} = with_io(fn -> Selection.handle(event, state, area && [area]) end)
    if written != "", do: send(self(), {:copy, written})
    elem(answer, 1)
  end

  defp drag(state, {x0, y0}, {x1, y1}, area \\ @area) do
    state =
      state
      |> mouse("down", x0, y0, area)
      |> mouse("drag", x1, y1, area)
      |> mouse("up", x1, y1, area)

    receive do
      {:copy, "\e]52;c;" <> rest} ->
        assert String.ends_with?(rest, "\a")
        {state, rest |> String.trim_trailing("\a") |> Base.decode64!()}
    after
      0 -> {state, nil}
    end
  end

  test "drags copy text across rows, reverse, wide/zero-width glyphs, clicks, and edges" do
    cases = [
      {[Message.user("alpha"), Message.user("beta")], {2, 0}, {6, 2}, "alpha\n\nbet"},
      {[assistant("hello world")], {6, 0}, {3, 0}, "ello"},
      {[assistant("a世b")], {4, 0}, {5, 0}, "世b"},
      {[assistant("a\u200Bbcd")], {4, 0}, {5, 0}, "cd"},
      {[assistant("a\u200Bbcd")], {3, 0}, {4, 0}, "\u200Bbc"},
      {[assistant("one two"), assistant("three")], {2, 0}, {30, 8}, "one two\n\nthree\n"},
      {[assistant("hello")], {3, 0}, {3, 0}, nil},
      {[assistant("hello")], {2, 7}, {4, 0}, nil}
    ]

    for {cells, from, to, expected} <- cases do
      assert {_state, ^expected} = drag(state(cells), from, to)
    end
  end

  test "outside presses, nil area, scrollback drags, and reverse-video overlays work" do
    base = state([assistant("hello")])
    assert mouse(base, "down", 2, 0, nil) == base
    {selected, "hel"} = drag(base, {2, 0}, {4, 0})
    assert %Selection{} = selected.selection
    assert mouse(selected, "down", 2, 6).selection == nil
    assert mouse(selected, "down", 0, 0).selection == nil

    scrolled =
      for(n <- 1..10, do: Message.user("m#{n}"))
      |> state()
      |> mouse("down", 6, 3)
      |> mouse("scroll_up", 2, 0)

    assert scrolled.scroll == {6, 0}
    scrolled |> mouse("drag", 2, 0) |> mouse("up", 2, 0)
    assert_received {:copy, "\e]52;c;" <> rest}
    assert rest |> String.trim_trailing("\a") |> Base.decode64!() == "m7\n\nm8\n\nm9\n\nm10"

    overlay =
      state([assistant("one two three four five six")])
      |> mouse("down", 5, 0)
      |> mouse("drag", 3, 1)

    rows = Transcript.screen(overlay.vm, overlay.scroll, @area)
    [{_paragraph, @area} | marks] = widgets = Selection.widgets(overlay.selection, rows, @area)
    assert [{%Block{style: %{modifiers: [:reversed]}}, first}, {%Block{}, second}] = marks
    assert first == %Rect{x: 5, y: 0, width: 17, height: 1}
    assert second == %Rect{x: 2, y: 1, width: 2, height: 1}

    terminal = ExRatatui.init_test_terminal(24, 5)
    :ok = ExRatatui.draw(terminal, widgets)
    assert ExRatatui.get_buffer_content(terminal) =~ "one two three four"
  end

  test "copies up to 75,000 bytes and rejects larger selections" do
    cases = [
      {String.duplicate("a", 75_000), :copied},
      {String.duplicate("a", 75_001), "not copied: over 75 KB"},
      {String.duplicate("é", 37_500), :copied},
      {String.duplicate("é", 37_501), "not copied: over 75 KB"}
    ]

    for {text, expected} <- cases do
      cols = String.length(text)
      area = %Rect{@area | width: cols}
      {next, copied} = drag(state([assistant(text)]), {2, 0}, {cols + 1, 0}, area)
      want = if expected == :copied, do: {text, nil}, else: {nil, expected}
      assert {copied, next.vm.reason} == want
    end
  end
end
