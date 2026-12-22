defmodule Helyx.Session.ToolQueueTest do
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.Session.ToolQueue

  @max 8 * 1_048_576

  defp call(id), do: %ToolCall{id: id, name: "t", arguments: %{}}

  defp req!(tools, id, opts \\ []) do
    bytes = Keyword.get(opts, :bytes, 10)
    conc? = Keyword.get(opts, :concurrent?, false)
    {:ok, step} = ToolQueue.request(tools, call(id), bytes, opts[:rejection], conc?)
    step
  end

  defp enqueue(ids, opts \\ []) do
    {tools, req_opts} = Keyword.pop(opts, :into, %ToolQueue{})
    Enum.reduce(ids, tools, &elem(req!(&2, &1, req_opts), 0))
  end

  defp res(tools, id, reply \\ {:ok, "x"}), do: ToolQueue.result(tools, id, reply)
  defp ids(effects), do: for({:run, %ToolCall{id: id}} <- effects, do: id)
  defp waiting(tools), do: Enum.map(tools.waiting, &elem(&1, 0).id)

  defp assert_too_large(effects, id) do
    assert match?([{:result, ^id, {:error, "Helyx tool calls too large" <> _}}], effects),
           "#{id}: #{inspect(effects)}"
  end

  test "serial/concurrent scheduling, head-of-line barrier, 8-concurrency cap, and drain" do
    assert {tools, [{:run, %ToolCall{id: "c1"}}]} = req!(%ToolQueue{}, "c1")
    assert {tools, []} = req!(tools, "c2")
    assert {tools, []} = req!(tools, "c3", concurrent?: true)
    assert {Map.keys(tools.running), waiting(tools)} == {["c1"], ["c2", "c3"]}

    assert {s, [{:result, "c1", {:ok, "a"}}, {:run, %ToolCall{id: "c2"}}]} =
             res(enqueue(["c1", "c2"]), "c1", {:ok, "a"})

    assert {empty, [{:result, "c2", {:error, "e"}}]} = res(s, "c2", {:error, "e"})
    assert {empty.running, empty.waiting} == {%{}, []}

    # Head-of-line serial barrier: serial starts only after all running concurrent calls finish.
    barrier = enqueue(["a1", "a2"], concurrent?: true)
    assert Enum.sort(Map.keys(barrier.running)) == ["a1", "a2"]
    {barrier, []} = req!(barrier, "s")
    assert {barrier, []} = req!(barrier, "a3", concurrent?: true)
    assert waiting(barrier) == ["s", "a3"]
    {barrier, []} = req!(barrier, "a4", concurrent?: true)
    assert {barrier, [{:result, "a2", {:ok, "b"}}]} = res(barrier, "a2", {:ok, "b"})
    assert {barrier, [{:result, "a1", _} | runs]} = res(barrier, "a1", {:ok, "a"})
    assert ids(runs) == ["s"]
    assert {_, [{:result, "s", _} | runs]} = res(barrier, "s", {:ok, "s"})
    # The concurrent calls after it start together.
    assert ids(runs) == ["a3", "a4"]

    # At most 8 concurrent calls run; finishing one starts the first waiting call in order.
    capped = enqueue(for(i <- 1..8, do: "a#{i}"), concurrent?: true)
    assert map_size(capped.running) == 8
    assert {capped, []} = req!(capped, "a9", concurrent?: true)
    assert waiting(capped) == ["a9"]
    {capped, []} = req!(capped, "a10", concurrent?: true)
    assert {capped, [{:result, "a3", _} | runs]} = res(capped, "a3")
    assert {ids(runs), waiting(capped)} == {["a9"], ["a10"]}
  end

  test "queue caps (8 running + 16 waiting), rejections, and duplicate open ids" do
    full = enqueue(for(i <- 1..24, do: "c#{i}"), concurrent?: true)
    assert {map_size(full.running), length(full.waiting)} == {8, 16}

    assert {^full, [{:result, "c25", {:error, "too many Helyx tool calls: 8 run and 16 wait"}}]} =
             req!(full, "c25", concurrent?: true)

    serial = enqueue(for(i <- 1..17, do: "c#{i}"))
    assert length(serial.waiting) == 16
    assert {^serial, [{:result, "c18", {:error, "too many" <> _}}]} = req!(serial, "c18")

    assert {rejected, [{:result, "c1", {:error, "tool call not run: bad"}}]} =
             req!(%ToolQueue{}, "c1", rejection: "bad")

    assert rejected.running == %{}

    open = enqueue(["c1", "c2"])
    assert ToolQueue.request(open, call("c1"), 10, nil, false) == :open
    assert ToolQueue.request(open, call("c2"), 10, "bad", true) == :open
    {done, _} = res(enqueue(["c1"]), "c1", {:ok, "a"})
    assert {_, [{:run, %ToolCall{id: "c1"}}]} = req!(done, "c1")
  end

  test "byte cap across single, running, and waiting calls, freed on result" do
    {empty, fx} = req!(%ToolQueue{}, "c1", bytes: @max + 1)
    assert empty.running == %{}
    assert_too_large(fx, "c1")
    assert {_, [{:run, _}]} = req!(%ToolQueue{}, "c1", bytes: @max)

    {tools, _} = req!(%ToolQueue{}, "c1", bytes: div(@max, 2))
    {tools, []} = req!(tools, "c2", bytes: div(@max, 4))
    assert {^tools, fx} = req!(tools, "c3", bytes: div(@max, 4) + 1)
    assert_too_large(fx, "c3")
    assert {tools, []} = req!(tools, "c4", bytes: div(@max, 4))
    assert waiting(tools) == ["c2", "c4"]

    {conc, _} = req!(%ToolQueue{}, "a1", bytes: div(@max, 2), concurrent?: true)
    {conc, [{:run, _}]} = req!(conc, "a2", bytes: div(@max, 2), concurrent?: true)
    assert_too_large(elem(req!(conc, "a3", bytes: 1, concurrent?: true), 1), "a3")

    # Bytes of a call leave the sum at its result, letting c2 run and c3 fit.
    {freed, _} = req!(%ToolQueue{}, "c1", bytes: @max - 1)
    {freed, _} = req!(freed, "c2", bytes: 1)
    assert {_, [{:result, "c3", {:error, _}}]} = req!(freed, "c3", bytes: 1)
    {freed, _} = res(freed, "c1", {:ok, "a"})
    assert {_, []} = req!(freed, "c3", bytes: @max - 1)
  end

  test "end_turn/1 aborts every running and waiting call" do
    tools = enqueue(["s"], into: enqueue(["a1", "a2"], concurrent?: true))

    expected = for id <- ["a1", "a2", "s"], do: {:result, id, {:error, "aborted"}}
    assert Enum.sort(ToolQueue.end_turn(tools)) == expected
    assert ToolQueue.end_turn(%ToolQueue{}) == []
  end
end
