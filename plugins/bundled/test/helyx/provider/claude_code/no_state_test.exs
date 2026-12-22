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

  defp drive(state, {sys, msgs}),
    do: drive(state, {:turn, "t1", %Helyx.Context{system: sys, messages: msgs}})

  defp drive(state, req) do
    {_from, actions, state} = request(state, req)
    {actions, state} = pump(ClaudeCode, state, actions, &ended?/1)
    {events_of(actions), state}
  end

  test "persist: false passes flag, omits resume id, and reuses program for turns and compaction",
       %{bin: bin, work: work} do
    meta = %{trigger: "manual", pre_tokens: 9, post_tokens: 2, duration_ms: 100}
    boundary = j(%{type: "system", subtype: "compact_boundary", compact_metadata: meta})
    done = replayed() |> JSON.decode!() |> Map.put("queued_turn_count", 0) |> j()
    history = replay_history()
    turn(bin, 1, 1, reply("one"))
    turn(bin, 1, 2, reply("two"))
    turn(bin, 1, 3, begin() ++ [boundary, done])
    turn(bin, 2, 1, reply("persisted"))

    # Program 1 (`persist: false`): flag set, no resume_id, reused across turns and compaction.
    {events, state} = drive(harness(work, persist: false), {"A", history})
    assert @flag in args(bin, 1)
    assert [{:text_delta, "one"} | _] = events

    one = %Message{role: :assistant, content: [%Message.Text{text: "one"}]}
    {events, state} = drive(state, {"B", history ++ [one, Message.user("y")]})
    assert programs(bin) == "1"
    assert [{:text_delta, "two"} | _] = events

    {events, state} = drive(state, {:compact, "t2", ""})
    assert [{:compaction, 9, 2}, {:done, _}] = events
    assert programs(bin) == "1"
    closed(state)

    # Program 2 (default `persist: true`): no flag, emits resume_id.
    {events, state} = drive(harness(work), {"A", history})
    refute @flag in args(bin, 2)
    assert [{:resume_id, _id, 0} | _] = events
    closed(state)
  end

  test "a resume id fails the init, and so does a persist that is not a boolean", %{work: work} do
    for {opts, expected} <- [
          {[persist: false, resume_id: stored(sid())], {:error, :no_state_resume}},
          {[persist: false, resume_id: sid()], {:error, :no_state_resume}},
          {[persist: nil], {:error, {:invalid_option, :persist}}},
          {[persist: "false"], {:error, {:invalid_option, :persist}}},
          {[persist: 0], {:error, {:invalid_option, :persist}}}
        ] do
      assert ClaudeCode.init("haiku", [], [cwd: work] ++ opts) == expected
    end

    assert {:ok, _} = ClaudeCode.init("haiku", [], cwd: work, persist: true, resume_id: sid())
  end
end
