defmodule Helyx.Session.SweepTest do
  # Client calls during a sweep of the hands (#93).
  # The "stuck" turn holds a handle whose release waits for the gate of
  # this test, and one that stays held, so each sweep ends unconfirmed. The
  # release waits until the test sends :go, so a call that answers before
  # that did not wait for the sweep, whatever the load.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Session}
  alias Helyx.Test.Gate

  setup :start_core

  # Starts a turn whose tool call holds a handle that no release confirms,
  # and waits until the hands handled its two hold calls.
  defp start_stuck_turn(core) do
    {:ok, session} = Session.start(core, model: "test/stuck")
    {:ok, _, _} = Session.subscribe(session)
    hands = :sys.get_state(Session.pid(session)).hands
    :erlang.trace(hands, true, [:receive])
    :ok = Session.prompt(session, Gate.open())

    assert_receive {:helyx_event,
                    %Event{type: :message_end, data: %{message: %{role: :assistant}}}}

    assert_receive {:trace, ^hands, :receive, {:"$gen_call", {task, _}, {:hold, _}}}
    assert_receive {:trace, ^hands, :receive, {:"$gen_call", {^task, _}, {:hold, _}}}
    :erlang.trace(hands, false, [:receive])

    handles =
      for {_ref, entry} <- :sys.get_state(hands).tasks,
          entry.task.pid == task,
          do: entry.handles

    assert [[_, _]] = handles
    {session, hands, task}
  end

  defp result_or_exit(fun) do
    fun.()
  catch
    :exit, {reason, _call} -> {:exit, reason}
  end

  # Makes every client call but abort while the release waits; a call that
  # waits for the sweep exits at its timeout and fails the check.
  defp calls(session) do
    assert_receive {:waiting, release}

    results = [
      set_model: result_or_exit(fn -> Session.set_model(session, "test/stuck") end),
      steer: result_or_exit(fn -> Session.steer(session, "steer") end),
      follow_up: result_or_exit(fn -> Session.follow_up(session, "follow") end),
      prompt: result_or_exit(fn -> Session.prompt(session, "prompt") end)
    ]

    for {name, result} <- results,
        do: refute(match?({:exit, _}, result), "#{name} waited: #{inspect(result)}")

    {results, release}
  end

  test "client calls answer during abort sweep, failed cleanup emits notice, queued turns run",
       %{core: core} do
    {session, _hands, _task} = start_stuck_turn(core)
    abort = Task.async(fn -> Session.abort(session) end)
    {results, release} = calls(session)
    assert {results[:steer], results[:follow_up], results[:prompt]} == {:ok, :ok, :ok}

    # The abort waits for the sweep, and no turn starts during it: the
    # hands cannot take a tool call. The turn had a call open, so its
    # `turn_end` waits for the sweep too (#595).
    assert Task.yield(abort, 0) == nil
    refute_received {:helyx_event, %Event{type: :turn_end}}
    send(release, :go)
    assert :ok = Task.await(abort, wait_ms())
    assert stop_reason(collect_until(:turn_end)) == :aborted

    assert_receive {:helyx_event, %Event{type: :notice, turn_id: nil, data: notice}}
    assert match?(%{text: "abort cleanup failed" <> _}, notice), "got #{inspect(notice)}"

    # The messages sent during the sweep start after it: steers in one turn,
    # then each follow-up in its own turn, in order.
    turns = for _turn <- 1..3, do: collect_until(:turn_end)
    assert Enum.map(turns, &user_texts/1) == [["steer"], ["follow"], ["prompt"]]
    assert Enum.map(turns, &stop_reason/1) == [:end_turn, :end_turn, :end_turn]
  end

  test "a second abort during the sweep gives back the messages sent before it", %{core: core} do
    {session, _hands, _task} = start_stuck_turn(core)
    abort = Task.async(fn -> Session.abort(session) end)
    assert_receive {:waiting, release}
    :ok = Session.prompt(session, "dropped")
    assert_receive {:helyx_event, %Event{type: :queue_update, data: %{steers: 0, follow_ups: 1}}}

    second = Task.async(fn -> Session.abort(session) end)

    # The texts go back to the client in the wait, with no turn id.
    assert_receive {:helyx_event, %Event{type: :queue_dropped, turn_id: nil, data: dropped}}
    assert %{messages: [%{content: [%{text: "dropped"}]}]} = dropped
    assert_receive {:helyx_event, %Event{type: :queue_update, data: %{steers: 0, follow_ups: 0}}}

    send(release, :go)
    assert {:ok, :ok} == {Task.await(second, wait_ms()), Task.await(abort, wait_ms())}
    assert stop_reason(collect_until(:turn_end)) == :aborted

    refute_receive {:helyx_event, %Event{type: :queue_update}}, 100
    refute_received {:helyx_event, %Event{type: :queue_dropped}}
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 100
  end

  test "every client call answers during the sweep of a delivered call", %{core: core} do
    {session, _hands, task} = start_stuck_turn(core)
    # The Task dies, and the hands release its handles before the result.
    Process.exit(task, :kill)
    {results, release} = calls(session)
    assert results[:prompt] == {:error, :turn_running}
    send(release, :go)

    events = collect_until(:turn_end)
    assert [%{message: result}] = of_type(events, :tool_execution_end)
    assert Helyx.Message.text(result) =~ "could not be released"
  end

  test "hands that die during the sweep stop the session and the abort call", %{core: core} do
    {session, hands, _task} = start_stuck_turn(core)
    ref = Process.monitor(Session.pid(session))
    abort = Task.async(fn -> Session.abort(session) end)
    assert_receive {:waiting, _release}
    Process.exit(hands, :kill)

    assert_receive {:DOWN, ^ref, :process, _pid, :killed}
    # The `:DOWN` comes after every event of the session: no turn_end (#595).
    refute_received {:helyx_event, %Event{type: :turn_end}}
    assert {:error, :session_not_found} = Task.await(abort, wait_ms())
  end
end
