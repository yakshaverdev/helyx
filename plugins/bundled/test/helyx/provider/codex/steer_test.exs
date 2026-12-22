defmodule Helyx.Provider.Codex.SteerTest do
  # Steers of a running turn.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.HarnessDriver

  alias Helyx.{HarnessIO, ProviderError}
  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  defp saw?(k), do: fn a -> Enum.any?(a, &match?({:event, _, t} when elem(t, 0) == k, &1)) end

  defp with_turn(work, ready?, fun) do
    {:ok, state} = connect(work)

    try do
      {_turn, actions, state} = turn_on(state)
      {_actions, state} = pump(Codex, state, actions, ready?)
      fun.(state)
    after
      HarnessIO.stop(state)
    end
  end

  # Starts a turn that streamed "a" and did not complete, then sends a steer.
  defp run_steer(bin, n, work, lines) do
    fresh(bin, n, tid(), [delta(tid(), "msg_1", "a")])
    on(bin, n, "turn/steer", lines)

    with_turn(work, saw?(:text_delta), fn s ->
      {from, [], s} = ask(s, {:steer, "t1", "s1", "more"})
      {actions, s} = pump(Codex, s, [], &turn_ended?/1)
      close(s)
      {from, actions}
    end)
  end

  test "turn/steer replies cover accepted, crossed-end, error, and post-completion",
       %{bin: bin, work: work} do
    ended = turn_end(tid(), "completed")
    item = %{type: "userMessage", id: "u1", clientId: "s1", content: []}

    # 1. Accepted steer gives :ok, then its user_message once.
    accepted = [j(%{id: "@", result: %{turnId: "turn1"}}), started(tid(), item)]
    {from, actions} = run_steer(bin, 1, work, accepted ++ [completed(tid(), item), ended])

    assert [
             {:reply, ^from, :ok},
             {:event, "t1", {:user_message, "s1"}},
             {:event, "t1", {:done, _}}
           ] = actions

    assert request(bin, 1, "turn/steer")["params"] == %{
             "threadId" => tid(),
             "expectedTurnId" => "turn1",
             "clientUserMessageId" => "s1",
             "input" => [%{"type" => "text", "text" => "more"}]
           }

    # 2. Exact "no active turn to steer" error answers :rejected.
    no_active = %{code: -32_600, message: "no active turn to steer"}
    {from, actions} = run_steer(bin, 2, work, [j(%{id: "@", error: no_active}), ended])
    assert [{:reply, ^from, :rejected}, {:event, "t1", {:done, _}}] = actions

    # 3. Any other error answers {:error, %ProviderError{}} as unknown.
    other = %{code: -32_600, message: "expected active turn id turn1 but found turn2"}
    {from, actions} = run_steer(bin, 3, work, [j(%{id: "@", error: other}), ended])
    assert [{:reply, ^from, {:error, %ProviderError{} = err}}, _done] = actions
    assert %{kind: "turn/steer", text: "expected active" <> _} = err

    # 4. After turn/completed: answers :rejected at once and sends nothing.
    fresh(bin, 4, tid(), reply(tid(), "ok"))

    with_turn(work, &turn_ended?/1, fn s ->
      assert {from, [{:reply, from, :rejected}], s} = ask(s, {:steer, "t1", "s1", "more"})
      close(s)
    end)

    assert request(bin, 4, "turn/steer") == nil
  end

  # #224: the turn's end stops the provider process for its open tool item
  # while the steer's answer is open. The steer gets no answer and fails
  # with the stop, so the session never sends it again.
  test "a steer with an open answer at a turn end that stops the provider gets no answer",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), [delta(tid(), "msg_1", "a"), started(tid(), search())])
    on(bin, 1, "turn/steer", [turn_end(tid(), "completed")])

    with_turn(work, saw?(:tool_call), fn s ->
      {from, [], s} = ask(s, {:steer, "t1", "s1", "more"})
      {actions, _} = pump(Codex, s, [], fn _ -> false end)
      assert {:stop, :tool_running} = List.last(actions)
      refute Enum.any?(actions, &match?({:reply, ^from, _}, &1))
    end)
  end
end
