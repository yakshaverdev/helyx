defmodule Helyx.Provider.ClaudeCode.NoStateTest do
  # A harness session with no stored state, `persist: false`
  # (docs/features/harness-no-state.md).
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Message
  alias Helyx.Provider.ClaudeCode

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  @flag "--no-session-persistence"

  defp answer(text), do: %Message{role: :assistant, content: [%Message.Text{text: text}]}

  defp run(state, system, messages) do
    context = %Helyx.Context{system: system, messages: messages}
    {_from, actions, state} = request(state, {:turn, "t1", context})
    {actions, state} = pump(ClaudeCode, state, actions, &ended?/1)
    {events_of(actions), state}
  end

  test "every launch has the flag, and a fresh harness session gives no resume id",
       %{bin: bin, work: work} do
    turn(bin, 1, 1, reply("one"))
    turn(bin, 2, 1, reply("two"))

    history = [Message.user("a"), answer("b"), Message.user("x")]
    {events, state} = run(harness(work, persist: false), "A", history)
    assert @flag in args(bin, 1)
    assert [{:text_delta, "one"} | _] = events
    closed(state)

    {events, state} = run(harness(work), "A", history)
    refute @flag in args(bin, 2)
    assert [{:resume_id, _id, 0} | _] = events
    closed(state)
  end

  test "subsequent turns stay in the same no-state program", %{bin: bin, work: work} do
    turn(bin, 1, 1, reply("one"))
    turn(bin, 1, 2, reply("two"))

    {_events, state} = run(harness(work, persist: false), "A", [Message.user("x")])
    history = [Message.user("x"), answer("one"), Message.user("y")]
    {events, state} = run(state, "B", history)

    assert programs(bin) == "1"
    assert @flag in args(bin, 1)
    assert [{:text_delta, "two"} | _] = events
    closed(state)
  end

  test "a resume id fails the init, and so does a persist that is not a boolean",
       %{work: work} do
    opts = [cwd: work, persist: false]

    assert ClaudeCode.init("haiku", [], [resume_id: stored(sid())] ++ opts) ==
             {:error, :no_state_resume}

    assert ClaudeCode.init("haiku", [], [resume_id: sid()] ++ opts) == {:error, :no_state_resume}

    for bad <- [nil, "false", 0] do
      assert ClaudeCode.init("haiku", [], cwd: work, persist: bad) ==
               {:error, {:invalid_option, :persist}}
    end

    assert {:ok, _state} =
             ClaudeCode.init("haiku", [], cwd: work, persist: true, resume_id: sid())
  end

  test "a compaction runs in the running no-state program without restarting",
       %{bin: bin, work: work} do
    meta = %{trigger: "manual", pre_tokens: 9, post_tokens: 2, duration_ms: 100}
    boundary = j(%{type: "system", subtype: "compact_boundary", compact_metadata: meta})
    done = replayed() |> JSON.decode!() |> Map.put("queued_turn_count", 0) |> j()
    turn(bin, 1, 1, reply("one"))
    turn(bin, 1, 2, begin() ++ [boundary, done])

    {_events, state} = run(harness(work, persist: false), "A", [Message.user("x")])
    {_from, actions, state} = request(state, {:compact, "t2", ""})
    {actions, state} = pump(ClaudeCode, state, actions, &ended?/1)

    assert [{:compaction, 9, 2}, {:done, _}] = events_of(actions)
    assert programs(bin) == "1"
    closed(state)
  end
end
