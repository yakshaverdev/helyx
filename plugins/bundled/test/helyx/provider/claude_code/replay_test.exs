defmodule Helyx.Provider.ClaudeCode.ReplayTest do
  # The replay of the history to a fresh program, and the checks on the
  # lines that it reads during a replay.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Message
  alias Helyx.Provider.ClaudeCode
  alias Helyx.Provider.ClaudeCode.Turn

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  # The program writes an assistant line to its session when it reads it,
  # and a user line when it takes it (research note, "The order of a
  # replay"). At each replayed user line, the fake looks for input that
  # waits already, for 1 s, with perl, and reads none of it.
  @tag :slow
  test "a replay writes the lines after a replayed user line only at its result",
       %{bin: bin, work: work} do
    early = Path.join(bin, "early")

    for q <- [1, 2] do
      File.write!(Path.join(bin, "quiet.1.#{q}"), """
      perl -MIO::Select -e 'exit(IO::Select->new(\\*STDIN)->can_read(1) ? 0 : 1)' && : > "#{early}"
      out out.quiet
      """)
    end

    turn(bin, 1, 1, reply("ok"))
    answer = &%Message{role: :assistant, content: [%Message.Text{text: &1}]}
    history = [Message.user("a"), answer.("b"), Message.user("c"), answer.("d"), answer.("e")]
    events = events_of(run_direct(history ++ [Message.user("x")], work))

    assert [{:resume_id, _id, 0} | _] = events
    refute File.exists?(early)
    assert stdin_texts(bin, 1) == ["a", "b", "c", "d", "e", "x"]
    assert Enum.map(stdin(bin, 1), & &1["shouldQuery"]) == [false, nil, false, nil, nil, nil]
  end

  test "replay handles pre-start results, failed chunks, steers, and close while lost",
       %{bin: bin, work: work} do
    # Program 1: a result before the start of the turn's line after a replay does not end it.
    turn(bin, 1, 1, [init(), replay_failed() | reply("ok")])
    assert [{:resume_id, _, 0}, {:text_delta, "ok"} | _] = replay_events(work)

    # Program 2: a failed replay line writes the next chunk too.
    script(bin, "quiet.2.1", [init(), replay_failed()])
    turn(bin, 2, 1, reply("ok"))
    assert [{:resume_id, _, 0}, {:text_delta, "ok"} | _] = replay_events(work)
    assert stdin_texts(bin, 2) == ["a", "b", "x"]

    # Program 3: a steer during a held replay goes out after the turn's line.
    # The test process takes no message between the two requests, so the
    # rest of the replay is still held at the steer.
    script(bin, "quiet.3.1", [init(), replay_failed()])
    turn(bin, 3, 1, begin() ++ [delta("ok")])
    turn(bin, 3, 2, [lifecycle("started"), result("ok")])
    ctx = %Helyx.Context{messages: replay_history()}
    {_from, actions, state} = request(harness(work), {:turn, "t1", ctx})
    {_from, more, state} = request(state, {:steer, "t1", "s1", "also"})
    assert {:queued, _messages, [_line], _replay?} = state.turn.phase
    {actions, _state} = pump(ClaudeCode, state, actions ++ more, &ended?/1)
    assert {:user_message, "s1"} in events_of(actions)
    assert stdin_texts(bin, 3) == ["a", "b", "x", "also"]

    # Program 4: a close while a resumed program reports its session lost starts no program.
    # The program reports the lost session only after the close.
    go = Path.join(bin, "go.4")
    File.write!(Path.join(bin, "out.start.4"), lost(sid()) <> "\n")
    gate = ~s(while [ ! -e "#{go}" ]; do sleep 0.05; done\nout out.start.4\nexit 1\n)
    File.write!(Path.join(bin, "start.4"), gate)
    resumed = harness(work, resume_id: stored(sid()))
    ctx = %Helyx.Context{messages: [Message.user("x")]}
    {_from, _actions, state} = request(resumed, {:turn, "t1", ctx})
    assert {from, [], state} = request(state, :close)
    File.write!(go, "")
    assert {[{:reply, ^from, :ok}], _state} = pump(ClaudeCode, state, [], replied?(from))
    assert programs(bin) == "4"
  end

  test "capability checks, queued_turn_count validation, and pending interrupt with queued work",
       %{bin: bin, work: work} do
    hi = [Message.user("hi")]

    # Programs 1..2: missing either required capability stops the program.
    for {{caps, missing}, n} <-
          Enum.with_index(
            [
              {["interrupt_receipt_v1", "interrupt_cancel_queued_v1"], "msg_lifecycle_v1"},
              {["interrupt_receipt_v1", "msg_lifecycle_v1"], "interrupt_cancel_queued_v1"}
            ],
            1
          ) do
      turn(bin, n, 1, [init(caps), delta("program"), result("program")])
      actions = run_direct(hi, work)
      assert {:stop, {:missing_capabilities, [^missing]}} = List.last(actions), missing
      assert [{:resume_id, _id, 0}] = events_of(actions), missing
    end

    # Programs 3..6: only an exact 0 ends the turn; a positive count keeps it open.
    # The delta and the result in one write, so in one read; the delta
    # goes out before the stop (#457).
    base = JSON.decode!(result("ok"))

    for {count, n} <- Enum.with_index([:missing, nil, "0", 0.0], 3) do
      line = put_count(base, count)
      File.write!(Path.join(bin, "out.end.#{n}"), [delta("ok"), "\n", line, "\n"])
      turn(bin, n, 1, begin(), "out out.end.#{n}\n")
      tail = Enum.take(run_direct(hi, work), -2)
      ok? = match?([{:event, _, {:text_delta, "ok"}}, {:stop, :no_queued_turn_count}], tail)
      assert ok?, "queued_turn_count=#{inspect(count)}: #{inspect(tail)}"
    end

    # Program 7: a pending interrupt does not answer :ok on a result with queued work.
    # No `init`: the interrupt waits, and is not written.
    go = Path.join(bin, "go")
    File.write!(Path.join(bin, "out.rest"), [put_count(base, 2), "\n", delta("more"), "\n"])
    gate = ~s(while [ ! -e "#{go}" ]; do sleep 0.05; done; out out.rest\n)
    turn(bin, 7, 1, [lifecycle("started")], gate)
    state = running(work, &match?(%Turn{phase: :started}, &1.turn))
    assert {_from, [], state} = request(state, {:interrupt, "t1"})
    # The delta after the result shows that the turn is still open.
    File.write!(go, "")
    state = sent_to(state, {:text_delta, "more"})
    assert {:pending, _from, seen} = state.turn.interrupt
    refute :result in seen
    closed(state)
  end

  defp replay_events(work), do: events_of(run_direct(replay_history(), work))

  defp put_count(map, :missing), do: j(Map.delete(map, "queued_turn_count"))
  defp put_count(map, value), do: j(Map.put(map, "queued_turn_count", value))

  defp stdin_texts(bin, n),
    do: for(%{"message" => %{"content" => [%{"text" => t}]}} <- stdin(bin, n), do: t)
end
