defmodule Helyx.Compaction.SummaryTest do
  use ExUnit.Case, async: true

  alias Helyx.Compaction.Summary
  alias Helyx.{Context, Message, ModelRef}
  alias Helyx.Summary.Plan

  @model %ModelRef{provider: "x", model: "m"}
  @call %Message.ToolCall{id: "c", name: "bash", arguments: %{}}

  defmodule DropA1 do
    @moduledoc false
    @behaviour Helyx.ModelContext
    @impl true
    def build(ctx, _opts), do: %{ctx | messages: Enum.reject(ctx.messages, &(&1.id == "a1"))}
  end

  defp user(id, text), do: %{Message.user(text) | id: id}
  defp usage(t, w \\ 200_000), do: %Helyx.Usage{context_tokens: t, context_window: w}
  defp tool(id, text), do: %{Message.tool_result(@call, {:ok, text}) | id: id}
  defp words(tokens), do: String.duplicate("abcd", tokens)
  defp texts(%Context{messages: messages}), do: Enum.map(messages, &Message.text/1)

  defp asst(id, text, usage \\ nil, extra \\ []) do
    content = [%Message.Text{text: text} | extra]
    %Message{role: :assistant, id: id, content: content, model: "x/m", usage: usage}
  end

  defp sum(id), do: %Helyx.Summary{text: "old", first_kept_id: id, tokens_before: 1}

  defp compact(messages, trigger, opts \\ []) do
    opts = Keyword.merge([trigger: trigger, model: @model, instructions: ""], opts)
    ephemeral = Keyword.get(opts, :ephemeral, [])
    Summary.compact(%Context{system: ["sys"], ephemeral: ephemeral, messages: messages}, opts)
  end

  test "trigger gating handles nil, unknown window, and auto reserve threshold" do
    msgs = [user("u1", "one"), asst("a1", "two"), user("u2", "three")]
    assert compact(msgs, nil) == %Context{system: ["sys"], messages: msgs}

    assert %Context{system: ["sys"], ephemeral: ["live reminder"]} =
             compact(msgs, nil, summary: sum("a1"), ephemeral: ["live reminder"])

    assert [framed, "two", "three"] = texts(compact(msgs, nil, summary: sum("a1")))
    assert framed =~ "<summary>\nold\n</summary>"

    unknown = [user("u1", words(30_000)), asst("a1", "x"), user("u2", words(30_000))]
    assert %Context{} = compact(unknown, :auto)
    assert {:error, reason} = compact(unknown, :manual)
    assert reason =~ "no summary: the context window of the model is unknown"

    base = [user("u1", words(30_000)), asst("a1", "x", usage(100_000 - 16_384, 100_000))]
    with_u2 = &(base ++ [user("u2", &1)])
    assert %Context{} = compact(with_u2.("hi"), :auto)
    assert {:summarize, %Plan{tokens_before: 83_617}} = compact(with_u2.("abcd"), :auto)

    # New ephemeral content counts toward auto-compaction trigger after provider-reported usage.
    assert {:summarize, %Plan{tokens_before: tokens_with_eph}} =
             compact(with_u2.("hi"), :auto, ephemeral: [String.duplicate("e", 1_000)])

    assert tokens_with_eph > 83_616
    big = compact(with_u2.(words(30_000)), :auto)
    assert {:summarize, %Plan{first_kept_id: "u2", tokens_before: 113_616}} = big

    tiny = [user("u1", words(30_000)), asst("a1", "x", usage(10, 1_000)), user("u2", "hi")]
    assert {:summarize, %Plan{}} = compact(tiny, :auto)
  end

  test "estimate counts last usage plus trailing bytes and falls back to context size" do
    call = %Message.ToolCall{id: "c", name: "bash", arguments: %{"cmd" => words(1_000)}}

    msgs = [
      user("u1", words(30_000)),
      asst("a1", "x", usage(5_000)),
      asst("a2", "ok", usage(nil, nil), [call]),
      tool("t1", words(25_000))
    ]

    assert {:summarize, %Plan{tokens_before: tokens}} = compact(msgs, :manual)
    bytes = byte_size("ok") + byte_size("bash") + byte_size(JSON.encode!(call.arguments))
    assert tokens == 5_000 + div(bytes, 4) + 25_000

    early = [user("u1", words(30_000)), asst("a1", "x", usage(nil, 1_000)), user("u2", "y")]
    assert {:summarize, %Plan{tokens_before: 30_001}} = compact(early, :manual)
    assert {_totals, nil} = Helyx.Session.Totals.of(early)
  end

  test "cut keeps ~20,000 tokens at a user/assistant id and caps tool results to 2,000 bytes" do
    w10 = words(10_000)

    msgs = [
      user("u1", w10),
      asst("a1", w10, usage(1)),
      tool("t1", String.duplicate("z", 20_000)),
      tool("t2", words(15_000)),
      user("u2", "go on")
    ]

    assert {:summarize, %Plan{first_kept_id: "u2", context: ctx}} = compact(msgs, :manual)
    [prompt] = texts(ctx)
    assert prompt =~ "[User]: abcd"
    assert prompt =~ "[Assistant]: abcd"
    assert prompt =~ "[Tool result]: " <> String.duplicate("z", 2_000) <> "\n"
    refute prompt =~ String.duplicate("z", 2_001)
    assert prompt =~ "## Goal\n## Constraints and preferences\n"
    refute prompt =~ "previous-summary"

    w20 = words(20_000)
    added = [user("u1", w10), asst("a1", "x", usage(1)), Message.user(w20), user("u2", "go on")]
    assert {:summarize, %Plan{first_kept_id: "u2"}} = compact(added, :manual)
    small = [user("u1", "hi"), asst("a1", "ok", usage(1))]
    assert compact(small, :manual) == %Context{system: ["sys"], messages: small}
  end

  test "later summary preserves synthetic messages, updates summary, and scopes keep (#838)" do
    s = sum("u2")

    msgs = [
      user("u1", "early"),
      asst("a1", "early answer", usage(1)),
      Message.user("added"),
      user("u2", words(15_000)),
      asst("a2", words(10_000)),
      user("u3", words(15_000))
    ]

    nil_texts = texts(compact(msgs, nil, summary: s))
    assert [_framed, "added", "abcd" <> _, "abcd" <> _, "abcd" <> _] = nil_texts

    opts = [summary: s, instructions: "the plan"]
    assert {:summarize, %Plan{first_kept_id: "a2", context: ctx}} = compact(msgs, :manual, opts)
    [prompt] = texts(ctx)
    refute prompt =~ "early"
    refute prompt =~ "added"
    assert prompt =~ "<previous-summary>\nold\n</previous-summary>"
    assert prompt =~ "The user asks: the plan"

    old = [user("u1", words(30_000)), asst("a1", "x", usage(1))]
    kept = [user("u2", "two"), asst("a2", "x", usage(2)), user("u3", "three")]
    sent = compact(old ++ kept, nil, summary: s)
    assert compact(kept, :manual) == %Context{system: ["sys"], messages: kept}
    assert compact(old ++ kept, :manual, summary: s) == sent
    assert compact(old ++ kept, :auto, summary: s) == sent

    at_res = compact(old ++ kept ++ [user("u4", words(19_999))], :manual, summary: s)
    assert {:summarize, %Plan{first_kept_id: "u3", context: ctx2}} = at_res
    assert [prompt2] = texts(ctx2)
    assert prompt2 =~ "[User]: two"
    refute prompt2 =~ "abcd"

    under = old ++ kept ++ [user("u4", words(19_998))]
    assert compact(under, :manual, summary: s) == compact(under, nil, summary: s)
  end

  test "a first kept message removed by ModelContext trims no message" do
    msgs = [
      user("u1", words(15_000)),
      asst("a1", "early answer"),
      asst("a2", words(10_000), usage(1)),
      user("u3", words(15_000))
    ]

    opts = [summary: sum("a1"), model: @model, instructions: ""]
    prepare = &Helyx.Session.Stream.prepare(DropA1, Summary, %Context{messages: msgs}, &1)

    assert {:ok, ctx} = prepare.([trigger: nil] ++ opts)
    assert [framed, "abcd" <> _, "abcd" <> _, "abcd" <> _] = texts(ctx)
    assert framed =~ "<summary>\nold\n</summary>"

    manual = prepare.([trigger: :manual] ++ opts)
    assert {:summarize, %Plan{first_kept_id: "a2", context: sum_ctx}} = manual
    [prompt] = texts(sum_ctx)
    assert prompt =~ "[User]: abcd"
    assert prompt =~ "<previous-summary>\nold\n</previous-summary>"
  end
end
