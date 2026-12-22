defmodule Helyx.Provider.ClaudeCode.SteerTest do
  # A steer: a user line that the program reads during a turn.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Message.ToolCall
  alias Helyx.Provider.ClaudeCode
  alias Helyx.Provider.ClaudeCode.Turn

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  # A margin for load on a timer that the test reads.
  @load_ms 2_000

  test "steer rejects after terminal, continues after held result, and orders after tool result",
       %{bin: bin, work: work} do
    # Program 1: after the terminal answers :rejected and writes nothing.
    turn(bin, 1, 1, reply("ok"))
    state = running(work, &match?(%Turn{phase: :idle}, &1.turn))
    assert {from, [{:reply, from, :rejected}], _state} = steer(state)
    assert [%{"type" => "user"}] = stdin(bin, 1)

    # Program 2: written before the result keeps the turn until its start and the next result.
    turn(bin, 2, 1, begin() ++ [delta("a")])
    # The fake reads the steer line, then gives the first result.
    turn(bin, 2, 2, [result("a"), lifecycle("started"), delta("b"), result("b")])
    assert {from, [{:reply, from, :ok}], state} = steer(running_to(work, {:text_delta, "a"}))
    {actions, _state} = pump(ClaudeCode, state, [], &ended?/1)
    assert [prompt, %{"type" => "user", "uuid" => uuid, "message" => message}] = stdin(bin, 2)
    assert uuid != prompt["uuid"]
    assert %{"role" => "user", "content" => [%{"type" => "text", "text" => "more"}]} = message
    events = Enum.reject(events_of(actions), &match?({:resume_id, _, _}, &1))
    assert [{:user_message, "s1"}, {:text_delta, "b"}, {:done, _}] = events

    # Program 3: a steer that starts after a tool result gives user_message after the result.
    turn(bin, 3, 1, begin() ++ [tool_use("c1", %{command: "ls"})])
    turn(bin, 3, 2, [tool_result("c1", "out"), lifecycle("started"), delta("b"), result("b")])
    call = %ToolCall{id: "c1", name: "Bash", arguments: %{"command" => "ls"}}
    {_from, _actions, state} = steer(running_to(work, {:tool_call, call}))
    {actions, _state} = pump(ClaudeCode, state, [], &ended?/1)
    assert [{:tool_result, "c1", {:ok, "out"}} | rest] = events_of(actions)
    assert [{:user_message, "s1"}, {:text_delta, "b"}, {:done, _}] = rest
  end

  test "held steer wait arms a 5s timeout that stops the provider and allows immediate interrupt",
       %{bin: bin, work: work} do
    # Program 1: no start after a held result stops the provider on timeout.
    {ref, state} = held_steer(bin, work, 1)
    # The timer is armed for 5,000 ms; the test gives its message at once.
    remaining = :erlang.read_timer(ref)
    assert remaining <= 5_000 and remaining > 5_000 - @load_ms
    :erlang.cancel_timer(ref)
    send(self(), {:timeout, ref, :steer_wait})
    assert {[{:stop, :steer_not_started}], _state} = pump(ClaudeCode, state, [], &ended?/1)

    # Program 2: an interrupt of a held turn answers :ok at the control response.
    script(bin, "ctl.2", [interrupted([], ["@U@"])])
    {_ref, state} = held_steer(bin, work, 2)
    assert {:ok, _actions} = interrupt(state)
  end

  defp steer(state), do: request(state, {:steer, "t1", "s1", "more"})

  defp held_steer(bin, work, n) do
    turn(bin, n, 1, begin() ++ [delta("a")])
    turn(bin, n, 2, [result("a")])
    {_from, _actions, state} = steer(running_to(work, {:text_delta, "a"}))
    state = settle(ClaudeCode, state, &match?(%Turn{phase: {:steer_wait, _ref}}, &1.turn))
    {:steer_wait, ref} = state.turn.phase
    {ref, state}
  end
end
