defmodule Helyx.Provider.ClaudeCode.CompactTest do
  # The compaction of the program's own history
  # (docs/features/harness-compaction.md), in the line shapes of
  # `docs/research/claude-code-stream-json.md`, "Compaction".
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.Events
  import Helyx.Test.HarnessDriver

  alias Helyx.{Context, Message, ProviderError, Session}
  alias Helyx.Provider.ClaudeCode
  alias Helyx.Test.{Hands, SessionFile}

  @moduletag :tmp_dir

  # A hang guard for the fake program's turns: far above the local reply, so
  # a loaded machine does not fail a test.
  @load_ms 30_000

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  defp status(fields),
    do: j(Map.merge(%{type: "system", subtype: "status", session_id: sid()}, fields))

  defp compacting, do: status(%{status: "compacting"})
  defp compact_ok, do: status(%{status: nil, compact_result: "success"})

  defp boundary(trigger, before, after_) do
    meta = %{trigger: trigger, pre_tokens: before, post_tokens: after_, duration_ms: 2903}
    j(%{type: "system", subtype: "compact_boundary", compact_metadata: meta, session_id: sid()})
  end

  defp summary do
    msg = %{role: "user", content: [%{type: "text", text: "This session is continued"}]}
    j(%{type: "user", message: msg, session_id: sid()})
  end

  defp compact_result,
    do: replayed() |> JSON.decode!() |> Map.put("queued_turn_count", 0) |> j()

  # The lines of a `/compact` that compacts, as the program gives them.
  defp compaction(before, after_) do
    out = "<local-command-stdout>Compacted </local-command-stdout>"
    replay = j(%{type: "user", message: %{role: "user", content: out}, isReplay: true})
    head = [compacting(), compact_ok(), init(), boundary("manual", before, after_)]
    begin() ++ head ++ [summary(), replay, compact_result()]
  end

  defp failed_compact(error, text) do
    done = status(%{status: nil, compact_result: "failed", compact_error: error})
    [done, init(), assistant(%{type: "text", text: text}), compact_result()]
  end

  # A `result` line with the process total `total` (research note, "The cost of `/compact`").
  defp costed(line, total) do
    entry = %{"costBasis" => "list", "contextWindow" => 1_000_000}
    fields = %{"total_cost_usd" => total, "modelUsage" => %{"claude-haiku-5-5" => entry}}
    line |> JSON.decode!() |> Map.merge(fields) |> j()
  end

  defp cost_reply(text, total), do: begin() ++ [delta(text), costed(result(text), total)]
  defp cost_compaction(total), do: List.update_at(compaction(9, 2), -1, &costed(&1, total))

  defp sandbox(ctx, name) do
    root = Path.join(ctx.tmp_dir, name)
    {bin, work} = {Path.join(root, "bin"), Path.join(root, "work")}
    File.mkdir_p!(bin)
    File.mkdir_p!(work)

    for file <- ["claude", "out.quiet"],
        do: File.cp!(Path.join(ctx.bin, file), Path.join(bin, file))

    File.chmod!(Path.join(bin, "claude"), 0o755)
    %{ctx | bin: bin, work: work}
  end

  defp finish_cost(ctx, session, true) do
    SessionFile.stop(session)
    usage = finish_cost(ctx, resume(ctx), false)
    assert Enum.count(args(ctx.bin, 2), &String.starts_with?(&1, "--resume=")) == 1
    usage
  end

  defp finish_cost(_ctx, session, false) do
    assert [_user, %{usage: usage}] = messages(prompt(session, "next"))
    SessionFile.stop(session)
    usage
  end

  defp run_costs(ctx, tag, live_k, setup_fn, drive_fn) do
    for {reconnect?, {prog, k}} <- [{false, {1, live_k}}, {true, {2, 1}}] do
      c = sandbox(ctx, "#{tag}_#{reconnect?}")
      turn(c.bin, 1, 1, cost_reply("a", 0.1))
      setup_fn.(c.bin)
      turn(c.bin, prog, k, cost_reply("b", 0.25))
      session = start(c)
      assert [_user, %{usage: %{cost: 0.1}}] = messages(prompt(session, "one"))
      drive_fn.(session)
      {reconnect?, finish_cost(c, session, reconnect?)}
    end
  end

  defp compact_done(session) do
    assert :ok = Session.compact(session)
    assert List.last(collect_until(:turn_end)).data == %{outcome: :done}
  end

  defp abort_turn(session) do
    :ok = Session.abort(session)
    assert [%{outcome: :aborted}] = of_type(collect_until(:turn_end), :turn_end)
  end

  defp run_closed(state, req) do
    {_from, actions, state} = request(state, req)
    {actions, state} = pump(ClaudeCode, state, actions, &ended?/1)
    closed(state)
    events_of(actions)
  end

  test "/compact emits compaction without a message and keeps later turns in one program",
       %{bin: bin} = ctx do
    turn(bin, 1, 1, reply("Hi."))
    turn(bin, 1, 2, compaction(29_557, 3_926))
    turn(bin, 1, 3, reply("Two."))

    session = start(ctx)
    prompt(session, "hello")
    assert :ok = Session.compact(session, "keep it short")
    events = collect_until(:turn_end, @load_ms)

    # The compact aborts the running prompt turn first: that turn_end has no
    # compaction event, so the next turn_end is the compaction turn's.
    events =
      if of_type(events, :compaction) == [], do: collect_until(:turn_end, @load_ms), else: events

    assert [%{trigger: :manual, tokens_before: 29_557, tokens_after: 3_926}] =
             of_type(events, :compaction)

    assert List.last(events).data == %{outcome: :done}
    assert messages(events) == []
    assert [%{role: :user}, %{role: :assistant}] = snapshot(session).messages
    assert Message.text(List.last(messages(prompt(session, "two")))) == "Two."
    assert programs(bin) == "1"
    refute "--disable-slash-commands" in args(bin, 1)

    assert [
             _hello,
             %{"type" => "user", "uuid" => uuid, "message" => %{"content" => [compact_block]}},
             %{"message" => %{"content" => [%{"text" => "two"}]}}
           ] = stdin(bin, 1)

    assert is_binary(uuid)
    assert %{"type" => "text", "text" => "/compact keep it short"} = compact_block
  end

  # Cost accounting across `/compact`, live and after reconnect:
  # - A resumed program reports harness totals, so the first done carries compaction cost.
  # - After an aborted streaming call (`aborted_streaming`), the cut message has no usage,
  #   so the next done's cost is unknown (`Transcript.resume/3`).
  # - An interrupt during `/compact` fails the compaction and keeps the total intact, so
  #   the next done keeps a known cost (research note, "An interrupt during `/compact`").
  test "compaction cost accounting across normal, cut-reply, and cut-compact flows", ctx do
    normal = run_costs(ctx, "normal", 3, &turn(&1, 1, 2, cost_compaction(0.15)), &compact_done/1)

    for {reconnect?, u} <- normal do
      label = "normal reconnect=#{reconnect?}"
      assert u.cost_kind == :list, label
      assert_in_delta u.cost, 0.15, 1.0e-12, label
    end

    cut_fields = %{"terminal_reason" => "aborted_streaming", "usage" => %{"input_tokens" => 1}}
    cut = aborted() |> JSON.decode!() |> Map.merge(cut_fields) |> j() |> costed(0.1)

    cut_setup = fn bin ->
      turn(bin, 1, 2, begin() ++ [delta("so far")])
      script(bin, "ctl.1", [interrupted(), cut])
      turn(bin, 1, 3, cost_compaction(0.15))
    end

    cut_drive = fn s ->
      :ok = Session.prompt(s, "two")
      collect_until(:message_update)
      abort_turn(s)
      compact_done(s)
    end

    for {reconnect?, u} <- run_costs(ctx, "cut_reply", 4, cut_setup, cut_drive),
        do: assert(u.cost == nil, "cut_reply reconnect=#{reconnect?}")

    aborted_msg = "API Error: Request was aborted."
    failed = List.update_at(failed_compact(aborted_msg, aborted_msg), -1, &costed(&1, 0.1))

    int_setup = fn bin ->
      turn(bin, 1, 2, begin() ++ [compacting()])
      script(bin, "ctl.1", [interrupted() | failed])
    end

    int_drive = fn s ->
      assert :ok = Session.compact(s)
      abort_turn(s)
    end

    for {reconnect?, u} <- run_costs(ctx, "cut_compact", 3, int_setup, int_drive),
        do: assert_in_delta(u.cost, 0.15, 1.0e-12, "cut_compact reconnect=#{reconnect?}")
  end

  # Core fails a compaction turn that has no boundary (Compaction.outcome/2).
  test "direct /compact outcomes: no history, error text, empty error, and missing boundary",
       %{bin: bin, work: work} do
    assert {from, actions, fresh} = request(harness(work), {:compact, "t1", "x"})

    assert [
             {:reply, ^from, :ok},
             {:event, "t1", {:error, %ProviderError{kind: :compaction_failed}}}
           ] = actions

    assert fresh.turn.phase == :idle and not fresh.sent?
    closed(fresh)
    refute File.exists?(Path.join(bin, "count"))

    msg = "Not enough messages."
    err = %ProviderError{provider: "claude-code", kind: :compaction_failed, text: msg}
    empty = {:compaction_failed, ""}

    cases = [
      {"error text", [compacting() | failed_compact(msg, msg)], &(&1 == [{:error, err}])},
      {"empty error", [compacting() | failed_compact("", msg)], &(&1 == [{:error, empty}])},
      {"no boundary", [result("done", 0)], &match?([{:done, _}], &1)}
    ]

    for {{label, lines, ok?}, n} <- Enum.with_index(cases, 1) do
      turn(bin, n, 1, begin() ++ lines)
      events = run_closed(harness(work, resume_id: stored(sid())), {:compact, "t1", ""})
      assert ok?.(events), "#{label}: #{inspect(events)}"
    end

    assert [%{"message" => %{"content" => [%{"text" => "/compact"}]}}] = stdin(bin, 1)
  end

  test "a lost session during compaction fails on the fresh program", %{bin: bin, work: work} do
    script(bin, "start.1", [lost(sid())], "exit 1\n")
    {_, actions, state} = request(harness(work, resume_id: stored(sid())), {:compact, "t1", ""})

    # The lost program exits by itself. The test waits for that exit before
    # the relaunch, so the release finds the groups gone and does not wait
    # for their end (#718).
    port = state.stream.port
    assert_receive {^port, {:exit_status, _}}
    started = System.monotonic_time(:millisecond)
    {actions, state} = pump(ClaudeCode, state, actions, &ended?/1)
    Hands.assert_one_program(state.stream.handles, started)

    expected = %ProviderError{
      provider: "claude-code",
      kind: :compaction_failed,
      text: "no history in the program yet"
    }

    assert [{:error, ^expected}] = events_of(actions)
    assert state.turn.phase == :idle and not state.sent?
    closed(state)
    assert programs(bin) == "2"
    assert stdin(bin, 2) == []
  end

  test "auto-compaction in a model turn emits token counts or nil outside wire bounds",
       %{bin: bin, work: work} do
    auto =
      [compacting(), compact_ok(), boundary("auto", 36_064, 5_292), summary()] ++
        [delta("a"), assistant(%{type: "text", text: "a"}), result("a")]

    turn(bin, 1, 1, begin() ++ auto)
    turn(bin, 2, 1, begin() ++ [boundary("auto", 1_000_000_001, -1), result("a")])
    req = {:turn, "t1", %Context{messages: [Message.user("x")]}}
    events = run_closed(harness(work), req)

    assert [{:compaction, 36_064, 5_292}, {:text_delta, "a"}, {:done, _}] =
             Enum.reject(events, &match?({:resume_id, _, _}, &1))

    assert {:compaction, nil, nil} in run_closed(harness(work), req)
  end
end
