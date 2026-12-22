defmodule Helyx.TUI.FooterUsageTest do
  # The usage values of row 2 of the footer (#558, docs/features/usage-and-limits.md):
  # session totals and context % across live events and resumed snapshots.
  use ExUnit.Case, async: true

  import Helyx.Test.TUIRender, only: [view_model: 2]
  import Helyx.Test.ViewModelRule, only: [fold: 2]

  alias ExRatatui.Layout.Rect
  alias Helyx.{Event, Message, Usage}
  alias Helyx.Provider.ClaudeCode.Meter
  alias Helyx.Provider.Codex.Items
  alias Helyx.Provider.OpenAI.Events
  alias Helyx.Session.Snapshot
  alias Helyx.Store.Codec
  alias Helyx.TUI.{Footer, ViewModel}

  @model "m/x"

  defp event(type, data) do
    %Event{
      type: type,
      session_id: "s",
      instance_id: "i",
      turn_id: "t",
      seq: System.unique_integer([:positive, :monotonic]),
      data: data
    }
  end

  defp live(messages, model) do
    fold(
      view_model([], model),
      for message <- messages do
        type = if message.role == :tool_result, do: :tool_execution_end, else: :message_end
        event(type, %{message: message})
      end
    )
  end

  defp resumed(messages, model) do
    decoded =
      for m <- messages,
          do:
            %{m | id: "m1", origin: if(m.role == :user, do: %{kind: :user, id: nil})}
            |> Codec.encode()
            |> JSON.encode!()
            |> JSON.decode!()

    snapshot(Enum.map(decoded, &Codec.decode/1), model)
  end

  defp snapshot(messages, model) do
    {usage, context} = Helyx.Session.Totals.of(messages)

    ViewModel.from_snapshot(%Snapshot{
      instance_id: "i",
      seq: 0,
      messages: messages,
      turn: nil,
      model: model,
      queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
      persisting: true,
      usage: usage,
      context: context
    })
  end

  defp spans(vm) do
    %{text: [_row1, %{spans: spans}]} = Footer.widget("~", vm, nil, nil, nil)
    spans
  end

  defp text(vm), do: Enum.map_join(spans(vm), & &1.content)

  defp row(messages, model \\ @model) do
    row = text(live(messages, model))
    assert text(resumed(messages, model)) == row
    row
  end

  defp assistant(usage, model \\ @model, content \\ [%Message.Text{text: "Hi."}]),
    do: %Message{role: :assistant, content: content, model: model, usage: usage}

  defp usage(fields), do: struct!(Usage, fields)

  test "recorded provider streams (claude-code, codex, openai-compatible) agree across live and resume" do
    # claude-code: two turns, list cost, serving window
    entry = %{"costBasis" => "list", "contextWindow" => 1_000_000, "costUSD" => 0.1}

    cc_turn = fn meter, u, total ->
      meter
      |> Meter.assistant(%{"model" => "claude-opus-5-5", "usage" => u})
      |> Meter.result(%{
        "usage" => u,
        "total_cost_usd" => total,
        "modelUsage" => %{"claude-opus-5-5" => entry}
      })
      |> Meter.done()
    end

    {cc1, meter} =
      cc_turn.(
        %Meter{},
        %{
          "input_tokens" => 2,
          "cache_creation_input_tokens" => 17_836,
          "cache_read_input_tokens" => 10_960,
          "output_tokens" => 4
        },
        0.144968
      )

    {cc2, _} =
      cc_turn.(
        meter,
        %{
          "input_tokens" => 2,
          "cache_creation_input_tokens" => 17_994,
          "cache_read_input_tokens" => 13_902,
          "output_tokens" => 4
        },
        0.2917884
      )

    cc_model = "claude-code/opus"

    assert row(
             [
               Message.user("one"),
               assistant(cc1, cc_model),
               Message.user("two"),
               assistant(cc2, cc_model)
             ],
             cc_model
           ) ==
             "claude-code/opus · idle · in 60.6k out 8 · cache 40% · $0.29 list · 3%"

    # codex: two notifications, serving window, unknown cost, and empty terminal
    notify = fn items, last ->
      Items.usage(
        %{
          "params" => %{
            "threadId" => "th",
            "turnId" => "tu",
            "tokenUsage" => %{"last" => last, "modelContextWindow" => 475_000}
          }
        },
        "th",
        "tu",
        items
      )
    end

    codex_items =
      %Items{}
      |> notify.(%{
        "totalTokens" => 24_444,
        "inputTokens" => 24_439,
        "cachedInputTokens" => 11_648,
        "cacheWriteInputTokens" => 0,
        "outputTokens" => 5
      })
      |> notify.(%{
        "totalTokens" => 27_912,
        "inputTokens" => 27_907,
        "cachedInputTokens" => 24_320,
        "cacheWriteInputTokens" => 0,
        "outputTokens" => 5
      })

    {:done, %{usage: codex_u}} = Items.terminal(%{"status" => "completed"}, codex_items, false)
    codex_model = "codex/gpt-6.1-sol"

    assert row([Message.user("one"), assistant(codex_u, codex_model)], codex_model) ==
             "codex/gpt-6.1-sol · idle · in 52.3k out 10 · cache 68% · $? · 5%"

    {:done, %{usage: unknown_u}} = Items.terminal(%{"status" => "completed"}, %Items{}, false)

    assert row([assistant(unknown_u, codex_model)], codex_model) ==
             "codex/gpt-6.1-sol · idle · $?"

    # OpenAI-compatible SSE usage chunk with no window/price
    oai_body =
      Enum.map_join(
        [
          %{choices: [%{delta: %{content: "Hi."}, finish_reason: "stop"}]},
          %{
            choices: [],
            usage: %{
              prompt_tokens: 120,
              completion_tokens: 30,
              prompt_tokens_details: %{cached_tokens: 100}
            }
          }
        ],
        &"data: #{JSON.encode!(&1)}\n\n"
      ) <> "data: [DONE]\n\n"

    {:done, %{usage: oai_u}} =
      [oai_body] |> Events.events(%Helyx.ModelInfo{}) |> Enum.to_list() |> List.last()

    oai_model = "opencode-go/kimi-k2"

    assert row([Message.user("one"), assistant(oai_u, oai_model)], oai_model) ==
             "opencode-go/kimi-k2 · idle · in 120 out 30 · cache 83% · $?"
  end

  test "cost aggregation (billed/list/partial/unknown/nil/legacy) and tail snapshots (#658)" do
    priced = fn cost, kind ->
      assistant(usage(input: 100, output: 10, cost: cost, cost_kind: kind))
    end

    nils = fn msgs -> Enum.flat_map(msgs, &[assistant(nil), &1, Message.user("go")]) end

    case_row = fn msgs ->
      r = row(msgs)
      assert row(nils.(msgs)) == r
      String.replace_prefix(r, "#{@model} · idle", "")
    end

    unknown = assistant(usage(input: 100, output: 10))

    assert case_row.([priced.(0.5, :billed), priced.(0.73, :billed)]) ==
             " · in 200 out 20 · cache 0% · $1.23"

    assert case_row.([priced.(0.5, :list), priced.(0.73, :billed)]) ==
             " · in 200 out 20 · cache 0% · $1.23 list"

    assert case_row.([unknown, priced.(1.23, :billed)]) == " · in 200 out 20 · cache 0% · ≥$1.23"

    assert case_row.([unknown, priced.(1.23, :list)]) ==
             " · in 200 out 20 · cache 0% · ≥$1.23 list"

    assert case_row.([assistant(%Usage{}), assistant(%Usage{})]) == " · $?"
    assert case_row.([unknown]) == " · in 100 out 10 · cache 0% · $?"

    # Legacy pre-#557 usage decodes as unknown usage.
    entry =
      %{assistant(nil) | id: "m1"} |> Codec.encode() |> Map.put("usage", %{"input_tokens" => 5})

    assert text(snapshot([Codec.decode(entry)], @model)) == "#{@model} · idle · $?"

    assert row([]) == "#{@model} · idle"
    assert row([Message.user("one"), assistant(nil), Message.user("two")]) == "#{@model} · idle"

    # Tail snapshot (#658): totals come from snapshot fields, not messages; later events add once.
    costly =
      assistant(
        usage(
          input: 100,
          output: 10,
          cost: 0.5,
          cost_kind: :list,
          context_tokens: 40,
          context_window: 100
        )
      )

    msgs = [Message.user("one"), costly, Message.user("two")]
    {tot_u, tot_ctx} = Helyx.Session.Totals.of(msgs)

    tail =
      ViewModel.from_snapshot(%Snapshot{
        instance_id: "i",
        seq: 0,
        messages: [Message.user("two")],
        turn: nil,
        model: @model,
        queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
        persisting: true,
        usage: tot_u,
        context: tot_ctx
      })

    assert text(tail) == row(msgs)
    later = assistant(usage(input: 1, cost: 0.25, cost_kind: :list))

    assert text(fold(tail, [event(:message_end, %{message: later})])) ==
             text(live(msgs ++ [later], @model))

    empty = %Snapshot{
      instance_id: "i",
      seq: 0,
      messages: msgs,
      turn: nil,
      model: @model,
      queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
      persisting: true,
      usage: %Helyx.Session.Totals{},
      context: nil
    }

    assert text(ViewModel.from_snapshot(empty)) == "#{@model} · idle"
  end

  test "context % thresholds, byte estimation, model changes, compaction (#697), and nil context tokens" do
    at = fn tokens, window ->
      assistant(usage(input: 1, context_tokens: tokens, context_window: window))
    end

    percent = fn vm -> vm |> spans() |> List.last() |> then(&{&1.content, &1.style}) end

    # Color thresholds: dim <=70, yellow 71..90, red >90.
    for {tokens, color} <- [{70, nil}, {71, :yellow}, {90, :yellow}, {91, :red}] do
      {content, style} = percent.(live([at.(tokens, 100)], @model))
      assert {content, style.fg, :dim in style.modifiers} == {"#{tokens}%", color, color == nil}
    end

    # Byte-quarter estimate across tool results, UTF-8 user text, thinking, later tool calls, and reset on new usage.
    call = %Message.ToolCall{
      id: "c1",
      name: "read",
      arguments: %{"path" => String.duplicate("x", 400)}
    }

    calling =
      assistant(usage(input: 1, context_tokens: 50, context_window: 1_000), @model, [call])

    result = Message.tool_result(call, {:ok, String.duplicate("r", 400)})
    thinking = assistant(nil, @model, [%Message.Thinking{thinking: String.duplicate("t", 40)}])
    msgs = [calling, result, Message.user(String.duplicate("é", 100)), thinking]

    assert row(msgs) =~ ~r/ · 21%$/
    assert row(msgs ++ [assistant(nil, @model, [%{call | id: "c2"}])]) =~ ~r/ · 31%$/
    assert row(msgs ++ [at.(30, 1_000)]) =~ ~r/ · 3%$/

    # Model change hides % until new model reports usage (and on resume before first usage).
    old = assistant(usage(input: 1, context_tokens: 10, context_window: 100), "a/x")
    mc_vm = live([old], "a/x")
    assert text(mc_vm) == "a/x · idle · in 1 out 0 · cache 0% · $? · 10%"
    mc_vm = fold(mc_vm, [event(:model_change, %{model: "b/y"})])
    assert text(mc_vm) == "b/y · idle · in 1 out 0 · cache 0% · $?"

    assert text(
             fold(mc_vm, [
               event(:message_end, %{
                 message:
                   assistant(usage(input: 1, context_tokens: 20, context_window: 100), "b/y")
               })
             ])
           ) =~ ~r/ · \$\? · 20%$/

    assert text(snapshot([old], "b/y")) == "b/y · idle · in 1 out 0 · cache 0% · $?"

    # Compaction is an event, not a message, so live path updates estimate (#697/#712)
    # while a raw message snapshot keeps the last usage.
    base_row = "#{@model} · idle · in 1 out 0 · cache 0% · $?"

    compacted = fn vm, before, after_ ->
      fold(vm, [
        event(:compaction, %{trigger: :manual, tokens_before: before, tokens_after: after_})
      ])
    end

    c_vm = live([at.(92, 100)], @model)
    assert text(c_vm) == base_row <> " · 92%"
    c_vm = compacted.(c_vm, 92, 4)
    assert text(c_vm) == base_row <> " · 4%"
    assert text(snapshot([at.(92, 100)], @model)) == base_row <> " · 92%"
    c_vm = fold(c_vm, [event(:message_end, %{message: Message.user(String.duplicate("u", 40))})])
    assert text(c_vm) == base_row <> " · 14%"
    c_vm = compacted.(c_vm, 14, nil)
    assert text(c_vm) == base_row
    assert text(fold(c_vm, [event(:message_end, %{message: assistant(%Usage{})})])) == base_row

    assert text(fold(c_vm, [event(:message_end, %{message: at.(20, 100)})])) ==
             "#{@model} · idle · in 2 out 0 · cache 0% · $? · 20%"

    assert compacted.(view_model([], @model), 10, 4).context == nil

    # Usage with nil context_tokens keeps estimate and adds bytes; without prior estimate, stays nil.
    nil_ctx = assistant(%Usage{}, @model, [%Message.Text{text: String.duplicate("t", 40)}])
    assert row([at.(10, 100), nil_ctx]) == "#{@model} · idle · in 1 out 0 · cache 0% · $? · 20%"
    assert row([nil_ctx]) == "#{@model} · idle · $?"
  end

  test "capped token/cost/% column widths and terminal clipping at every width" do
    value = fn fields -> text(live([assistant(usage(fields))], @model)) end

    for {n, shown} <- [
          {999, "999"},
          {1_000, "1.0k"},
          {999_999, "999.9k"},
          {1_000_000, "1.0M"},
          {999_999_999, "999.9M"},
          {1_000_000_000, "1.0B"},
          {999_999_999_999, "999.9B"},
          {1_000_000_000_000, ">999B"},
          {1_000_000_000_000_000, ">999B"}
        ] do
      assert value.(input: n, output: n) =~ "in #{shown} out #{shown} ·"
      assert String.length(shown) <= 6
    end

    for {cost, shown} <- [
          {0, "$0.0000"},
          {0.0042, "$0.0042"},
          {0.0099, "$0.0099"},
          {0.00999, "$0.01"},
          {0.01, "$0.01"},
          {12.34, "$12.34"},
          {99_999.99, "$99999.99"},
          {99_999.996, ">$99999"},
          {100_000, ">$99999"},
          {1.0e12, ">$99999"}
        ] do
      assert value.(input: 1, cost: cost, cost_kind: :billed) =~ ~r/ · \Q#{shown}\E$/

      assert row([assistant(%Usage{}), assistant(usage(input: 1, cost: cost, cost_kind: :list))]) =~
               ~r/ · ≥\Q#{shown}\E list$/

      assert String.length("≥" <> shown) <= 10
    end

    for {tokens, shown} <- [{998, "998%"}, {999, "999%"}, {1_000, ">999%"}, {10 ** 15, ">999%"}] do
      assert value.(input: 1, context_tokens: tokens, context_window: 100) =~ ~r/ · #{shown}$/
    end

    over = live([assistant(usage(input: 1, context_tokens: 1_000, context_window: 100))], @model)

    assert List.last(spans(over)) |> then(&{&1.content, &1.style}) ==
             {">999%", %ExRatatui.Style{fg: :red}}

    capped = [
      assistant(%Usage{}),
      assistant(
        usage(
          input: 10 ** 15,
          output: 10 ** 15,
          cost: 1.0e12,
          cost_kind: :list,
          context_tokens: 10 ** 15,
          context_window: 1
        )
      )
    ]

    full_row = row(capped)
    assert full_row == "#{@model} · idle · in >999B out >999B · cache 0% · ≥>$99999 list · >999%"
    vm = live(capped, @model)

    for width <- 1..(String.length(full_row) + 2) do
      assert draw(vm, width) == full_row |> String.slice(0, width) |> String.trim_trailing()
    end
  end

  defp draw(vm, width) do
    terminal = ExRatatui.init_test_terminal(width, 2)
    widget = Footer.widget("~", vm, nil, nil, nil)
    :ok = ExRatatui.draw(terminal, [{widget, %Rect{x: 0, y: 0, width: width, height: 2}}])

    terminal
    |> ExRatatui.get_buffer_content()
    |> String.split("\n")
    |> Enum.at(1)
    |> String.trim_trailing()
  end
end
