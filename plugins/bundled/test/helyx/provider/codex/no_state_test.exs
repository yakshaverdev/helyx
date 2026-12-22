defmodule Helyx.Provider.Codex.NoStateTest do
  # A harness session with no stored state, `persist: false`
  # (docs/features/harness-no-state.md).
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Message
  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  # Run `n` as `fresh/4`, with a thread reporting `ephemeral: value`.
  defp with_ephemeral(bin, n, lines, value) do
    fresh(bin, n, tid(), lines)
    started = Map.put(thread(tid()), :ephemeral, value)
    reply = j(%{id: "@", result: %{thread: started}})
    note = j(%{method: "thread/started", params: %{thread: started}})
    on(bin, n, "thread/start", [reply, note])
  end

  defp run(state, messages, system) do
    ctx = %Helyx.Context{system: system, messages: messages}
    {_from, actions, state} = ask(state, {:turn, "t1", ctx})
    {actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    {events(actions), state}
  end

  test "ephemeral threads omit resume ids and stay in one thread, unlike persisted threads",
       %{bin: bin, work: work} do
    with_ephemeral(bin, 1, reply(tid(), "one"), true)
    on(bin, 1, "turn/start", as_turn(turn(tid(), reply(tid(), "two")), "turn2"), "", 2)
    history = [Message.user("a"), answer("b"), Message.user("x")]

    {:ok, state} = connect(work, persist: false)
    {events1, state} = run(state, history, "A")
    {events2, state} = run(state, [Message.user("x"), answer("one"), Message.user("y")], "B")
    close(state)

    assert runs(bin) == "1"
    assert %{"params" => %{"ephemeral" => true}} = request(bin, 1, "thread/start")
    assert request(bin, 1, "thread/inject_items") != nil
    assert request(bin, 1, "thread/resume") == nil
    refute Enum.any?(events1, &match?({:resume_id, _, _}, &1))
    assert [{:text_delta, "two"} | _] = events2

    fresh(bin, 2, tid(), reply(tid(), "two"))
    events = run_direct(history, work)
    refute Map.has_key?(request(bin, 2, "thread/start")["params"], "ephemeral")
    assert [{:resume_id, _, 0} | _] = events
  end

  test "rejects invalid persist options, resume with persist: false, and non-ephemeral threads",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), reply(tid(), "one"))
    assert opening_stop(work, persist: false) == {:stop, {:malformed, "thread/start"}}
    with_ephemeral(bin, 2, reply(tid(), "one"), false)
    assert opening_stop(work, persist: false) == {:stop, {:malformed, "thread/start"}}
    assert connect(work, persist: false, resume_id: stored(tid())) == {:error, :no_state_resume}

    for bad <- [nil, "false", 0] do
      assert connect(work, persist: bad) == {:error, {:invalid_option, :persist}}, inspect(bad)
    end
  end
end
