defmodule Helyx.Provider.OpenAI.EventsTest do
  # The SSE parser on its own: chunks in, provider stream events out. The
  # tests through Req and the API key are in `Helyx.Provider.OpenAITest`.
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.ModelInfo
  alias Helyx.Provider.OpenAI.Events
  alias Helyx.Usage

  @max_line_bytes 1_048_576
  @max_tool_call_bytes 10_485_760
  @end_done {:done, %{stop_reason: :end_turn, usage: %Usage{}}}
  @tool_done {:done, %{stop_reason: :tool_use, usage: %Usage{}}}

  defp parse(chunks, info \\ %ModelInfo{}), do: chunks |> Events.events(info) |> Enum.to_list()
  defp parse_sse(chunks, info \\ %ModelInfo{}), do: parse([sse(chunks)], info)
  defp tool_sse(deltas), do: parse_sse(deltas ++ [delta(%{}, "tool_calls"), "[DONE]"])

  defp sse(chunks) do
    Enum.map_join(chunks, &"data: #{if is_binary(&1), do: &1, else: JSON.encode!(&1)}\n\n")
  end

  defp delta(delta, finish \\ nil), do: %{choices: [%{delta: delta, finish_reason: finish}]}
  defp tc(i, fun), do: delta(%{tool_calls: [%{index: i, function: fun}]})
  defp tc(i, id, fun), do: delta(%{tool_calls: [%{index: i, id: id, function: fun}]})

  defp usage_events(usage, info \\ %ModelInfo{}) do
    parse_sse([delta(%{}, "stop"), %{choices: [], usage: usage}, "[DONE]"], info)
  end

  # A full SSE line, `data: ` prefix included, of exactly `bytes` bytes,
  # the content ending in `tail`.
  defp content_line_of(bytes, tail) do
    prefix = ~s(data: {"choices":[{"delta":{"content":")
    suffix = ~s("}}]})
    pad = String.duplicate("a", bytes - byte_size(prefix) - byte_size(suffix) - byte_size(tail))
    prefix <> pad <> tail <> suffix
  end

  defp binary_chunks(bin, size) when byte_size(bin) <= size, do: [bin]

  defp binary_chunks(bin, size) do
    <<head::binary-size(^size), rest::binary>> = bin
    [head | binary_chunks(rest, size)]
  end

  # One tool call whose id, name, and arguments total exactly `bytes`, the
  # arguments ending in `tail`. The tail stays inside the last fragment, so
  # every fragment is valid UTF-8 and survives the JSON encode in `sse/1`.
  defp call_deltas(bytes, tail) do
    json_bytes = bytes - byte_size("c1") - byte_size("bash")
    pad = String.duplicate("a", json_bytes - byte_size(~s({"a":""})) - byte_size(tail))
    json = ~s({"a":"#{pad}#{tail}"})
    first = tc(0, "c1", %{name: "bash", arguments: ""})
    fragments = for frag <- binary_chunks(json, 500_000), do: tc(0, %{arguments: frag})
    [first | fragments] ++ [delta(%{}, "tool_calls"), "[DONE]"]
  end

  test "in-stream error object emits api_error while null error is ignored" do
    assert parse_sse([%{error: %{message: "overloaded"}}]) ==
             [{:error, {:api_error, %{"message" => "overloaded"}}}]

    assert parse_sse([%{error: nil, choices: [%{delta: %{content: "Hi"}}]}]) ==
             [{:text_delta, "Hi"}]
  end

  test "assembles separate tool call indexes and merges late or repeated ids" do
    assert tool_sse([
             tc(0, "c1", %{name: "read", arguments: "{"}),
             tc(1, "c2", %{name: "bash", arguments: "{"}),
             tc(0, %{arguments: ~s("a": 1})}),
             tc(1, %{arguments: ~s("b": 2})})
           ]) == [
             {:tool_call, %ToolCall{id: "c1", name: "read", arguments: %{"a" => 1}}},
             {:tool_call, %ToolCall{id: "c2", name: "bash", arguments: %{"b" => 2}}},
             @tool_done
           ]

    assert tool_sse([
             tc(0, %{name: "bash", arguments: "{"}),
             tc(0, "c1", %{arguments: ~s("a":)}),
             tc(0, "c1", %{arguments: "1}"})
           ]) == [
             {:tool_call, %ToolCall{id: "c1", name: "bash", arguments: %{"a" => 1}}},
             @tool_done
           ]
  end

  test "invalid or non-object tool call JSON passes through as raw text" do
    assert tool_sse([
             delta(%{content: "Hi"}),
             tc(0, "c1", %{name: "read", arguments: ~s({"a": 1})}),
             tc(1, "c2", %{name: "bash", arguments: ~s({"b": )})
           ]) == [
             {:text_delta, "Hi"},
             {:tool_call, %ToolCall{id: "c1", name: "read", arguments: %{"a" => 1}}},
             {:tool_call, %ToolCall{id: "c2", name: "bash", arguments: ~s({"b": )}},
             @tool_done
           ]

    assert [{:tool_call, %ToolCall{id: "c1", arguments: "[1]"}}, @tool_done] =
             tool_sse([tc(0, "c1", %{name: "read", arguments: "[1]"})])

    # Core rejects the empty id (`Helyx.Session.Stream`), so the turn fails.
    json = ~s({"secret": ) <> String.duplicate("x", 1_000)

    assert tool_sse([delta(%{content: "Hi"}), tc(0, %{name: "bash", arguments: json})]) == [
             {:text_delta, "Hi"},
             {:tool_call, %ToolCall{id: "", name: "bash", arguments: json}},
             @tool_done
           ]
  end

  # The transport hands the parser arbitrary chunks. Req's test adapter sends
  # one chunk per response, so the reassembly cases run on events/2 directly.
  test "reassembles split chunks, skips blank data, and maps finish reasons" do
    split = [
      "data: {\"choices\":[{\"delta\":{\"con",
      "tent\":\"Hi\"}}]}\n\ndata:\n\ndata: {\"choices\":[{\"delta\":{},",
      "\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
    ]

    assert parse(split) == [{:text_delta, "Hi"}, @end_done]

    # The wire values: docs/research/stop-reasons.md.
    for {finish, stop} <- [{"length", :max_tokens}, {"content_filter", :refused}] do
      got = parse_sse([delta(%{content: "Hi"}), delta(%{}, finish), "[DONE]"])
      assert got == [{:text_delta, "Hi"}, {:done, %{stop_reason: stop, usage: %Usage{}}}], finish
    end
  end

  test "rejects malformed JSON, bad chunk shapes, non-integer indexes, and halts mid-stream" do
    bad_chunks = [
      "{oops",
      ~s({"choices":[{"delta":"oops"}]}),
      ~s({"choices":{"a":1}}),
      ~s({"choices":[42]}),
      ~s([1,2]),
      ~s({"choices":[{"delta":{"tool_calls":"x"}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"function":"x"}]}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"function":{"arguments":{}}}]}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"id":42}]}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"function":{"name":42}}]}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"index":[1]}]}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"index":-1}]}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"index":10001}]}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"index":1.0}]}}]}),
      ~s({"choices":[{"delta":false}]}),
      ~s({"choices":[{"delta":{},"finish_reason":5}]}),
      ~s({"choices":[{"delta":{},"finish_reason":false}]}),
      ~s({"choices":[],"usage":false}),
      ~s({"choices":[],"usage":{"prompt_tokens":"9"}}),
      ~s({"choices":[],"usage":{"prompt_tokens":1000000001,"completion_tokens":1}}),
      ~s({"choices":[],"usage":{"prompt_tokens":1,"completion_tokens":1000000001}}),
      ~s({"choices":[],"usage":{"prompt_tokens":-1,"completion_tokens":1}}),
      ~s({"choices":[],"usage":{"prompt_tokens":5,"prompt_tokens_details":{"cached_tokens":6}}}),
      ~s({"choices":[],"usage":{"prompt_tokens":5,"prompt_tokens_details":7}}),
      ~s({"choices":[{"delta":{"tool_calls":false}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"index":0,"function":false}]}}]}),
      ~s({"choices":[{"delta":{"tool_calls":[{"id":"c1","function":{"name":"bash"}}]}}]})
    ]

    for chunk <- bad_chunks do
      assert parse_sse([chunk]) == [{:error, {:bad_chunk, chunk}}], chunk
    end

    # The OpenAI streaming format gives every call delta an integer index. Any
    # other index, or none, fails the shape check, and the stream ends with no
    # tool call.
    for index <- [~s("0"), "null"] do
      bad =
        ~s({"choices":[{"delta":{"tool_calls":[{"index":#{index},"id":"c2","function":{"arguments":"}"}}]}}]})

      got = tool_sse([tc(0, "c1", %{name: "bash", arguments: "{"}), bad])
      assert got == [{:error, {:bad_chunk, bad}}], index
    end

    # The [DONE] arrives in a later chunk so the test covers both halts: the
    # line one inside the bad chunk and the chunk one that cancels the request.
    mid_stream = [
      sse([
        delta(%{content: "Hi"}),
        tc(0, "c1", %{name: "bash", arguments: "{"}),
        ~s({"choices":[42]}),
        delta(%{}, "stop")
      ]),
      sse(["[DONE]"])
    ]

    assert parse(mid_stream) == [
             {:text_delta, "Hi"},
             {:error, {:bad_chunk, ~s({"choices":[42]})}}
           ]
  end

  # `docs/features/usage-and-limits.md`, "Per provider": the usage chunk of
  # one model call.
  test "maps usage counts, pricing, unpriced or missing counts, and the 10^9 wire bound" do
    usage = %{
      prompt_tokens: 120,
      completion_tokens: 30,
      prompt_tokens_details: %{cached_tokens: 100}
    }

    mapped = %Usage{input: 20, output: 30, cache_read: 100, context_tokens: 150}

    assert [{:text_delta, "Hi"}, {:done, %{stop_reason: :end_turn, usage: ^mapped}}] =
             parse_sse([delta(%{content: "Hi"}, "stop"), %{choices: [], usage: usage}, "[DONE]"])

    info = %ModelInfo{
      context_window: 200_000,
      prices: %{input: 2.0, output: 10.0, cache_read: 0.5}
    }

    assert [{:done, %{usage: %Usage{context_window: 200_000, cost_kind: :list} = priced}}] =
             usage_events(usage, info)

    assert_in_delta priced.cost, (20 * 2.0 + 30 * 10.0 + 100 * 0.5) / 1_000_000, 1.0e-12

    assert [{:done, %{usage: %Usage{context_window: nil, cost: nil, cost_kind: nil}}}] =
             usage_events(usage)

    # A stream with no usage chunk gives the unknown usage, prices or not.
    assert parse_sse([delta(%{}, "stop"), "[DONE]"], info) == [@end_done]

    for u <- [
          %{},
          %{completion_tokens: 30},
          %{prompt_tokens: 120},
          %{prompt_tokens: 120, completion_tokens: nil},
          %{prompt_tokens: nil, completion_tokens: 30}
        ] do
      got = usage_events(u, info)
      assert match?([{:done, %{usage: %Usage{cost: nil, cost_kind: nil}}}], got), inspect(u)
    end

    assert [{:done, %{usage: %Usage{input: 1_000_000_000, output: 1_000_000_000}}}] =
             usage_events(%{prompt_tokens: 10 ** 9, completion_tokens: 10 ** 9})
  end

  # Limits on network input. At the limit passes; one over ends the stream
  # with one error event.
  test "enforces the SSE line byte limit across ASCII, multibyte, and unterminated lines" do
    err = [{:error, {:line_over_limit, @max_line_bytes}}]

    for tail <- ["", "😀"] do
      at = [content_line_of(@max_line_bytes, tail) <> "\n\ndata: [DONE]\n\n"]
      assert match?([{:text_delta, _}], parse(at)), "at limit tail=#{inspect(tail)}"
    end

    assert parse([content_line_of(@max_line_bytes + 1, "") <> "\n\n", sse(["[DONE]"])]) == err
    assert parse([content_line_of(@max_line_bytes + 1, "😀") <> "\n\ndata: [DONE]\n\n"]) == err

    half = String.duplicate("a", div(@max_line_bytes, 2) + 1)
    assert parse(["data: " <> half, half, half]) == err
  end

  test "enforces the tool call byte limit across ASCII, multibyte, and ids/names" do
    err = [{:error, {:tool_call_bytes_over_limit, @max_tool_call_bytes}}]

    for tail <- ["", "😀"] do
      label = "tail=#{inspect(tail)}"
      [{:tool_call, call}, {:done, _}] = parse_sse(call_deltas(@max_tool_call_bytes, tail))
      assert match?(%ToolCall{id: "c1", name: "bash", arguments: %{"a" => _}}, call), label
      assert parse_sse(call_deltas(@max_tool_call_bytes + 1, tail)) == err, label
    end

    name = String.duplicate("n", 900_000)
    deltas = for i <- 0..12, do: tc(i, "c#{i}", %{name: name, arguments: ""})
    assert parse_sse(deltas ++ ["[DONE]"]) == err
  end
end
