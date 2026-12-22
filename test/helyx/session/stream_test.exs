defmodule Helyx.Session.StreamTest do
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.Session.Stream, as: SessionStream
  alias Helyx.Usage

  defp bad(event), do: {:bad, {:error, {:bad_stream_event, event}}}

  defp assert_check(event, expected) do
    actual = SessionStream.check(event)
    assert actual == expected, "#{inspect(event)}: #{inspect(actual)}"
  end

  defp assert_send(event), do: assert_check(event, {:send, event, nil})
  defp assert_bad(event), do: assert_check(event, bad(event))

  # The struct bound of `Helyx.Usage` (`docs/features/usage-and-limits.md`,
  # "Value bounds"): at the bound, one under, and one over.
  @good_usages [
    nil,
    %Usage{},
    %Usage{input: 10 ** 15, output: 10 ** 15 - 1, cache_read: 10 ** 15},
    %Usage{cache_write: 10 ** 15, context_tokens: 10 ** 15},
    %Usage{cost: 10 ** 12, cost_kind: :list, context_window: 1},
    %Usage{cost: 10 ** 12 - 0.5, cost_kind: :billed, context_window: 10 ** 9}
  ]

  test "tool calls/requests redact raw args (#636), reject empty ids, cap ints, count JSON" do
    # Non-map args are malformed (raw text redacted to %{}, #636); empty ids can never match.
    raw_call = %ToolCall{id: "c1", name: "read", arguments: ~s({"path": )}
    empty_call = %ToolCall{id: "", name: "read", arguments: %{}}

    for {input, expected} <- [
          {{:tool_call, raw_call}, {:tool_call, %{raw_call | arguments: %{}}}},
          {{:tool_request, "c1", "read", "[1]"}, {:tool_request, "c1", "read", %{}}},
          {{:tool_request, "c1", "read", [1]}, {:tool_request, "c1", "read", [1]}},
          {{:tool_request, "", "read", "secret"}, {:tool_request, "", "read", %{}}},
          {{:tool_call, empty_call}, {:tool_call, empty_call}},
          {{:tool_request, "", "read", %{}}, {:tool_request, "", "read", %{}}}
        ],
        do: assert_check(input, bad(expected))

    big_call = %ToolCall{id: "c1", name: "upcase", arguments: %{"n" => [%{"deep" => 10 ** 200}]}}

    assert {:send, {:tool_call, %{arguments: call_args}, _},
            "an integer in the arguments has more than 100 digits"} =
             SessionStream.check({:tool_call, big_call})

    assert call_args == %{}

    assert {:send, {:tool_request, %{id: "c1", name: "upcase", arguments: req_args}, _},
            "an integer" <> _} =
             SessionStream.check({:tool_request, "c1", "upcase", %{"n" => 10 ** 100}})

    assert req_args == %{}

    at_limit = %{big_call | arguments: %{"n" => 10 ** 100 - 1}}
    assert {:send, {:tool_call, ^at_limit, _}, nil} = SessionStream.check({:tool_call, at_limit})

    # Open message bound counts JSON bytes, not characters: `["c1","é",{}]` is 14 bytes.
    utf8_call = %ToolCall{id: "c1", name: "é", arguments: %{}}
    assert_check({:tool_call, utf8_call}, {:send, {:tool_call, utf8_call, 14}, nil})
  end

  test "usage struct bounds, extra done key stripping, and cut-turn stop reason rejection" do
    for usage <- @good_usages do
      done = %{stop_reason: :end_turn, usage: usage}
      assert_check({:done, Map.put(done, :x, 1)}, {:terminal, {:done, done}})
      assert_send({:message_end, :end_turn, usage})
    end

    token_over =
      Enum.map(
        [:input, :output, :cache_read, :cache_write, :context_tokens],
        &struct!(Usage, [{&1, 10 ** 15 + 1}])
      )

    bad_usages = [
      %{input: 1, output: 3},
      %{},
      %Usage{input: 10 ** 100},
      %Usage{cost: 10 ** 12 + 0.5, cost_kind: :list},
      %Usage{cost: 1, cost_kind: nil},
      %Usage{context_window: 0},
      %Usage{context_window: 10 ** 9 + 1},
      %Date{year: 1, month: 1, day: 1}
    ]

    for usage <- bad_usages ++ token_over do
      assert_bad({:done, %{stop_reason: :end_turn, usage: usage}})
      assert_bad({:message_end, :end_turn, usage})
    end

    for stop <- [:aborted, :error] do
      assert_bad({:done, %{stop_reason: stop, usage: nil}})
      assert_bad({:message_end, stop, nil})
    end
  end

  test "approvals, resume_id, user_message, invalid-UTF-8 tool_result cut, error passthrough" do
    id256 = String.duplicate("é", 128)
    valid = [{:approval, "0", "i1"}, {:approval, id256, "i1"}, {:resume_id, "a", 0}]
    for ev <- [{:user_message, "s1"} | valid], do: assert_send(ev)
    for id <- ["", id256 <> "x", <<0xFF>>, 0, nil], do: assert_bad({:approval, id, "i1"})

    for ev <- [{:approval, "0", 1}, {:user_message, :s1}, {:user_message, "s1", "more"}],
        do: assert_bad(ev)

    # The repair makes each invalid byte a 3-byte U+FFFD: 196,608 bytes.
    raw = {:tool_result, "c1", {:ok, :binary.copy(<<255>>, 65_536)}}
    assert {:send, {:tool_result, "c1", {:ok, text}}, nil} = SessionStream.check(raw)
    assert byte_size(text) <= 65_536
    assert [notice, head, "[… cut …]", tail] = String.split(text, "\n")
    assert notice =~ ~r/^\[cut to \d+ of 196608 bytes, start and end kept\]$/
    assert Enum.all?([head, tail], &(&1 =~ ~r/^\x{FFFD}+$/u))

    # `Helyx.Reason` caps the integers when it makes the text and the log line.
    reason = {:oops, 10 ** 100, 1}
    assert_check({:error, reason}, {:terminal, {:error, reason}})
  end
end
