defmodule Helyx.UsageTest do
  use ExUnit.Case, async: true

  alias Helyx.Message
  alias Helyx.Session.Stream, as: SessionStream
  alias Helyx.Store.Codec
  alias Helyx.Usage

  @max_tokens 10 ** 15
  @max_cost 10 ** 12

  # The usage passes the check of a stream event and comes back unchanged
  # from a round trip of the session file.
  defp passes_check!(usage) do
    done = %{stop_reason: :end_turn, usage: usage}
    assert {:terminal, {:done, ^done}} = SessionStream.check({:done, done})

    message = %Message{role: :assistant, id: "m1", content: [], usage: usage}
    entry = message |> Codec.encode() |> JSON.encode!() |> JSON.decode!()
    assert Codec.decode(entry).usage == usage
    usage
  end

  test "add/2 sums tokens, takes later context, merges costs, and saturates safely" do
    list = %Usage{cost: 1, cost_kind: :list}
    billed = %Usage{cost: 0.5, cost_kind: :billed}
    known = %Usage{input: 5, cost: 2.5, cost_kind: :list}
    unknown = %Usage{input: 7}
    at_cap = %{list | output: @max_tokens - 1}
    over_cap = %{list | output: @max_tokens}
    one = %{list | output: 1}
    capped = %Usage{output: @max_tokens}
    half_cost = %Usage{cost: @max_cost / 2, cost_kind: :billed}
    max_cost = %Usage{cost: @max_cost, cost_kind: :list}

    a = %Usage{input: 1, output: 2, cache_read: 3, cache_write: 4, context_tokens: 9}
    b = %Usage{input: 10, output: 20, cache_read: 30, cache_write: 40, context_window: 100}
    sum = %Usage{input: 11, output: 22, cache_read: 33, cache_write: 44, context_window: 100}

    for {label, left, right, expected} <- [
          {"tokens and later context", a, b, sum},
          {"list + billed", list, billed, %Usage{cost: 1.5, cost_kind: :list}},
          {"billed + list", billed, list, %Usage{cost: 1.5, cost_kind: :list}},
          {"billed + billed", billed, billed, %Usage{cost: 1.0, cost_kind: :billed}},
          {"known + unknown", known, unknown, %Usage{input: 12}},
          {"unknown + known", unknown, known, %Usage{input: 12}},
          {"tokens at cap", at_cap, one, %{capped | cost: 2, cost_kind: :list}},
          {"tokens over cap", over_cap, one, capped},
          {"cost at cap", half_cost, half_cost, %Usage{cost: 1.0e12, cost_kind: :billed}},
          {"cost over cap", max_cost, max_cost, %Usage{}}
        ] do
      assert passes_check!(Usage.add(left, right)) == expected, label
    end
  end

  test "valid?/1 enforces token, cost, window, and struct shape bounds" do
    token_bounds = [
      {0, true},
      {@max_tokens, true},
      {@max_tokens + 1, false},
      {-1, false},
      {1.0, false}
    ]

    for field <- [:input, :output, :cache_read, :cache_write, :context_tokens],
        {val, ok?} <- token_bounds do
      assert Usage.valid?(struct(Usage, [{field, val}])) == ok?, "#{field}=#{inspect(val)}"
    end

    for {label, usage, ok?} <- [
          {"cost at max", %Usage{cost: @max_cost, cost_kind: :list}, true},
          {"cost billed", %Usage{cost: @max_cost - 0.01, cost_kind: :billed}, true},
          {"cost zero", %Usage{cost: 0, cost_kind: :list}, true},
          {"cost over max", %Usage{cost: @max_cost + 0.01, cost_kind: :list}, false},
          {"cost negative", %Usage{cost: -0.01, cost_kind: :list}, false},
          {"cost without kind", %Usage{cost: 1, cost_kind: nil}, false},
          {"kind without cost", %Usage{cost: nil, cost_kind: :list}, false},
          {"unknown kind", %Usage{cost: 1, cost_kind: :other}, false},
          {"string cost", %Usage{cost: "1", cost_kind: :list}, false},
          {"window min", %Usage{context_window: 1}, true},
          {"window max", %Usage{context_window: 10 ** 9}, true},
          {"window zero", %Usage{context_window: 0}, false},
          {"window over max", %Usage{context_window: 10 ** 9 + 1}, false},
          {"nil token field", %Usage{input: nil}, false},
          {"bare map", %{input: 1}, false},
          {"extra key", Map.put(%Usage{}, :extra, 1), false},
          {"missing key", Map.delete(%Usage{}, :cost), false},
          {"nil", nil, false}
        ] do
      assert Usage.valid?(usage) == ok?, label
    end
  end
end
