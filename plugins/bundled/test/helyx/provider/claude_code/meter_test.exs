defmodule Helyx.Provider.ClaudeCode.MeterTest do
  # The usage of a Claude Code `done` (`docs/features/usage-and-limits.md`,
  # "Per provider"): the sum of the `result` lines since the last `done`,
  # and the cost as the difference of the process totals.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake, except: [result: 1, result: 2]
  import Helyx.Test.Events, only: [collect_until: 1, messages: 1, of_type: 2]
  import Helyx.Test.HarnessDriver, only: [pump: 4]

  alias Helyx.{Message, Session, Usage}
  alias Helyx.Provider.ClaudeCode
  alias Helyx.Provider.ClaudeCode.Meter
  alias Helyx.Test.{ClaudeCodeFake, SessionFile}

  # Two turns of one process, from a recorded run (`claude` 2.1.296,
  # `--model=opus`, 2026-10-13). `usage` is for the turn; `total_cost_usd`
  # and `modelUsage` add up over the process.
  @model "claude-opus-5-5"
  @zero %{"input_tokens" => 0, "output_tokens" => 0}
  @cut %{
    "subtype" => "error_during_execution",
    "is_error" => true,
    "terminal_reason" => "aborted_streaming",
    "num_turns" => 2
  }

  defp tok(w, r) do
    %{
      "input_tokens" => 2,
      "output_tokens" => 4,
      "cache_creation_input_tokens" => w,
      "cache_read_input_tokens" => r
    }
  end

  defp u1, do: tok(17_836, 10_960)
  defp u2, do: tok(17_994, 13_902)

  defp entry(basis \\ "list", window \\ 1_000_000),
    do: %{"costBasis" => basis, "contextWindow" => window, "costUSD" => 0.1}

  defp result(usage, total, model_usage \\ %{@model => entry()}),
    do: %{"usage" => usage, "total_cost_usd" => total, "modelUsage" => model_usage}

  defp call(meter, usage, total, model_usage \\ %{@model => entry()}) do
    meter
    |> Meter.assistant(%{"model" => @model, "usage" => usage})
    |> Meter.result(result(usage, total, model_usage))
  end

  defp done(meter, usage, total, model_usage \\ %{@model => entry()}),
    do: Meter.done(call(meter, usage, total, model_usage))

  test "accumulates tokens, cost deltas, pending results, and empty-modelUsage replays" do
    {first, meter} = done(%Meter{}, u1(), 0.144968)

    assert first == %Usage{
             input: 2,
             output: 4,
             cache_read: 10_960,
             cache_write: 17_836,
             cost: 0.144968,
             cost_kind: :list,
             context_tokens: 28_802,
             context_window: 1_000_000
           }

    {second, _} = done(meter, u2(), 0.2917884)
    assert %Usage{input: 2, cache_read: 13_902, context_tokens: 31_902} = second
    assert_in_delta second.cost, 0.2917884 - 0.144968, 1.0e-12

    # An unresolved steer, a positive `queued_turn_count`, and an aborted
    # turn all give results with no `done` in between.
    {batched, _} = %Meter{} |> call(u1(), 0.1) |> call(u2(), 0.25) |> Meter.done()
    assert %Usage{input: 4, output: 8, cache_read: 24_862, cache_write: 35_830} = batched
    assert {batched.cost, batched.context_tokens} == {0.25, 31_902}

    # A replayed line's result, as a real program sends it (research note,
    # 2026-10-13): no model call, and the cost of the turn stays known.
    replayed_meter = Meter.result(%Meter{}, result(@zero, 0, %{}))
    assert {%Usage{input: 2, cost: 0.1, cost_kind: :list}, _} = done(replayed_meter, u1(), 0.1)
  end

  test "yields nil cost on invalid usage, cut streams, non-list basis, or falling totals" do
    for bad <- [nil, %{"input_tokens" => "2"}, %{"input_tokens" => -1}] do
      meter = %Meter{} |> call(u1(), 0.1) |> Meter.result(result(bad, 0.2))
      {usage, meter} = Meter.done(meter)
      assert %Usage{input: 2, output: 4, cost: nil, cost_kind: nil} = usage
      # The mark is not known, so the next cost is not known either.
      assert {%Usage{cost: nil}, _} = done(meter, u2(), 0.3)
    end

    # The results of two real runs (`claude` 2.1.296, haiku, 2026-10-13):
    # an interrupt while a call streamed. The cut call is in no total, so
    # the next done has cost nil; the done after it is known again.
    cut_meter = Meter.result(%Meter{}, Map.merge(result(@zero, 0, %{}), @cut))
    {usage, meter} = done(cut_meter, u1(), 0.00347625)
    assert %Usage{input: 2, cost: nil, cost_kind: nil} = usage
    assert {%Usage{cost: cost, cost_kind: :list}, _} = done(meter, u1(), 0.005)
    assert_in_delta cost, 0.005 - 0.00347625, 1.0e-12

    # During a later call: the total stays at the value before it.
    {_, meter} = done(%Meter{}, u1(), 0.00344765)
    meter = Meter.result(meter, Map.merge(result(@zero, 0.00344765, %{@model => entry()}), @cut))
    assert {%Usage{cost: nil}, _} = done(meter, u1(), 0.004)

    for model_usage <- [%{@model => entry("billed")}, %{@model => %{}}, nil] do
      assert {%Usage{input: 2, cost: nil}, _} = done(%Meter{}, u1(), 0.1, model_usage)
    end

    {_, meter} = done(%Meter{}, u1(), 0.5)
    assert {%Usage{input: 2, cost: nil}, _} = done(meter, u1(), 0.4)
  end

  test "resolves context windows, ignores bad assistant lines, and enforces wire bounds" do
    base = Meter.assistant(%Meter{}, %{"model" => @model, "usage" => u1()})

    for bad <- [%{"usage" => %{"input_tokens" => -1}, "model" => 7}, %{}],
        do: assert(Meter.assistant(base, bad) == base)

    other = %{"other" => entry("list", 200_000), @model => entry("list", 300_000)}
    only = %{"alias-key" => entry("list", 400_000)}
    none = %{"a" => entry(), "b" => entry()}
    config = Meter.start(nil, 500_000)

    # The window is of the only entry, or of the entry of the last model;
    # the serving side wins over config, and config gives a window it lacks.
    for {label, start_meter, model_usage, expected} <- [
          {"last model", %Meter{}, other, 300_000},
          {"only entry", %Meter{}, only, 400_000},
          {"ambiguous", %Meter{}, none, nil},
          {"serving beats config", config, other, 300_000},
          {"config fallback", config, none, 500_000}
        ] do
      {usage, _} = done(start_meter, u1(), 0, model_usage)
      assert {usage.context_window, usage.cost} == {expected, 0}, label
    end

    # The wire bound: tokens 0 to 10^9, cost 0 to 10^6, window 1 to 10^9. A
    # result with a value outside it is a result with no valid usage.
    at = %{"input_tokens" => 10 ** 9, "output_tokens" => 10 ** 9}
    {bound, _} = done(%Meter{}, at, 10 ** 6, %{@model => entry("list", 10 ** 9)})
    assert %Usage{input: 1_000_000_000, cost: 1_000_000, context_window: 1_000_000_000} = bound

    for {usage, total, window} <- [
          {%{at | "input_tokens" => 10 ** 9 + 1}, 1, 1},
          {Map.put(at, "cache_read_input_tokens", 10 ** 9 + 1), 1, 1},
          {at, 10 ** 6 + 0.01, 1},
          {at, -0.01, 1},
          {at, "1", 1},
          {at, 1, 10 ** 9 + 1},
          {at, 1, 0}
        ] do
      meter = Meter.result(%Meter{}, result(usage, total, %{@model => entry("list", window)}))
      assert {%Usage{input: 0, cost: nil, context_window: nil}, _} = Meter.done(meter)
    end
  end

  describe "through the provider process" do
    @describetag :tmp_dir
    setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

    @sum %Usage{input: 4, output: 8, cache_read: 24_862, cache_write: 35_830}

    defp sandbox(ctx, name) do
      root = Path.join(ctx.tmp_dir, name)
      {bin, work} = {Path.join(root, "bin"), Path.join(root, "work")}
      Enum.each([bin, work], &File.mkdir_p!/1)
      for f <- ~w(claude out.quiet), do: File.cp!(Path.join(ctx.bin, f), Path.join(bin, f))
      File.chmod!(Path.join(bin, "claude"), 0o755)
      %{ctx | bin: bin, work: work}
    end

    defp merge_json(base, fields), do: base |> JSON.decode!() |> Map.merge(fields) |> j()
    defp ok_json(fields), do: merge_json(ClaudeCodeFake.result("ok"), fields)

    defp result_line(usage, total, queued \\ 0),
      do: ok_json(Map.put(result(usage, total), "queued_turn_count", queued))

    # A result with `total_cost_usd` `total`; `:unknown` has no
    # `modelUsage` and `:bad` no valid `usage`, so the cost is not known.
    defp total_line({:unknown, total}), do: ok_json(result(u1(), total, nil))
    defp total_line({:bad, total}), do: ok_json(result(nil, total))
    defp total_line(total), do: result_line(u1(), total)

    # An aborted turn's result, with the usage of one call.
    defp aborted_line(total \\ 0.1), do: merge_json(aborted(), result(u1(), total))

    # The real shape: the interrupt answers the open call with an
    # `is_error` result, then `aborted_tools`.
    defp rejected(id) do
      block = %{tool_use_id: id, type: "tool_result", content: "no", is_error: true}
      j(%{type: "user", message: %{role: "user", content: [block]}})
    end

    defp finish_direct(state, actions \\ []) do
      {actions, state} = pump(ClaudeCode, state, actions, &ended?/1)
      closed(state)
      assert [{:done, %{usage: usage}}] = for({:done, _} = d <- events_of(actions), do: d)
      usage
    end

    defp direct_usage(work) do
      ctx = %Helyx.Context{messages: [Message.user("x")]}
      {_from, actions, state} = request(harness(work), {:turn, "t1", ctx})
      finish_direct(state, actions)
    end

    defp prompt_usage(session, text) do
      [_user, %Message{role: :assistant, usage: %Usage{} = u}] = messages(prompt(session, text))
      u
    end

    defp resume_usage(ctx, session, check \\ fn _ -> :ok end) do
      SessionFile.stop(session)
      resumed = resume(ctx)
      check.(resumed)
      u = prompt_usage(resumed, "back")
      SessionFile.stop(resumed)
      u
    end

    defp abort_turn(session) do
      :ok = Session.prompt(session, "sleep")
      until_tool_call()
      :ok = Session.abort(session)
      assert [%{outcome: :aborted}] = of_type(collect_until(:turn_end), :turn_end)
    end

    defp until_tool_call do
      case List.last(collect_until(:message_update)) do
        %{data: %{tool_call: _}} -> :ok
        _ -> until_tool_call()
      end
    end

    defp norm(cost) when is_float(cost), do: Float.round(cost, 12)
    defp norm(cost), do: cost

    test "direct turns fold queued_turn_count, unresolved steers, and prior program turns",
         %{bin: bin, work: work} do
      # Program 1 — positive queued_turn_count: the done holds both results.
      lines = [delta("a"), result_line(u1(), 0.1, 2), delta("b"), result_line(u2(), 0.25)]
      turn(bin, 1, 1, begin() ++ lines)
      assert %{direct_usage(work) | context_window: nil} == %{@sum | cost: 0.25, cost_kind: :list}

      # Program 2 — unresolved steer: the done holds the result before and after.
      turn(bin, 2, 1, begin() ++ [delta("a")])
      rest = [result_line(u1(), 0.1), lifecycle("started"), delta("b"), result_line(u2(), 0.25)]
      turn(bin, 2, 2, rest)
      state = running_to(work, {:text_delta, "a"})
      {_from, [{:reply, _, :ok}], state} = request(state, {:steer, "t1", "s1", "more"})
      steered = finish_direct(state)
      assert %{steered | context_window: nil} == %{@sum | cost: 0.25, cost_kind: :list}

      # Program 3 — a program turn before the turn's line: its lines belong to
      # no Helyx turn, and its calls are in the totals. The only assistant line
      # is of the program turn, so the context is of it.
      program = [lifecycle("queued"), init(), tool_use("p1", %{}), rejected("p1"), aborted_line()]
      turn(bin, 3, 1, program ++ [lifecycle("started"), init(), result_line(u2(), 0.3)])
      usage = direct_usage(work)
      assert %Usage{input: 4, cost: 0.3, cost_kind: :list, context_tokens: 19} = usage
    end

    test "errored and user-aborted session turns carry their usage into the next done",
         %{bin: bin} = ctx do
      turn(bin, 1, 1, begin() ++ [delta("a"), aborted_line()])
      turn(bin, 1, 2, begin() ++ [delta("b"), result_line(u2(), 0.3)])
      session = start(ctx)
      assert [%{outcome: :error}] = of_type(prompt(session, "one"), :turn_end)
      next = prompt_usage(session, "two")
      assert %Usage{input: 4, output: 8, cache_write: 35_830, cost: 0.3, cost_kind: :list} = next
      SessionFile.stop(session)

      call = tool_use("toolu_01", %{"command" => "sleep 20"})
      turn(bin, 2, 1, begin() ++ [delta("so far"), call])
      ctl = [interrupted(), tool_result("toolu_01", "interrupted"), aborted_line()]
      script(bin, "ctl.2", ctl)
      turn(bin, 2, 2, begin() ++ [delta("b"), result_line(u2(), 0.3)])
      session = start(ctx)
      abort_turn(session)
      next = prompt_usage(session, "next")
      expected = %{@sum | cost: 0.3, cost_kind: :list, context_tokens: 19}
      assert %{next | context_window: nil} == expected
      SessionFile.stop(session)
    end

    # The costs of the dones of program 1, one turn for each total, and
    # of the first done of program 2 after a resume of the session. The
    # stored usages, tokens included, are the live ones.
    defp resumed_costs(%{bin: bin} = ctx, totals, resumed_total) do
      for {total, k} <- Enum.with_index(totals, 1),
          do: turn(bin, 1, k, begin() ++ [total_line(total)])

      turn(bin, 2, 1, begin() ++ [total_line(resumed_total)])
      session = start(ctx)
      before = for _ <- totals, do: prompt_usage(session, "p")

      check = fn s ->
        stored = :sys.get_state(Session.pid(s)).transcript
        assert for(%Message{role: :assistant, usage: u} <- stored, do: u) == before
      end

      Enum.map(before ++ [resume_usage(ctx, session, check)], &norm(&1.cost))
    end

    # A done at 0.1, then a user abort of a plain call, then the turns of
    # `between`, then a reconnect. Returns the costs of the dones after
    # the abort; the last one is of the resumed program.
    defp resumed_after_abort(%{bin: bin} = ctx, between) do
      turn(bin, 1, 1, begin() ++ [total_line(0.1)])
      turn(bin, 1, 2, begin() ++ [delta("so far"), tool_use("toolu_02", %{})])
      script(bin, "ctl.1", [interrupted(), rejected("toolu_02"), aborted_line(0.12)])

      for {total, k} <- Enum.with_index(between, 3),
          do: turn(bin, 1, k, begin() ++ [total_line(total)])

      turn(bin, 2, 1, begin() ++ [total_line(0.4)])
      session = start(ctx)
      prompt(session, "one")
      abort_turn(session)
      costs = for _ <- between, do: norm(prompt_usage(session, "p").cost)
      costs = costs ++ [norm(resume_usage(ctx, session).cost)]
      assert resume_flag?(bin, 2)
      costs
    end

    # `docs/features/usage-and-limits.md`, "Per provider": a resumed
    # program reports the totals of its harness session, so the mark is the
    # sum of the stored costs.
    test "resumed sessions track stored cost mark, cut-call over-mark, and lost-resume reset",
         ctx do
      for {label, totals, resumed, expected} <- [
            {"delta", [0.1, 0.25], 0.4, [0.1, 0.15, 0.15]},
            {"unknown_cost", [0.1, {:unknown, 0.2}], 0.3, [0.1, nil, nil]},
            {"invalid_usage", [0.1, {:bad, 0.2}], 0.3, [0.1, nil, nil]},
            {"below_mark", [0.5], 0.3, [0.5, nil]}
          ] do
        assert resumed_costs(sandbox(ctx, label), totals, resumed) == expected, label
      end

      # The over-mark: the live cost is known, since the main call is in the
      # total, but the transcript does not show which call the abort cut.
      assert resumed_after_abort(sandbox(ctx, "abort_reconnect"), []) == [nil]
      assert resumed_after_abort(sandbox(ctx, "abort_recover"), [0.3]) == [0.2, 0.1]

      # A lost resume starts a new harness session, so its mark is 0. The new
      # meter keeps the window of config (#622): this result gives none.
      sub = sandbox(ctx, "lost_resume")
      no_window = ok_json(result(u1(), 0.05, %{}))
      turn(sub.bin, 1, 1, begin() ++ [total_line(0.4)])
      script(sub.bin, "start.2", [lost(sid())], "exit 1\n")
      turn(sub.bin, 3, 1, [init(), replayed() | begin()] ++ [no_window])

      # The catalog snapshot has the window of this model.
      session = start(sub, "claude-code/claude-haiku-4-5")
      assert prompt_usage(session, "p").cost == 0.4
      assert %Usage{cost: 0.05, context_window: 200_000} = resume_usage(sub, session)
    end
  end
end
