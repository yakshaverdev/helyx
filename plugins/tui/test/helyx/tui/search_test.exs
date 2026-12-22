defmodule Helyx.TUI.SearchTest do
  use ExUnit.Case, async: true

  import Helyx.Test.TUIRender

  alias ExRatatui.Event.{Key, Paste}
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Text.Line
  alias ExRatatui.Widgets.{Block, Paragraph}
  alias Helyx.Message
  alias Helyx.TUI.{Search, Transcript}

  @area %Rect{x: 2, y: 0, width: 20, height: 5}

  defp state(cells), do: %{search: nil, vm: view_model(cells), scroll: nil}
  defp users(count), do: for(n <- 1..count, do: Message.user("m#{n}"))
  defp reply(text), do: %Message{role: :assistant, content: [%Message.Text{text: text}]}

  defp tool(id, result) do
    call = %Message.ToolCall{id: id, name: "bash", arguments: %{}}
    {:tool, call, "⚙ bash", if(result, do: Message.tool_result(call, {:ok, result}))}
  end

  defp event(state, ev, area \\ @area) do
    {:noreply, next} = Search.handle(ev, state, area && [area])
    next
  end

  defp press(state, code, mods \\ [], area \\ @area),
    do: event(state, %Key{code: code, kind: "press", modifiers: mods}, area)

  defp open(state), do: press(state, "f", ["ctrl"])

  defp type(state, text, area \\ @area),
    do: text |> String.graphemes() |> Enum.reduce(state, &press(&2, &1, [], area))

  defp find(cells, query, area \\ @area), do: cells |> state() |> open() |> type(query, area)

  defp marks(state, area \\ @area),
    do: Search.marks(state.search, Transcript.screen(state.vm, state.scroll, area), area)

  defp line(state) do
    [{%Paragraph{text: %Line{spans: spans}, block: %Block{title: title}}, _area}] =
      Search.widgets(state.search, marks(state), %Rect{x: 2, y: 5, width: 20, height: 3})

    notes = if title, do: "  " <> String.trim(title.content), else: ""
    Enum.map_join(spans, & &1.content) <> notes
  end

  defp draw_frame(widgets, width, height) do
    terminal = ExRatatui.init_test_terminal(width, height)
    :ok = ExRatatui.draw(terminal, widgets)
    ExRatatui.get_buffer_content(terminal)
  end

  test "opens with Ctrl+F, navigates newest-first, refines in place, backspaces, and closes" do
    s = users(10) |> state() |> open()
    assert %Search{query: "", match: nil} = s.search
    s = type(s, "m1")
    assert {s.search.match, s.scroll} == {9, nil}

    s = press(s, "enter")
    assert {s.search.match, s.scroll, s.search.note} == {0, {0, 0}, nil}
    up = press(s, "up")
    assert {up.search.note, up.search.match} == {"no older match", 0}

    s = press(s, "down")
    assert {s.search.match, s.scroll, press(s, "down").search.note} == {9, nil, "no newer match"}

    same = find(Enum.map(["ab", "ab", "ab"], &Message.user/1), "a")
    assert same |> press("up") |> type("b") |> then(& &1.search.match) == 1
    fwd = find(Enum.map(["x1", "x2", "y", "x2"], &Message.user/1), "x")
    assert fwd |> press("up") |> press("up") |> type("2") |> then(& &1.search.match) == 1

    bs = press(find(users(3), "m2"), "backspace")
    assert {bs.search.query, bs.search.match} == {"m", 1}
    empty = press(bs, "backspace")
    assert {empty.search.query, empty.search.match, empty.search.regex} == {"", nil, nil}
    assert press(empty, "enter").search == empty.search
    assert press(empty, "backspace").search.query == ""

    closed = press(find(users(10), "m3"), "esc")

    assert {closed.search, closed.scroll, Search.marks(closed.search, [], @area)} ==
             {nil, {2, 0}, []}
  end

  test "matches literally and case-insensitively across all cell types and tabs" do
    mixed = [
      Message.user("axb"),
      Message.user("A.B"),
      Message.user("äb"),
      {:notice, "a notice"},
      {:stop, :max_tokens},
      {:infos, ["model: m/n", "resumed session"]},
      %Message{role: :assistant, content: [%Message.Thinking{thinking: "deep"}]},
      tool("c", "name\tvalue")
    ]

    opened = mixed |> state() |> open()

    cases = [
      {"x", 0, nil},
      {"a.b", 1, nil},
      {"ÄB", 2, nil},
      {"Ä.B", nil, "no match"},
      {"[", nil, "no match"},
      {"bÄ", nil, "no match"},
      {"notice", 3, nil},
      {"token limit", 4, nil},
      {"resumed", 5, nil},
      {"m/n · resumed", 5, nil},
      {"deep", 6, nil},
      {"⚙ bash", 7, nil},
      {"name  value", 7, nil},
      {"name value", nil, "no match"}
    ]

    for {query, match, note} <- cases do
      res = type(opened, query)
      assert {res.search.match, res.search.note} == {match, note}
    end

    assert event(opened, %Paste{content: "name\tvalue"}).search.match == 7
  end

  test "caps queries at 256 bytes, sanitizes pasted controls, and ignores invalid input" do
    opened = [Message.user("x")] |> state() |> open()

    full = type(opened, String.duplicate("a", 256))
    assert byte_size(full.search.query) == 256
    assert press(full, "b").search.query == full.search.query
    wide = type(opened, String.duplicate("é", 128))
    assert press(wide, "é").search.query == wide.search.query
    assert byte_size(press(type(opened, String.duplicate("a", 255)), "é").search.query) == 255

    pasted = event(opened, %Paste{content: "a\r\nb\tc\u0001" <> String.duplicate("é", 200)})
    assert String.starts_with?(pasted.search.query, "a b  cé")
    assert byte_size(pasted.search.query) == 6 + 2 * 124 and String.valid?(pasted.search.query)
    assert event(opened, %Paste{content: "a\u200Db"}).search.query == "a\u200Db"

    ignored = [{"tab", []}, {"f1", []}, {"a", ["ctrl"]}, {"a", ["alt"]}, {"\u0001", []}]
    for {code, mods} <- ignored, do: assert(press(opened, code, mods).search.query == "")
    assert press(opened, "A", ["shift"]).search.query == "A"

    nav = find(users(5), "m")

    for code <- ~w(enter up down backspace), mod <- ~w(ctrl alt) do
      assert press(nav, code, [mod]) == nav
    end

    no_area = users(3) |> state() |> open()
    assert event(no_area, %Key{code: "m", kind: "press"}, nil) == no_area
    assert event(no_area, %Paste{content: "m"}, nil) == no_area
    assert event(no_area, %Key{code: "esc", kind: "press"}, nil).search == nil

    late = find(users(2), "late")

    assert late.search.note == "no match" and
             event(late, %Key{code: "x", kind: "release"}) == late

    updated = %{late | vm: view_model(users(2) ++ [Message.user("late")] ++ users(5))}
    found = press(updated, "enter")
    assert {found.search.match, found.search.note} == {2, nil}
  end

  test "scrolls, marks hits, notes hidden/offscreen matches, and renders box frames" do
    long = Message.user("aaaa bbbb cccc dddd eeee ffff gggg hhhh needle")
    wrapped = find([long | users(10)], "NEEDLE")
    assert {wrapped.search.match, wrapped.scroll} == {0, {0, 2}}
    assert [{%Block{style: %{bg: :yellow}}, rect}] = marks(wrapped)
    assert rect == %Rect{x: 14, y: 0, width: 6, height: 1}

    multi = find([Message.user("ab ab ab")], "ab")
    assert Enum.map(marks(multi), &elem(&1, 1).x) == [4, 7, 10]
    rows = Transcript.screen(multi.vm, multi.scroll, @area)
    assert draw_frame([{Transcript.widget(rows), @area} | marks(multi)], 24, 5) =~ "ab ab ab"

    hidden = Enum.map_join(1..10, "\n", &"line #{&1}")
    collapsed = find([tool("c1", hidden) | users(10)], "line 9")
    assert {collapsed.search.match, collapsed.scroll, marks(collapsed)} == {0, {0, 0}, []}
    assert line(collapsed) == "find: line 9   match not shown"
    assert line(press(collapsed, "enter")) == "find: line 9   no older match, match not shown"

    exp = %{collapsed | vm: %{collapsed.vm | expanded?: true}} |> press("backspace") |> type("9")
    assert {exp.search.match, exp.scroll, line(exp)} == {0, {0, 9}, "find: line 9 "}
    assert [{%Block{}, %Rect{x: 4, y: 0, width: 6}}] = marks(exp)

    shown = collapsed |> press("backspace") |> type("2")
    assert {shown.search.match, shown.scroll, line(shown)} == {0, {0, 2}, "find: line 2 "}
    assert [{%Block{}, %Rect{x: 4, y: 0, width: 6}}] = marks(shown)

    offscreen = find(users(10), "m3")

    assert {line(offscreen), line(%{offscreen | scroll: {6, 0}})} ==
             {"find: m3 ", "find: m3   match not shown"}

    prefix = String.duplicate("q", 33)
    long_hidden = Enum.map_join(1..10, "\n", &"#{prefix} line #{&1}")
    wide = press(find([tool("c1", long_hidden)], prefix <> " line 9"), "enter")
    assert byte_size(wide.search.query) == 40
    wide_area = %Rect{x: 2, y: 0, width: 76, height: 3}
    frame = draw_frame(Search.widgets(wide.search, marks(wide), wide_area), 80, 3)
    assert frame =~ "no older match, match not shown" and frame =~ "find: #{prefix} line 9"

    clipped = find(users(10), "m3" <> String.duplicate("q", 40))
    narrow_area = %Rect{x: 2, y: 0, width: 20, height: 3}
    narrow_frame = draw_frame(Search.widgets(clipped.search, [], narrow_area), 24, 3)
    [_, row, _] = String.split(narrow_frame, "\n")
    assert row == "  │ find: m3qqqqqqqqq│"
  end

  test "searches streaming assistant messages and handles cells inserted at streaming index" do
    vm = %{view_model(users(10)) | streaming: [%Message.Text{text: "say **bold** now"}]}
    s = %{search: nil, vm: vm, scroll: nil} |> open() |> type("bold")
    assert s.search.match == 10 and match?([{_, %Rect{x: 6, width: 4}}], marks(s))

    signs = %{s | search: nil} |> open() |> type("**bold")
    assert {signs.search.match, line(signs)} == {10, "find: **bold   match not shown"}

    streaming = [%Message.Text{text: "say bold"}]
    stream = %{search: nil, vm: %{view_model(users(3)) | streaming: streaming}, scroll: nil}
    stream = stream |> open() |> type("bold")
    assert stream.search.match == 3

    holds_vm = %{view_model(users(3) ++ [{:notice, "bold too"}]) | streaming: streaming}
    holds = %{stream | vm: holds_vm}
    assert [_] = marks(holds)
    assert line(holds) == "find: bold "

    other_vm = %{view_model(users(3) ++ [{:notice, "x"}]) | streaming: streaming}
    assert line(%{stream | vm: other_vm}) == "find: bold   match not shown"
  end

  test "excludes signs, prefixes, dropped spaces, and unsupported blocks from search marks" do
    other = %Message{role: :assistant, content: [%Message.Text{text: "say u"}, %URI{}]}
    hidden_more = Enum.map_join(1..9, "\n", &"line #{&1}") <> "\nmore"
    a20 = String.duplicate("a", 20)
    {w1, w2, w4} = {%Rect{@area | width: 1}, %Rect{@area | width: 2}, %Rect{@area | width: 4}}

    cases = [
      {"space skips bar/fill", [Message.user("ab"), Message.user("a b")], @area, [" "], 1,
       %{x: 5, width: 1}},
      {"wrapped break space", [Message.user(String.duplicate("a", 18) <> " b")], @area,
       [" ", "b"], 0, nil},
      {"hidden more hint", [tool("c1", hidden_more)], @area, String.graphemes("more"), 0, nil},
      {"two spaces in tool", [tool("c2", "x  y")], @area, [" ", " "], 0, %{x: 5, width: 2}},
      {"tool call line", [tool("c3", nil)], @area, ["a"], 0, %{y: 0}},
      {"bar alone", [Message.user("▌a")], @area, ["▌"], 0, %{x: 4, width: 1}},
      {"bar plus letter", [Message.user("▌a")], @area, ["▌", "a"], 0, %{x: 4, width: 2}},
      {"notice cross", [{:notice, "a ✕"}], @area, ["✕"], 0, %{x: 6, width: 1}},
      {"code indent vs text", [reply("```\nab\n```\nb  c")], @area, [" ", " "], 0,
       %{x: 3, y: 1, width: 2}},
      {"bullet dot", [reply("- a \u2022")], @area, ["\u2022"], 0, %{x: 6, width: 1}},
      {"bullet wrap space", [reply("- " <> String.duplicate("a", 15) <> " bbb")], @area,
       [" ", "b"], 0, nil},
      {"unknown block skipped", [other], @area, ["u"], 0, %{y: 0}},
      {"narrow sign+combining", [{:notice, "\u0301a b"}], w1, [" "], 0, nil},
      {"dropped sign space", [{:notice, a20 <> "\n foo"}], @area, String.graphemes(" foo"), 0,
       %{x: 2, y: 2, width: 4}},
      {"w2 combining on sign", [{:notice, "\u093Ex"}], w2, ["\u093E"], 0, nil},
      {"space after dropped sign", [{:notice, " \u0301" <> a20}], @area, [" \u0301", "a"], 0,
       %{x: 2, y: 1, width: 2}},
      {"tool combining after sign", [tool("c1", " \u0301abcdef")], w4, [" \u0301", "a"], 0,
       %{x: 2, y: 2, width: 2}}
    ]

    for {label, cells, area, keys, match, expected} <- cases do
      found = Enum.reduce(keys, cells |> state() |> open(), &press(&2, &1, [], area))
      assert found.search.match == match, label
      actual = Enum.map(marks(found, area), &Map.take(elem(&1, 1), Map.keys(expected || %{})))
      assert actual == List.wrap(expected), label
    end

    notice = find([{:notice, "a ✕"}], "✕")
    rows = Transcript.screen(notice.vm, {0, 0}, w1)
    assert [{_, %Rect{x: 2, y: 2, width: 1}}] = Search.marks(notice.search, rows, w1)
  end
end
