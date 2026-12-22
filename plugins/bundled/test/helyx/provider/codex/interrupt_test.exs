defmodule Helyx.Provider.Codex.InterruptTest do
  # Interrupts through the callbacks, and the turn/interrupt answers.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.Events
  import Helyx.Test.HarnessDriver

  alias Helyx.HarnessIO
  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  # A `turn/completed` whose status does not end the turn.
  @bad_ends [%{}, %{status: nil}, %{status: "inProgress"}, %{status: "paused"}, %{status: 7}]

  defp cmd, do: command("exec-1", %{status: "inProgress"})
  defp interrupt_ok, do: [j(%{id: "@", result: %{}}), turn_end(tid(), "interrupted")]

  defp bad_end(fields),
    do: note(tid(), "turn/completed", %{turn: Map.merge(%{id: "turn1", items: []}, fields)})

  defp saw?(k), do: fn a -> Enum.any?(a, &match?({:event, _, t} when elem(t, 0) == k, &1)) end

  defp with_interrupt(work, ready?, fun) do
    {:ok, state} = connect(work)

    try do
      {turn, before, state} = turn_on(state)
      {before, state} = pump(Codex, state, before, ready?)
      {from, reply, state} = ask(state, {:interrupt, "t1"})
      fun.({turn, before, from, reply, state})
    after
      HarnessIO.stop(state)
    end
  end

  defp assert_interrupt_stop(work, reason, label) do
    with_interrupt(work, fn _ -> true end, fn {_, _, from, [], s} ->
      {actions, _} = pump(Codex, s, [], fn _ -> false end)
      assert List.last(actions) == {:stop, reason}, label
      refute Enum.any?(actions, &match?({:reply, ^from, _}, &1)), label
    end)
  end

  test "an interrupt sends turn/interrupt once the turn id is known and answers at turn end",
       %{bin: bin, work: work} do
    # 1. No open command: completed command lets turn/interrupt go out immediately.
    fresh(bin, 1, tid(), [started(tid(), cmd()), completed(tid(), command("exec-1", done()))])
    on(bin, 1, "turn/interrupt", interrupt_ok())

    with_interrupt(work, saw?(:tool_result), fn {turn, before, from, [], s} ->
      assert {:reply, turn, :ok} in before
      {actions, s} = pump(Codex, s, [], replied?(from))
      expected = [{:event, "t1", {:error, {:codex, "interrupted", ""}}}, {:reply, from, :ok}]
      assert actions == expected
      close(s)
    end)

    assert %{"params" => %{"threadId" => tid(), "turnId" => "turn1"}} =
             request(bin, 1, "turn/interrupt")

    # 2. Before turn/start answers: queued interrupt goes out once the turn id is known.
    fresh(bin, 2, tid(), [])
    on(bin, 2, "turn/interrupt", interrupt_ok())

    with_interrupt(work, fn _ -> true end, fn {turn, _, from, [], s} ->
      {actions, s} = pump(Codex, s, [], replied?(from))

      assert [
               {:event, "t1", {:resume_id, _, 0}},
               {:reply, ^turn, :ok},
               {:event, "t1", {:error, _}},
               {:reply, ^from, :ok}
             ] = actions

      close(s)
    end)

    assert %{"params" => %{"turnId" => "turn1"}} = request(bin, 2, "turn/interrupt")
  end

  test "an interrupt with an open command or ended turn answers at once and sends nothing",
       %{bin: bin, work: work} do
    cases = [
      {[started(tid(), cmd())], saw?(:tool_call), {:error, :command_running}},
      {reply(tid(), "ok"), &turn_ended?/1, :ok}
    ]

    for {{lines, ready?, want}, n} <- Enum.with_index(cases, 1) do
      fresh(bin, n, tid(), lines)

      with_interrupt(work, ready?, fn {_, _, from, reply, s} ->
        assert reply == [{:reply, from, want}], "case #{n}"
        close(s)
      end)

      assert request(bin, n, "turn/interrupt") == nil, "case #{n}"
    end
  end

  test "a command starting after interrupt or a late item of the ended turn stops the provider",
       %{bin: bin, work: work} do
    # 1. Command starts after turn/interrupt: stops at turn end, interrupt gets no answer.
    fresh(bin, 1, tid(), [])
    on(bin, 1, "turn/interrupt", [started(tid(), cmd()) | interrupt_ok()])
    assert_interrupt_stop(work, :command_running, "command after interrupt")

    # 2. Late item emitted after the interrupted turn ended stops the provider.
    lines_file(bin, "late", [completed(tid(), command("exec-1", done()))])
    fresh(bin, 2, tid(), [])
    on(bin, 2, "turn/interrupt", interrupt_ok(), ~s{sleep 0.2; cat "$d/late"\n})

    with_interrupt(work, fn _ -> true end, fn {_, _, from, [], s} ->
      {actions, s} = pump(Codex, s, [], replied?(from))
      assert {:reply, from, :ok} in actions
      assert {[{:stop, :item_of_ended_turn}], _} = pump(Codex, s, [], fn _ -> false end)
    end)
  end

  @tag :slow
  test "a non-ending turn/completed stops the provider and leaves interrupt unanswered",
       %{bin: bin, work: work} do
    for {fields, n} <- Enum.with_index(@bad_ends, 1) do
      fresh(bin, n, tid(), [])
      on(bin, n, "turn/interrupt", [j(%{id: "@", result: %{}}), bad_end(fields)])
      assert_interrupt_stop(work, {:malformed, "turn/completed"}, inspect(fields))
    end
  end

  test "after a turn/completed with an unknown status, the next turn starts a new program",
       %{bin: bin} = ctx do
    fresh(bin, 1, tid(), [bad_end(%{status: "inProgress"})])
    fresh(bin, 2, fresh_tid(), reply(fresh_tid(), "Back."))
    session = start(ctx)

    assert [%{outcome: :error, error: ~s({:provider_stop, {:malformed, "turn/completed"}})}] =
             of_type(prompt(session, "go"), :turn_end)

    assert [%{outcome: :done}] = of_type(prompt(session, "again"), :turn_end)
    assert runs(bin) == "2"
  end

  # The error answer to turn 1's `turn/interrupt` comes after turn 2's
  # interrupt went out: it answers no interrupt (review round 1 of #365).
  test "turn end clears unanswered turn/interrupt, and a late error ignores the next interrupt",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), [delta(tid(), "msg_1", "thinking")])
    on(bin, 1, "turn/interrupt", [turn_end(tid(), "interrupted")], ~s{echo $i > "$d/first"\n}, 1)
    err = ~s({"code":-32600,"message":"no active turn to interrupt"})
    late = ~s|printf '{"id":%s,"error":#{err}}\\n' "$(cat "$d/first")"\n|
    tail = late <> after_go(bin, "second", as_turn(interrupt_ok(), "turn2"))
    on(bin, 1, "turn/interrupt", [], tail, 2)
    t2 = as_turn(turn(tid(), [delta(tid(), "msg_2", "again")]), "turn2")
    on(bin, 1, "turn/start", t2, "", 2)

    with_interrupt(work, &match?([_ | _], events(&1)), fn {_, _, first, [], s} ->
      {actions, s} = pump(Codex, s, [], replied?(first))
      assert {:reply, first, :ok} in actions
      assert s.due == %{}

      {_, _, s} = turn_on(s, "t2")
      {_, s} = pump(Codex, s, [], saw?(:text_delta))
      {second, [], s} = ask(s, {:interrupt, "t2"})
      go(bin)
      {actions, s} = pump(Codex, s, [], replied?(second))
      assert {:reply, second, :ok} in actions
      refute Enum.any?(actions, &match?({:stop, _}, &1))
      close(s)
    end)
  end
end
