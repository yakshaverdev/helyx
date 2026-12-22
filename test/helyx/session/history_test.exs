defmodule Helyx.Session.HistoryTest do
  # The cut of a tail snapshot and of a history page
  # (docs/features/session-snapshot.md, "Cut", #658).
  use ExUnit.Case, async: true

  alias Helyx.Message
  alias Helyx.Session.History

  @max_bytes 16 * 1024 * 1024

  defp user(id, text \\ "u"), do: %{Message.user(text) | id: id}

  defp assistant(id, calls),
    do: %Message{id: id, role: :assistant, content: Enum.map(calls, &call/1)}

  defp call(id), do: %Message.ToolCall{id: id, name: "read", arguments: %{}}

  defp result(id, call_id, text \\ "r"),
    do: %{Message.tool_result(call(call_id), {:ok, text}) | id: id}

  # u1 a1(c1, c2) r1 r2 u2 a2
  defp transcript do
    [user("u1"), assistant("a1", ["c1", "c2"]), result("r1", "c1"), result("r2", "c2")] ++
      [user("u2"), assistant("a2", [])]
  end

  defp tail(opts) do
    with {:ok, {tail, nil, false, true}} <- History.subscribe(opts), do: {:ok, tail}
  end

  # A user message of `size` bytes by `:erlang.external_size/1`; the size
  # grows by one with each byte of its text, also at these sizes.
  defp sized(id, size) do
    base = :erlang.external_size(user(id, ""))
    message = user(id, :binary.copy("x", size - base))
    assert :erlang.external_size(message) == size
    message
  end

  defp assert_each(cases, fun) do
    for {input, expected} <- cases do
      actual = fun.(input)
      assert actual == expected, "#{inspect(input)}: got #{inspect(actual)}"
    end
  end

  test "tail and limit options accept none or one count from 1 to 1,000" do
    assert tail([]) == {:ok, nil}
    assert History.limit([]) == {:ok, 200}

    for {check, key} <- [{&tail/1, :tail}, {&History.limit/1, :limit}] do
      valid = for n <- [1, 999, 1_000], do: {[{key, n}], {:ok, n}}

      invalid =
        [[{key, 0}], [{key, 1_001}], [{key, 1.0}], [{key, "5"}], [{key, nil}]] ++
          [[{key, 5}, {key, 5}], [{key, 5}, other: 1], [other: 1], %{key => 5}]

      assert_each(valid ++ Enum.map(invalid, &{&1, {:error, :invalid_limit}}), check)
    end
  end

  test "subscribe options validate after, tail, answers, and attends" do
    valid = [
      {[after: {"i", 0}], {:ok, {nil, {"i", 0}, false, true}}},
      {[tail: 5, after: {"i", 7}], {:ok, {5, {"i", 7}, false, true}}},
      {[after: {"i", 7}, tail: 5], {:ok, {5, {"i", 7}, false, true}}},
      {[answers: true, tail: 5], {:ok, {5, nil, true, true}}},
      {[answers: false], {:ok, {nil, nil, false, true}}},
      {[attends: false], {:ok, {nil, nil, false, false}}},
      {[attends: true, tail: 5], {:ok, {5, nil, false, true}}},
      {[tail: 5, after: {"i", 7}, answers: true, attends: false],
       {:ok, {5, {"i", 7}, true, false}}}
    ]

    bad_limits =
      [[answers: nil], [answers: "true"], [answers: true, answers: true]] ++
        [[attends: nil], [attends: "false"], [attends: false, attends: false]] ++
        [[tail: 0, after: {"i", 1}], [{:tail, 5} | :bad], [{:after, {"i", 1}} | :bad]]

    bad_afters =
      for(v <- [{"i", -1}, {"i", 1.0}, {:i, 1}, {"i"}, "i", nil], do: [after: v]) ++
        [[after: {"i", 1}, after: {"i", 1}]]

    assert_each(
      valid ++
        Enum.map(bad_limits, &{&1, {:error, :invalid_limit}}) ++
        Enum.map(bad_afters, &{&1, {:error, :invalid_after}}),
      &History.subscribe/1
    )
  end

  test "cut/2 takes newest messages, skips leading tool results, and keeps whole groups" do
    t = transcript()
    group = [assistant("a1", ["c1", "c2"]), result("r1", "c1"), result("r2", "c2")]

    # Four would start at r1, three at r2: both move to u2, counting dropped results in older.
    assert_each(
      [
        {{[], 200}, %{messages: [], older: 0}},
        {{t, 6}, %{messages: t, older: 0}},
        {{t, 1_000}, %{messages: t, older: 0}},
        {{t, 2}, %{messages: Enum.take(t, -2), older: 4}},
        {{t, 1}, %{messages: Enum.take(t, -1), older: 5}},
        {{t, 4}, %{messages: Enum.take(t, -2), older: 4}},
        {{t, 3}, %{messages: Enum.take(t, -2), older: 4}},
        {{t, 5}, %{messages: tl(t), older: 1}},
        {{[user("u1") | group], 1}, %{messages: group, older: 1}},
        {{[user("u1") | group], 2}, %{messages: group, older: 1}},
        {{group, 1}, %{messages: group, older: 0}}
      ],
      fn {messages, count} -> History.cut(messages, count) end
    )
  end

  test "cut/2 enforces the 16 MiB cap while keeping single messages and newest groups whole" do
    half = div(@max_bytes, 2)
    n_half = sized("n", half)
    o_half = sized("o", half)
    o_under = sized("o", half - 1)
    o_over = sized("o", half + 1)
    assert History.cut([o_half, n_half], 10) == %{messages: [o_half, n_half], older: 0}
    assert History.cut([o_under, n_half], 10) == %{messages: [o_under, n_half], older: 0}
    assert History.cut([o_over, n_half], 10) == %{messages: [n_half], older: 1}

    big = sized("n", @max_bytes + 1)
    exact = sized("n", @max_bytes)
    assert History.cut([user("o"), big], 10) == %{messages: [big], older: 1}
    assert History.cut([exact], 10) == %{messages: [exact], older: 0}

    results = for n <- 1..3, do: result("r#{n}", "c#{n}", :binary.copy("é", div(@max_bytes, 4)))
    group = [assistant("a", ["c1", "c2", "c3"]) | results]
    assert History.cut([user("u") | group], 1_000) == %{messages: group, older: 1}
  end

  test "page/3 paginates backwards with group cuts, unfolds cleanly, and rejects unknown" do
    t = transcript()

    # Two before u2 start at r2: the cut gives the group of a1.
    assert_each(
      [
        {{"a2", 1}, {:ok, %{messages: [user("u2")], older: 4, next: "u2"}}},
        {{"u2", 2}, {:ok, %{messages: Enum.slice(t, 1, 3), older: 1, next: "a1"}}},
        {{"a1", 200}, {:ok, %{messages: [user("u1")], older: 0, next: nil}}},
        {{"u1", 200}, {:ok, %{messages: [], older: 0, next: nil}}},
        {{"nope", 10}, {:error, :unknown_message}}
      ],
      fn {before, limit} -> History.page(t, before, limit) end
    )

    assert History.page([], "u1", 10) == {:error, :unknown_message}

    %{messages: [first | _] = tail} = History.cut(t, 1)

    pages =
      Stream.unfold(first.id, fn
        nil -> nil
        before -> with {:ok, page} <- History.page(t, before, 1), do: {page, page.next}
      end)

    assert Enum.flat_map(Enum.reverse(Enum.to_list(pages)), & &1.messages) ++ tail == t
  end
end
