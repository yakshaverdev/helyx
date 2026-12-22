defmodule Helyx.Provider.Codex.ChildThreadsTest do
  # Child threads of sub-agents (#224).
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.HarnessDriver

  alias Helyx.{Message, Usage}
  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  # Sub-agents (#224). A `subAgentActivity` item of the parent thread, as
  # the research note records it.
  @child "019a0000-0000-7000-8000-00000000000c"

  defp agent(kind, fields \\ %{}) do
    base = %{type: "subAgentActivity", id: "call_#{kind}", kind: kind, agentThreadId: @child}
    item = Map.merge(base, fields)
    [started(tid(), item), completed(tid(), item)]
  end

  defp run_turn(state, id \\ "t1") do
    {_turn, _, state} = turn_on(state, id)
    pump(Codex, state, [], &turn_ended?/1)
  end

  # Child-thread calls are absent from parent usage (`docs/features/usage-and-limits.md`), so
  # spawning one drops turn cost while keeping the program busy across later aborts until done.
  test "child drops turn cost and keeps program busy across a later abort until completed",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), reply(tid(), "Plain."))
    tail = after_go(bin, "child_done", as_turn(agent("completed"), "turn2"))
    turn2 = as_turn(turn(tid(), agent("started") ++ reply(tid(), "Spawned.")), "turn2")
    on(bin, 1, "turn/start", turn2, tail, 2)
    on(bin, 1, "turn/start", as_turn(turn(tid(), []), "turn3"), "", 3)

    on(bin, 1, "turn/interrupt", [
      j(%{id: "@", result: %{}}),
      hd(as_turn([turn_end(tid(), "interrupted")], "turn3"))
    ])

    {:ok, state} = connect(work)
    state = put_in(state.items.info.prices, %{input: 2.0, output: 10.0})

    # Plain turn without sub-agent has a computed float cost.
    {actions, state} = run_turn(state)

    assert {:done, %{stop_reason: :end_turn, usage: %Usage{cost: cost}}} =
             List.last(events(actions))

    assert is_float(cost)

    # Turn that spawns a sub-agent drops cost and keeps the program busy on :idle_close.
    {actions, state} = run_turn(state, "t2")
    assert {:event, "t2", {:done, %{usage: %Usage{cost: nil}}}} = List.last(actions)
    assert {from, [{:reply, from, :busy}], state} = ask(state, :idle_close)

    # Background child from an earlier turn does not block aborting a later turn.
    {turn, _, state} = turn_on(state, "t3")
    {_actions, state} = pump(Codex, state, [], replied?(turn))
    {from, [], state} = ask(state, {:interrupt, "t3"})
    {actions, state} = pump(Codex, state, [], replied?(from))

    assert {:reply, from, :ok} in actions
    assert %{"params" => %{"turnId" => "turn3"}} = request(bin, 1, "turn/interrupt")
    assert {from, [{:reply, from, :busy}], state} = ask(state, :idle_close)

    # The completed item arrives with the ended turn's id and produces no actions.
    go(bin)
    state = settle(Codex, state, &(&1.agents == %{}), &(&1 == []))
    {from, [], state} = ask(state, :idle_close)
    assert {[{:reply, ^from, :ok}], _state} = pump(Codex, state, [], replied?(from))
  end

  test "interrupting a turn with a child fails immediately or stops on late spawn",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), agent("started") ++ message(tid(), "msg_1", "Waiting."))
    {:ok, state} = connect(work)
    {_turn, _, state} = turn_on(state)
    delta? = &Enum.any?(&1, fn a -> match?({:event, _, {:text_delta, _}}, a) end)
    {_actions, state} = pump(Codex, state, [], delta?)

    assert {from, [{:reply, from, {:error, :agent_running}}], state} =
             ask(state, {:interrupt, "t1"})

    close(state)
    assert request(bin, 1, "turn/interrupt") == nil

    # A child thread that starts after the interrupt stops the provider at turn end.
    fresh(bin, 2, tid(), [])
    late = agent("started") ++ [j(%{id: "@", result: %{}}), turn_end(tid(), "interrupted")]
    on(bin, 2, "turn/interrupt", late)

    {:ok, state} = connect(work)
    {_turn, _, state} = turn_on(state)
    {from, [], state} = ask(state, {:interrupt, "t1"})
    {actions, _state} = pump(Codex, state, [], fn _ -> false end)

    assert {:stop, :agent_running} = List.last(actions)
    refute Enum.any?(actions, &match?({:reply, ^from, _}, &1))
  end

  # Only a `completed` item can come with the id of an ended turn (#226).
  test "invalid or out-of-turn subAgentActivity items stop the provider process",
       %{bin: bin, work: work} do
    bad = [%{kind: "paused"}, %{kind: nil}, %{agentThreadId: nil}, %{agentThreadId: 7}]
    ended = agent("started") ++ as_turn(agent("interacted"), "turn0")
    malformed = {:malformed, "item/started"}
    bad_cases = for f <- bad, do: {inspect(f), [hd(agent("started", f))], malformed}

    for {{label, lines, reason}, n} <-
          Enum.with_index([{"ended turn", ended, :item_of_ended_turn} | bad_cases], 1) do
      fresh(bin, n, tid(), lines)
      assert List.last(run_direct([Message.user("go")], work)) == {:stop, reason}, label
    end
  end
end
