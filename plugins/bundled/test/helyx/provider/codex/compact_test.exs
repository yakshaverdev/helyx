defmodule Helyx.Provider.Codex.CompactTest do
  # The compaction of the thread's history
  # (docs/features/harness-compaction.md), in the line shapes of
  # `docs/research/codex-app-server.md`, "Compaction".
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.Events
  import Helyx.Test.HarnessDriver

  alias Helyx.{HarnessIO, Message, ProviderError, Session}
  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  @item %{type: "contextCompaction", id: "c1"}

  # The program's compaction turn "turn2", after the answer.
  defp compaction_turn do
    turn_started = note(tid(), "turn/started", %{turn: %{id: "turn1", status: "inProgress"}})
    lines = [turn_started, started(tid(), @item), usage(tid()), completed(tid(), @item)]
    as_turn(lines ++ [turn_end(tid(), "completed")], "turn2")
  end

  defp with_connect(work, opts, fun) do
    {:ok, state} = connect(work, opts)

    try do
      fun.(state)
    after
      HarnessIO.stop(state)
    end
  end

  defp after_turn(state) do
    {_from, actions, state} = turn_on(state)
    {_actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    state
  end

  test "/compact emits compaction, carries usage, and in-turn compaction works",
       %{bin: bin, work: work} = ctx do
    fresh(bin, 1, tid(), reply(tid(), "Hi."))
    on(bin, 1, "thread/compact/start", [j(%{id: "@", result: %{}}) | compaction_turn()])
    on(bin, 1, "turn/start", as_turn(turn(tid(), reply(tid(), "Next.")), "turn3"), "", 2)

    session = start(ctx)
    assert [_user, %{usage: %{input: 12, output: 7}}] = messages(prompt(session, "hello"))
    assert :ok = Session.compact(session, "dropped")
    events = collect_until(:turn_end)

    assert [%{trigger: :manual, tokens_before: nil, tokens_after: nil}] =
             of_type(events, :compaction)

    assert List.last(events).data == %{outcome: :done}
    assert messages(events) == []
    assert request(bin, 1, "thread/compact/start")["params"] == %{"threadId" => tid()}
    assert [%{role: :user}, %{role: :assistant}] = snapshot(session).messages
    assert [_user, %{usage: %{input: 24, output: 14}}] = messages(prompt(session, "two"))
    assert runs(bin) == "1"
    if pid = Session.pid(session), do: GenServer.stop(pid)

    # A compaction by the program in a model turn gives the event, and the turn goes on.
    fresh(bin, 2, tid(), [started(tid(), @item), completed(tid(), @item)] ++ reply(tid(), "ok"))

    assert [{:resume_id, _, _}, {:compaction, nil, nil}, {:text_delta, "ok"}, {:done, _}] =
             run_direct([Message.user("x")], work)
  end

  test "compaction fails without sending on a fresh thread, and propagates an RPC error",
       %{bin: bin, work: work} do
    # 1. Fresh thread with no history: fails locally, nothing sent.
    fresh(bin, 1, tid(), [])

    with_connect(work, [], fn s ->
      assert {from, [{:reply, from, :ok}, {:event, "t1", {:error, err}}], s} =
               ask(s, {:compact, "t1", ""})

      assert %ProviderError{kind: :compaction_failed} = err
      assert s.phase == :idle
      close(s)
    end)

    assert request(bin, 1, "thread/compact/start") == nil

    # 2. RPC error from thread/compact/start fails the compaction.
    fresh(bin, 2, tid(), reply(tid(), "Hi."))
    err = %{code: -32_600, message: "no thread"}
    on(bin, 2, "thread/compact/start", [j(%{id: "@", error: err})])

    with_connect(work, [], fn s ->
      {from, _, s} = s |> after_turn() |> ask({:compact, "t2", ""})
      {actions, s} = pump(Codex, s, [], replied?(from))
      assert {:reply, ^from, {:error, %ProviderError{} = err}} = List.last(actions)
      assert %{provider: "codex", kind: "thread/compact/start", text: "no thread"} = err
      close(s)
    end)
  end

  test "interrupting compaction sends turn/interrupt once started, or answers on a fresh thread",
       %{bin: bin, work: work} do
    # 1. Interrupt queued before the compaction turn starts goes out with its turn id.
    fresh(bin, 1, tid(), reply(tid(), "Hi."))
    tail = after_go(bin, "c", compaction_turn())
    on(bin, 1, "thread/compact/start", [j(%{id: "@", result: %{}})], tail)
    on(bin, 1, "turn/interrupt", [j(%{id: "@", result: %{}})])

    with_connect(work, [], fn s ->
      {from, _, s} = s |> after_turn() |> ask({:compact, "t2", ""})
      {_, s} = pump(Codex, s, [], replied?(from))
      {interrupt, [], s} = ask(s, {:interrupt, "t2"})
      go(bin)
      {actions, s} = pump(Codex, s, [], replied?(interrupt))
      assert {:event, "t2", {:compaction, nil, nil}} in actions
      close(s)
    end)

    assert %{"params" => %{"turnId" => "turn2"}} = request(bin, 1, "turn/interrupt")

    # 2. Interrupt of a compaction whose resume falls back to a fresh thread is answered.
    initialize(bin, 2)
    error = %{code: -32_600, message: "no rollout found for thread id #{tid()}"}
    on(bin, 2, "thread/resume", [j(%{id: "@", error: error})])
    on(bin, 2, "thread/start", [j(%{id: "@", result: %{thread: thread(fresh_tid())}})])

    with_connect(work, [resume_id: stored_tid()], fn s ->
      {_, [], s} = ask(s, {:compact, "c1", ""})
      {interrupt, [], s} = ask(s, {:interrupt, "c1"})
      {actions, s} = pump(Codex, s, [], replied?(interrupt))
      assert {:reply, interrupt, :ok} in actions
      assert s.interrupt == nil
      close(s)
    end)
  end
end
