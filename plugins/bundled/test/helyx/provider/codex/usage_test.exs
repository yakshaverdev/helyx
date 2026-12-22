defmodule Helyx.Provider.Codex.UsageTest do
  # The usage of a Codex `done` (`docs/features/usage-and-limits.md`, "Per
  # provider"): the sum of `tokenUsage.last` since the last `done`.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.Events

  alias Helyx.{Message, ModelInfo, Usage}
  alias Helyx.Provider.Codex.Items

  # `last` of two recorded notifications (codex-cli 0.162.1, 2026-10-13).
  @base %{"cacheWriteInputTokens" => 0, "outputTokens" => 5, "reasoningOutputTokens" => 0}
  @call1 Map.merge(@base, %{
           "totalTokens" => 24_444,
           "inputTokens" => 24_439,
           "cachedInputTokens" => 11_648
         })
  @call2 Map.merge(@base, %{
           "totalTokens" => 27_912,
           "inputTokens" => 27_907,
           "cachedInputTokens" => 24_320
         })

  # Prices in USD per million tokens; `info` as `Helyx.ModelInfo.lookup/4` gives it.
  @prices %{input: 2.0, output: 10.0, cache_read: 0.5, cache_write: 4.0}
  @priced %Items{info: %ModelInfo{context_window: 400_000, prices: @prices}}

  defp params(last, window \\ 475_000),
    do: %{"tokenUsage" => %{"last" => last, "total" => last, "modelContextWindow" => window}}

  # A line of the running turn "tu" of the thread "th".
  defp line(params), do: %{"params" => Map.merge(%{"threadId" => "th", "turnId" => "tu"}, params)}

  defp notify(items, last, window \\ 475_000),
    do: Items.usage(line(params(last, window)), "th", "tu", items)

  defp done_usage(items, compact? \\ false) do
    {:done, %{usage: usage}} = Items.terminal(%{"status" => "completed"}, items, compact?)
    usage
  end

  defp call_cost(%{"inputTokens" => inp, "cachedInputTokens" => cached, "outputTokens" => out}),
    do: (inp - cached) * 2.0e-6 + out * 1.0e-5 + cached * 5.0e-7

  test "sums tokenUsage.last across notifications, handles empty done, and resolves window" do
    assert done_usage(%Items{}) == %Usage{}
    items = %Items{} |> notify(@call1) |> notify(@call2, 400_000)

    assert done_usage(items) == %Usage{
             input: 24_439 - 11_648 + 27_907 - 24_320,
             output: 10,
             cache_read: 11_648 + 24_320,
             cache_write: 0,
             context_tokens: 27_912,
             context_window: 400_000
           }

    # Serving-side window wins over config; config fills in a missing window; done resets items.
    assert %Usage{context_window: 475_000} = @priced |> notify(@call1) |> done_usage()
    assert %Usage{context_window: 400_000} = @priced |> notify(@call1, nil) |> done_usage()
    assert %Usage{context_window: nil, cost: nil} = done_usage(notify(%Items{}, @call1, nil))
    assert Items.next({:done, %{}}, items, false) == %Items{}
  end

  test "prices calls, carries compaction once, and drops cost on cache writes or lost usage" do
    priced1 = notify(@priced, @call1)
    assert %Usage{cost_kind: :list, cost: cost} = priced1 |> notify(@call2) |> done_usage()
    assert_in_delta cost, call_cost(@call1) + call_cost(@call2), 1.0e-12

    # docs/features/harness-compaction.md: the compaction call goes into the next `done`, once.
    assert done_usage(priced1, true) == nil
    rolled = notify(Items.next({:done, %{}}, priced1, true), @call2)
    assert %Usage{cost_kind: :list, cost: cost} = done_usage(rolled)
    assert_in_delta cost, call_cost(@call1) + call_cost(@call2), 1.0e-12

    after_done = Items.next({:done, %{}}, rolled, false)
    assert %Usage{cost: cost} = after_done |> notify(@call2) |> done_usage()
    assert_in_delta cost, call_cost(@call2), 1.0e-12

    # Probes of #557 saw `cacheWriteInputTokens` only at 0, so writes drop pricing.
    with_write = notify(priced1, %{@call2 | "cacheWriteInputTokens" => 1})
    assert %Usage{cache_write: 1, cost: nil, cost_kind: nil} = done_usage(with_write)

    # Error/bad-notification keeps sums and sets `lost?` (cost nil) until the next done clears it.
    interrupted = Items.next({:error, {:codex, "interrupted", ""}}, priced1, false)
    assert %Items{usage: usage, lost?: true} = interrupted
    assert usage == priced1.usage
    assert %Usage{cost: nil} = interrupted |> notify(@call2) |> done_usage()

    lost = priced1 |> notify(%{@call1 | "inputTokens" => -1}) |> notify(@call2)
    assert %Usage{cost: nil, output: 10} = done_usage(lost)
    next = Items.next({:done, %{}}, lost, false)
    assert %Usage{cost: cost} = next |> notify(@call2) |> done_usage()
    assert_in_delta cost, call_cost(@call2), 1.0e-12
  end

  test "flags bad shapes, wrong turns, and out-of-bound values while ignoring child threads" do
    items = notify(@priced, @call1)
    bad_lasts = [nil, [1], %{}, %{"inputTokens" => 1000}, %{"outputTokens" => 5}]
    outer_bad = [%{}, %{"tokenUsage" => "x"}, %{"tokenUsage" => %{"total" => @call1}}]

    for bad <- outer_bad ++ for(v <- bad_lasts, do: %{"tokenUsage" => %{"last" => v}}) do
      lost = Items.usage(line(bad), "th", "tu", items)
      assert lost == %{items | lost?: true}, inspect(bad)
      assert match?(%Usage{cost: nil}, done_usage(lost)), inspect(bad)
    end

    good = params(@call2)
    assert Items.usage(line(good), "th", "other turn", items) == %{items | lost?: true}
    assert Items.usage(line(good), "th", nil, items) == %{items | lost?: true}
    assert Items.usage(line(Map.put(good, "threadId", "child")), "th", "tu", items) == items

    # Wire bound: 10^9 is mapped; over 10^9, bad window, non-int, or cached > input sets lost?.
    at = %{"inputTokens" => 10 ** 9, "outputTokens" => 10 ** 9, "totalTokens" => 10 ** 9}
    bounded = notify(%Items{}, at, 10 ** 9)
    assert %Usage{input: 1_000_000_000, context_window: 1_000_000_000} = done_usage(bounded)

    over =
      for k <- ~w(inputTokens outputTokens totalTokens cacheWriteInputTokens),
          do: {Map.put(at, k, 10 ** 9 + 1), 1}

    extras = [
      {%{"inputTokens" => 5, "outputTokens" => 5, "cachedInputTokens" => 6}, 1},
      {%{"inputTokens" => "5", "outputTokens" => 5}, 1},
      {at, 10 ** 9 + 1},
      {at, 0}
    ]

    for {last, window} <- over ++ extras do
      assert notify(bounded, last, window) == %{bounded | lost?: true}, inspect({last, window})
    end
  end

  describe "through the provider process" do
    @describetag :tmp_dir
    setup {Helyx.Test.CodexFake, :setup_fake}

    test "an interrupted turn, then a completed turn: the done holds both", %{bin: bin} = ctx do
      usage_note = &usage(tid(), params(&1)["tokenUsage"])
      fresh(bin, 1, tid(), [usage_note.(@call1), turn_end(tid(), "interrupted")])
      lines2 = message(tid(), "m", "Hi.") ++ [usage_note.(@call2), turn_end(tid(), "completed")]
      on(bin, 1, "turn/start", as_turn(turn(tid(), lines2), "turn2"), "", 2)

      session = start(ctx)
      assert [%{outcome: :error}] = of_type(prompt(session, "one"), :turn_end)
      events = prompt(session, "two")

      assert [%Message{role: :user}, %Message{role: :assistant, usage: usage}] = messages(events)
      assert usage.input == 24_439 - 11_648 + 27_907 - 24_320
      assert %Usage{context_tokens: 27_912, context_window: 475_000, cost: nil} = usage
    end
  end
end
