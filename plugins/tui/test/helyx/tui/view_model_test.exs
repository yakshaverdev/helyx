defmodule Helyx.TUI.ViewModelTest do
  # The event fold, driven by scripted event lists.
  use ExUnit.Case, async: true

  alias Helyx.{Event, Message}
  alias Helyx.TUI.{Transcript, ViewModel}

  import Helyx.Test.TUIRender, only: [texts: 1, view_model: 1, view_model: 2]

  # A value from a newer Core in a known event type.
  defmodule NewBlock do
    @moduledoc false
    defstruct [:data]
  end

  defp events(specs, first \\ 1) do
    specs
    |> Enum.with_index(first)
    |> Enum.map(fn {{type, data}, seq} ->
      %Event{type: type, session_id: "s", instance_id: "i", turn_id: "t", seq: seq, data: data}
    end)
  end

  defp fold(specs), do: Enum.reduce(events(specs), new(), &ViewModel.apply(&2, &1))
  defp new, do: view_model([], "test/model")
  defp cells(vm), do: ViewModel.cells(vm)
  defp tool_end(result), do: {:tool_execution_end, %{message: result}}
  defp user(text), do: Message.user(text)

  defp assistant(blocks, stop_reason \\ :end_turn) do
    %Message{role: :assistant, content: blocks, model: "test/model", stop_reason: stop_reason}
  end

  defp calls_end(calls), do: {:message_end, %{message: assistant(calls, :tool_use)}}
  defp open(call), do: {:tool, call, Helyx.TUI.CallLine.line(call), nil}
  defp closed(call, result), do: {:tool, call, Helyx.TUI.CallLine.line(call), result}

  defp snapshot(attrs) do
    struct!(
      %Helyx.Session.Snapshot{
        instance_id: "i",
        seq: 0,
        messages: [],
        turn: nil,
        model: "test/model",
        queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
        persisting: true,
        usage: %Helyx.Session.Totals{},
        context: nil
      },
      attrs
    )
  end

  test "streams deltas, commits messages in order, and pairs tool calls (in-flight, out-of-order, dup-id, cross-message, orphans, snapshot)" do
    call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{"command" => "ls"}}
    answer = assistant([%Message.Text{text: "Listing."}, call], :tool_use)

    # Prompt + streamed answer commit cells in order.
    vm =
      fold([
        {:turn_start, %{}},
        {:message_start, %{message: user("hello")}},
        {:message_end, %{message: user("hello")}},
        {:message_start, %{message: assistant([])}},
        {:message_update, %{text_delta: "List"}},
        {:message_update, %{text_delta: "ing."}},
        {:message_update, %{tool_call: call}},
        {:message_end, %{message: answer}}
      ])

    assert [%Message{role: :user}, %Message{role: :assistant} = done, {:tool, ^call, _, nil}] =
             cells(vm)

    assert {Message.text(done), vm.streaming, vm.running?} == {"Listing.", nil, true}

    # Thinking and text deltas accumulate in vm.streaming.
    deltas =
      fold([
        {:turn_start, %{}},
        {:message_end, %{message: user("hi")}},
        {:message_start, %{message: assistant([])}},
        {:message_update, %{thinking_delta: "hm"}},
        {:message_update, %{thinking_delta: "m"}},
        {:message_update, %{text_delta: "Hi"}},
        {:message_update, %{text_delta: "!"}}
      ])

    assert deltas.streaming == [%Message.Text{text: "Hi!"}, %Message.Thinking{thinking: "hmm"}]

    # Streaming call shows "awaiting result" (#385) and closes on tool_execution_end.
    hcall = %Message.ToolCall{id: "h", name: "bash", arguments: %{"command" => "ls"}}
    hres = Message.tool_result(hcall, {:ok, "lib"})

    streaming =
      fold([
        {:message_end, %{message: user("hi")}},
        {:message_start, %{message: assistant([])}},
        {:message_update, %{text_delta: "Listing."}},
        {:message_update, %{tool_call: hcall}}
      ])

    assert streaming.streaming == [open(hcall), %Message.Text{text: "Listing."}]
    assert ["▌ hi", "Listing.", "⚙ bash command=\"ls\"", "… awaiting result"] == texts(streaming)

    ended =
      Enum.reduce(
        events([calls_end([%Message.Text{text: "Listing."}, hcall]), tool_end(hres)], 5),
        streaming,
        &ViewModel.apply(&2, &1)
      )

    assert [_user, %Message{}, closed_h] = cells(ended)
    assert closed_h == closed(hcall, hres)

    # Open/closed pairing, including ok/error results attaching past an intervening notice (#83).
    for outcome <- [{:ok, "lib\ntest"}, {:error, "exit 1"}] do
      res = Message.tool_result(call, outcome)

      with_notice =
        [calls_end([call])]
        |> fold()
        |> ViewModel.notice("usage: /model provider/model")
        |> ViewModel.apply(hd(events([tool_end(res)], 2)))

      assert cells(with_notice) == [
               assistant([call], :tool_use),
               closed(call, res),
               {:notice, "usage: /model provider/model"}
             ]
    end

    # Duplicate ids answer oldest open cell; out-of-order results pair by id; repeated id across messages works.
    t1 = %Message.ToolCall{id: "t", name: "read", arguments: %{}}
    t2 = %Message.ToolCall{id: "t", name: "bash", arguments: %{}}
    c2 = %Message.ToolCall{id: "c2", name: "read", arguments: %{}}
    r_t1 = Message.tool_result(t1, {:ok, "one"})
    r_c1 = Message.tool_result(call, {:ok, "first"})
    r_c1b = Message.tool_result(call, {:ok, "second"})
    r_c2 = Message.tool_result(c2, {:error, "two"})

    assert cells(fold([calls_end([t1, t2]), tool_end(r_t1)])) == [
             assistant([t1, t2], :tool_use),
             closed(t1, r_t1),
             open(t2)
           ]

    expected_two = [assistant([call, c2], :tool_use), closed(call, r_c1), closed(c2, r_c2)]
    assert cells(fold([calls_end([call, c2]), tool_end(r_c1), tool_end(r_c2)])) == expected_two
    assert cells(fold([calls_end([call, c2]), tool_end(r_c2), tool_end(r_c1)])) == expected_two

    msg_call = assistant([call], :tool_use)

    for seq <- [
          [calls_end([call]), tool_end(r_c1), calls_end([call]), tool_end(r_c1b)],
          [calls_end([call]), calls_end([call]), tool_end(r_c1), tool_end(r_c1b)]
        ] do
      assert cells(fold(seq)) == [msg_call, closed(call, r_c1), msg_call, closed(call, r_c1b)]
    end

    # Results with no open cell become orphan cells (#407).
    orphan = &{:tool, nil, "a tool result with no call", &1}

    assert cells(fold([{:turn_start, %{}}, tool_end(%{r_c1 | tool_call_id: "c9"})])) == [
             orphan.(%{r_c1 | tool_call_id: "c9"})
           ]

    assert cells(fold([{:turn_start, %{}}, tool_end(%{r_c1 | tool_call_id: nil})])) == [
             orphan.(%{r_c1 | tool_call_id: nil})
           ]

    assert [_m, {:tool, ^call, _, ^r_c1}, orphan_cell] =
             cells(fold([calls_end([call]), tool_end(r_c1), tool_end(r_c1b)]))

    assert orphan_cell == orphan.(r_c1b)

    # Snapshot pairing matches live fold identically.
    c3 = %Message.ToolCall{id: "c3", name: "ls", arguments: %{}}
    c4 = %Message.ToolCall{id: "c4", name: "ls", arguments: %{}}
    calls_msg = assistant([%Message.Text{text: "Go."}, t1, t2, c3, c4], :tool_use)
    r_t2 = Message.tool_result(t2, {:error, "two"})
    r_c4 = Message.tool_result(c4, {:ok, "four"})

    live =
      fold([
        {:message_end, %{message: user("hi")}},
        {:message_end, %{message: calls_msg}},
        tool_end(r_c4),
        tool_end(r_t1),
        tool_end(r_t2)
      ])

    joined =
      ViewModel.from_snapshot(
        snapshot(seq: 5, messages: [user("hi"), calls_msg, r_c4, r_t1, r_t2])
      )

    assert cells(joined) == cells(live)

    assert cells(live) == [
             user("hi"),
             calls_msg,
             closed(t1, r_t1),
             closed(t2, r_t2),
             open(c3),
             closed(c4, r_c4)
           ]
  end

  test "aborts, errors, stop lines, queue counts, seq dedup, unknown events, and notices/infos" do
    # Aborted turn closes stream and adds notice.
    aborted =
      fold([
        {:turn_start, %{}},
        {:message_end, %{message: user("hi")}},
        {:message_start, %{message: assistant([])}},
        {:message_update, %{text_delta: "so far"}},
        {:message_end,
         %{message: assistant([%Message.Text{text: "so far"}], :aborted), error: :aborted}},
        {:turn_end, %{outcome: :aborted}}
      ])

    assert {aborted.running?, aborted.streaming} == {false, nil}
    assert [_user, %Message{stop_reason: :aborted}, {:notice, "aborted"}] = cells(aborted)

    # Stop lines: :max_tokens and :refused emit {:stop, reason} in live & snapshot; others do not.
    call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{}}

    for stop <- [:max_tokens, :refused, :end_turn, :tool_use, :aborted, :error] do
      ans = assistant([%Message.Text{text: "so far"}, call], stop)

      live_cells =
        cells(fold([{:message_end, %{message: user("hi")}}, {:message_end, %{message: ans}}]))

      snap_cells = cells(ViewModel.from_snapshot(snapshot(seq: 2, messages: [user("hi"), ans])))
      assert live_cells == snap_cells

      if stop in [:max_tokens, :refused] do
        assert [_u, _a, {:tool, _, _, nil}, {:stop, ^stop}] = live_cells
      else
        assert [_u, _a, {:tool, _, _, nil}] = live_cells
      end
    end

    assert texts(view_model([{:stop, :max_tokens}, {:stop, :refused}])) == [
             "✕ the answer stopped at the token limit",
             "✕ the answer stopped: the provider refused or filtered it"
           ]

    # Failed turn shows error verbatim (Core bounds it per ADR 0006 §2).
    failed =
      fold([
        {:turn_start, %{}},
        {:message_end, %{message: user("hi")}},
        {:turn_end, %{outcome: :error, error: ":stream_ended"}}
      ])

    assert {failed.running?, List.last(cells(failed))} ==
             {false, {:notice, "error: :stream_ended"}}

    long_err = String.duplicate("é", 2_000)

    assert List.last(cells(fold([{:turn_end, %{outcome: :error, error: long_err}}]))) ==
             {:notice, "error: " <> long_err}

    # Queue counts (live updates, extra keys ignored, nil-turn drain, snapshot).
    q_vm =
      fold([
        {:turn_start, %{}},
        {:queue_update, %{steers: 1, follow_ups: 0, running: 1, held: 0, waiting: 0}},
        {:queue_update, %{steers: 1, follow_ups: 2, running: 0, held: 1, waiting: 2, new: 7}}
      ])

    assert q_vm.queue == %{steers: 1, follow_ups: 2, running: 0, held: 1, waiting: 2}

    drain = %Event{
      type: :queue_update,
      session_id: "s",
      instance_id: "i",
      turn_id: nil,
      seq: 4,
      data: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0}
    }

    assert ViewModel.apply(q_vm, drain).queue == %ViewModel{}.queue

    q_snap = snapshot(queue: %{steers: 1, follow_ups: 2, running: 3, held: 4, waiting: 5, new: 6})

    assert ViewModel.from_snapshot(q_snap).queue == %{
             steers: 1,
             follow_ups: 2,
             running: 3,
             held: 4,
             waiting: 5
           }

    # Unknown event type advances seq only (keeping an open stream intact); replay deduplicates by seq.
    [e1, e2] = events([{:turn_start, %{}}, {:message_end, %{message: user("hi")}}])
    seq_vm = Enum.reduce([e1, e2], new(), &ViewModel.apply(&2, &1))
    assert seq_vm.seq == 2
    for ev <- [e1, e2, %{e2 | seq: 0}], do: assert(ViewModel.apply(seq_vm, ev) == seq_vm)

    open_stream = fold([{:turn_start, %{}}, {:message_start, %{message: assistant([])}}])

    unknown = %Event{
      type: :from_a_newer_core,
      session_id: "s",
      instance_id: "i",
      turn_id: "t",
      seq: 3,
      data: %{}
    }

    assert ViewModel.apply(open_stream, unknown) == %{open_stream | seq: 3}

    snap7 = %{view_model([]) | seq: 7}
    assert ViewModel.apply(snap7, %{e2 | seq: 7}) == snap7
    assert [%Message{}] = cells(ViewModel.apply(snap7, %{e2 | seq: 8}))

    # Compaction, model_change, resume_id, steer_unconfirmed, notice, reject.
    comp =
      fold(
        compaction: %{trigger: :manual, tokens_before: 29_557, tokens_after: 3_926},
        compaction: %{trigger: :auto, tokens_before: 999, tokens_after: nil},
        compaction: %{trigger: :auto, tokens_before: 1_000_000_000, tokens_after: 0}
      )

    assert [{:infos, comp_texts}] = cells(comp)

    assert comp_texts == [
             "compacted: 30k → 4k tokens",
             "compacted (auto)",
             "compacted: 1000000k → 0 tokens (auto)"
           ]

    assert Enum.all?(comp_texts, &(byte_size(&1) <= 40))

    mc = fold(model_change: %{model: "other/model"})
    assert {mc.model, cells(mc)} == {"other/model", [{:infos, ["model: other/model"]}]}

    fresh = %{provider: "claude-code", resume_id: "s", lost: false, cut: 0}
    assert cells(fold(resume_id: fresh)) == []

    assert cells(fold(resume_id: %{fresh | lost: true, cut: 4})) == [
             {:notice, "claude-code lost its own session; a fresh one got the transcript"},
             {:notice, "claude-code got the transcript without its 4 oldest messages"}
           ]

    assert cells(fold(steer_unconfirmed: %{message: user("more")})) == [
             {:notice, "the steer was not confirmed; send it again if needed: more"}
           ]

    assert cells(fold(notice: %{text: "the session file could not be written"})) == [
             {:notice, "the session file could not be written"}
           ]

    rejected = ViewModel.reject(new(), "not sent: the queue is full")
    assert cells(rejected) == []
    [qu] = events([{:queue_update, %{steers: 1, follow_ups: 0, running: 0, held: 0, waiting: 0}}])
    assert ViewModel.apply(rejected, qu).reason == "not sent: the queue is full"
  end

  test "snapshots handle unknown blocks, agent child ids, and persisting: false; broken known payloads crash" do
    # Unknown block placeholders in assistant, user, tool result, and partial snapshot.
    block = %NewBlock{data: 1}

    live_unk =
      fold([
        {:message_start, %{message: assistant([])}},
        {:message_end, %{message: assistant([block, %Message.Text{text: "hi"}])}}
      ])

    assert ["[unsupported block: new_block]", "hi"] == texts(live_unk)

    rcall = %Message.ToolCall{id: "c1", name: "read", arguments: %{}}
    rres = %{Message.tool_result(rcall, {:ok, "x"}) | content: [block]}

    unk_snap =
      snapshot(
        seq: 3,
        messages: [
          %Message{role: :user, content: [%Message.Text{text: "see "}, block]},
          assistant([rcall], :tool_use),
          rres
        ]
      )

    assert ["▌ see [unsupported block: new_block]", "⚙ read", "  [unsupported block: new_block]"] ==
             texts(ViewModel.from_snapshot(unk_snap))

    partial_snap =
      snapshot(
        seq: 3,
        messages: [user("hi"), assistant([block, %Message.Text{text: "done"}])],
        turn: %{
          id: "t",
          partial: assistant([%NewBlock{data: 2}, %Message.Text{text: "more"}]),
          running: []
        }
      )

    p_vm = ViewModel.from_snapshot(partial_snap)
    assert [%Message{role: :user}, %Message{role: :assistant}] = cells(p_vm)
    assert p_vm.streaming == [%Message.Text{text: "more"}, %NewBlock{data: 2}]

    assert [
             "▌ hi",
             "[unsupported block: new_block]",
             "done",
             "[unsupported block: new_block]",
             "more"
           ] == texts(p_vm)

    # Agent call shows child id in snapshot and live.
    agent_call = %Message.ToolCall{id: "c1", name: "agent", arguments: %{"description" => "d"}}
    agent_line = "⚙ agent #{Helyx.Sessions.child_id("parent000000", "c1")}: d"

    a_vm =
      ViewModel.from_snapshot(
        snapshot(seq: 1, messages: [assistant([agent_call], :tool_use)]),
        "parent000000"
      )

    assert [_m, {:tool, ^agent_call, ^agent_line, nil}] = cells(a_vm)
    [a_ev] = events([{:message_end, %{message: assistant([agent_call], :tool_use)}}], 2)

    assert [_, _, _, {:tool, ^agent_call, ^agent_line, nil}] =
             cells(ViewModel.apply(a_vm, a_ev))

    # persisting: false appends not-saved notice; true does not.
    unsaved =
      snapshot(
        seq: 2,
        messages: [user("hi"), assistant([%Message.Text{text: "done"}])],
        persisting: false
      )

    assert [%Message{role: :user}, %Message{role: :assistant}, {:notice, not_saved}] =
             cells(ViewModel.from_snapshot(unsaved))

    assert not_saved == Helyx.Reason.text(:not_saved)
    assert length(cells(ViewModel.from_snapshot(%{unsaved | persisting: true}))) == 2

    # Every known event type with a broken payload crashes instead of falling through to unknown.
    for {type, data} <- [
          turn_end: %{},
          message_start: %{},
          message_start: %{message: "not a message"},
          message_end: %{},
          tool_execution_end: %{message: user("not a result")},
          queue_update: %{steers: 1},
          model_change: %{},
          model_change: %{model: nil},
          notice: %{},
          steer_unconfirmed: %{},
          resume_id: %{provider: "p"}
        ] do
      [ev] = events([{type, data}])
      assert catch_error(ViewModel.apply(new(), ev)), inspect({type, data})
    end

    [bad_err] = events([{:turn_end, %{outcome: :error}}])
    assert_raise CaseClauseError, fn -> ViewModel.apply(new(), bad_err) end

    open_vm = fold([{:message_start, %{message: assistant([])}}])

    for data <- [
          %{},
          %{signature_delta: "x"},
          %{tool_call: "not a call"},
          %{text_delta: 42},
          %{thinking_delta: nil},
          %{text_delta: "a", tool_call: "bad"}
        ] do
      [ev] = events([{:message_update, data}], 2)
      assert_raise CaseClauseError, fn -> ViewModel.apply(open_vm, ev) end
    end
  end

  test "transcript rendering: info runs, Markdown vs user text, combining marks, user bar/tint, and bottom-up tail rendering" do
    # Consecutive info cells join into one dim row without error mark; single item for scroll hold.
    info_vm =
      new()
      |> ViewModel.info("resumed session")
      |> ViewModel.info("model: a/b")
      |> ViewModel.notice("aborted")
      |> ViewModel.info("model: c/d")

    assert cells(info_vm) == [
             {:infos, ["resumed session", "model: a/b"]},
             {:notice, "aborted"},
             {:infos, ["model: c/d"]}
           ]

    %ExRatatui.Widgets.Paragraph{text: info_lines} =
      Transcript.widget(info_vm, {0, 0}, %ExRatatui.Layout.Rect{width: 80, height: 10})

    assert [
             [%{content: "· resumed session · model: a/b", style: %{fg: nil, modifiers: [:dim]}}],
             [],
             [%{content: "✕ aborted", style: %{fg: :red}}],
             [],
             [%{content: "· model: c/d"}],
             []
           ] = Enum.map(info_lines, & &1.spans)

    assert Transcript.hold(info_vm, {2, 0}, 80, 3) == nil

    # Assistant text draws as Markdown; user text stays literal.
    md_vm =
      view_model([
        user("**a**"),
        %Message{role: :assistant, content: [%Message.Text{text: "**a** `b`"}]}
      ])

    %ExRatatui.Widgets.Paragraph{text: md_lines} =
      Transcript.widget(md_vm, {0, 0}, %ExRatatui.Layout.Rect{width: 20, height: 10})

    assert [
             [_bar, %{content: "**a**"}, _fill],
             [],
             [
               %{content: "a", style: %{fg: nil, modifiers: [:bold]}},
               %{content: " ", style: %{modifiers: []}},
               %{content: "b", style: %{fg: :yellow, modifiers: []}}
             ],
             []
           ] = Enum.map(md_lines, & &1.spans)

    # Combining mark after closing Markdown sign or prefix still draws.
    for {text, drawn} <- [{"**e**́x", "éx"}, {"- **́x**", "• ́x"}, {"```\ńx\n```", " ́x"}] do
      reply = %Message{role: :assistant, content: [%Message.Text{text: text}]}
      area = %ExRatatui.Layout.Rect{x: 0, y: 0, width: 6, height: 1}
      terminal = ExRatatui.init_test_terminal(6, 1)

      :ok =
        ExRatatui.draw(terminal, [{Transcript.widget(view_model([reply]), {0, 0}, area), area}])

      assert ExRatatui.get_buffer_content(terminal) =~ drawn, inspect(text)
    end

    # User message bar + tint fill across wrapped rows, width bounds, and full-width tint for emoji/conjuncts.
    u_vm = view_model([user("one two three four")])

    %ExRatatui.Widgets.Paragraph{text: u_lines} =
      Transcript.widget(u_vm, {0, 0}, %ExRatatui.Layout.Rect{width: 12, height: 10})

    tint = %ExRatatui.Style{fg: :white, bg: :black}
    fill = String.duplicate(" ", 12)

    assert [
             [
               %{content: "▌ ", style: %{fg: :blue, bg: :black}},
               %{content: "one two", style: ^tint},
               %{content: ^fill, style: ^tint}
             ],
             [%{content: "▌ "}, %{content: "three four"}, %{content: ^fill, style: ^tint}],
             []
           ] = Enum.map(u_lines, & &1.spans)

    wide_u = view_model([user("a 語 क्षि b")])

    for width <- 0..8 do
      %ExRatatui.Widgets.Paragraph{text: w_lines} =
        Transcript.widget(wide_u, {0, 0}, %ExRatatui.Layout.Rect{width: width, height: 30})

      for %{spans: [_ | _] = spans} <- w_lines do
        text = spans |> Enum.map_join(& &1.content) |> String.trim_trailing()

        assert Helyx.TUI.Wrap.columns(text) <= max(width, 1) or String.length(text) == 1,
               "width #{width}: #{inspect(text)}"
      end
    end

    # Covers glyphs wider than text width (no bar, keeps tint) and a conjunct the
    # width rule counts as 79 columns at width 80 even though terminals draw it narrower.
    conjunct = String.duplicate("क्", 39) <> "क"

    for {text, width} <- [
          {"hi", 12},
          {"👩‍💻", 12},
          {"🇺🇸 x", 12},
          {"👍🏽", 12},
          {"語", 3},
          {"👍🏽", 5},
          {"hi", 2},
          {"क्", 3},
          {"123456789\u0600", 12},
          {"\u0600", 1},
          {"\u0600", 3},
          {conjunct, 80}
        ] do
      area = %ExRatatui.Layout.Rect{x: 0, y: 0, width: width, height: 1}
      terminal = ExRatatui.init_test_terminal(width, 1)
      hashes = %ExRatatui.Widgets.Paragraph{text: String.duplicate("#", width)}

      :ok =
        ExRatatui.draw(terminal, [
          {hashes, area},
          {Transcript.widget(view_model([user(text)]), {0, 0}, area), area}
        ])

      refute ExRatatui.get_buffer_content(terminal) =~ "#", inspect(text)
    end

    # Bottom-up newest-output view matches tail of scrolled view (#667) and skips cells above screen.
    call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{"command" => "ls"}}
    res = Message.tool_result(call, {:ok, Enum.map_join(1..6, "\n", &"line #{&1}")})
    open_c = %Message.ToolCall{id: "c2", name: "read", arguments: %{"path" => "a"}}

    sample = [
      {:infos, ["a", "b"]},
      user("question"),
      assistant([%Message.Text{text: "One.\n\n- two\n- three"}, call]),
      closed(call, res),
      {:infos, ["c"]},
      {:notice, "aborted"},
      {:infos, ["d", "e"]}
    ]

    streaming =
      events([
        {:message_start, %{message: assistant([])}},
        {:message_update, %{thinking_delta: "hm"}},
        {:message_update, %{text_delta: "Some **long** reply"}},
        {:message_update, %{tool_call: open_c}}
      ])

    for vm <- [
          view_model(sample),
          Enum.reduce(streaming, view_model(sample), &ViewModel.apply(&2, &1))
        ],
        vm <- [vm, ViewModel.toggle_expanded(vm)],
        width <- [12, 80] do
      all = Transcript.screen(vm, {0, 0}, %ExRatatui.Layout.Rect{width: width, height: 500})

      for height <- 1..(length(all) + 2) do
        area = %ExRatatui.Layout.Rect{width: width, height: height}
        assert Transcript.screen(vm, nil, area) == Enum.take(all, -height)
      end
    end

    lazy_vm = view_model([{:unknown} | List.duplicate({:notice, "aborted"}, 50)])
    lazy_area = %ExRatatui.Layout.Rect{width: 80, height: 10}
    assert length(Transcript.screen(lazy_vm, nil, lazy_area)) == 10
    assert_raise FunctionClauseError, fn -> Transcript.screen(lazy_vm, {0, 0}, lazy_area) end
  end
end
