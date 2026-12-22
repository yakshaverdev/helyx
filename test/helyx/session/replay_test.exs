defmodule Helyx.Session.ReplayTest do
  # The replay ring, the resubscribe with `after`, and the credits of a
  # subscriber (docs/features/replay-ring.md, #659).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Session}
  alias Helyx.Session.{Ring, Snapshot}

  setup :start_core

  # Runs one turn of `session` and returns `{instance_id, events, last_seq}`.
  defp run_turn(session) do
    {:ok, %Snapshot{instance_id: id}, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    events = collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    {id, events, List.last(events).seq}
  end

  defp acked(session), do: elem(:sys.get_state(Session.pid(session)).subscribers[self()], 2)

  # The events of the caller up to the first of `type`, each acked as a
  # client in the node does.
  defp acked_until(session, type, count \\ 0) do
    receive do
      {:helyx_event, %Event{type: ^type}} ->
        count + 1

      {:helyx_event, %Event{} = event} ->
        :ok = Session.ack(session, event)
        acked_until(session, type, count + 1)

      {:helyx_end, _ref, :slow} ->
        flunk("the subscription ended as slow after #{count} events")
    after
      wait_ms() -> flunk("no #{type} after #{count} events")
    end
  end

  defp count_until_slow(ref, count, last) do
    receive do
      {:helyx_event, %Event{seq: seq}} -> count_until_slow(ref, count + 1, seq)
      {:helyx_end, ^ref, :slow} -> {count, last}
    end
  end

  test "resubscribe with after replays missed events then delivers live ones once",
       %{core: core} do
    {:ok, session} = Session.start(core, model: "test/hang")
    {:ok, %Snapshot{instance_id: id, seq: 0}, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "hello")
    seen = collect_until(:message_update)

    assert {:ok, {:replay, replay}, _} = Session.subscribe(session, after: {id, 1})
    assert replay == tl(seen)
    :ok = Session.abort(session)
    [first | _] = collect_until(:turn_end)
    assert first.seq == List.last(seen).seq + 1
  end

  test "ring fallback, max_count boundary, and 1,024-seq event ack cadence", %{core: core} do
    {:ok, session} = Session.start(core, model: "test/burst.1100")
    {id, events, last} = run_turn(session)
    assert last > Ring.max_count() + 1

    assert {:ok, %Snapshot{seq: ^last}, _} = Session.subscribe(session, after: {"another", 0})
    assert {:ok, %Snapshot{seq: ^last}, _} = Session.subscribe(session, after: {id, last + 1})
    # The fallback snapshot is the one of `tail`.
    assert {:ok, %Snapshot{seq: ^last, messages: [_]}, _} =
             Session.subscribe(session, after: {id, 0}, tail: 1)

    # The ring holds the newest 1,024 events.
    from = last - Ring.max_count()
    assert {:ok, {:replay, replay}, _} = Session.subscribe(session, after: {id, from})
    assert replay == Enum.drop(events, from)
    assert {:ok, %Snapshot{}, _} = Session.subscribe(session, after: {id, from - 1})

    # An event acks only each 1,024th seq.
    {:ok, {:replay, _}, _} = Session.subscribe(session, after: {id, 1_000})
    event = &Enum.find(events, fn e -> e.seq == &1 end)

    for {seq, expected} <- [{1_023, 1_000}, {1_024, 1_024}, {1_025, 1_024}] do
      :ok = Session.ack(session, event.(seq))
      actual = acked(session)
      assert actual == expected, "event #{seq}: got #{inspect(actual)}"
    end
  end

  test "invalid after, cross-process replay, fresh credits, and ack bounds", %{core: core} do
    {:ok, session} = Session.start(core, model: "test/ok")

    for bad <- [{"i", -1}, {"i", 1.5}, {:i, 1}, "i"] do
      actual = Session.subscribe(session, after: bad)
      assert actual == {:error, :invalid_after}, "after #{inspect(bad)}: got #{inspect(actual)}"
    end

    assert :sys.get_state(Session.pid(session)).subscribers == %{}
    assert Session.ack(%Session{id: "none", core: core}, 1) == :ok
    assert_raise FunctionClauseError, fn -> Session.ack(session, -1) end

    {id, events, last} = run_turn(session)
    test = self()

    # An ack from an unsubscribed pid changes nothing; state read follows ack from same process.
    before = :sys.get_state(Session.pid(session)).subscribers

    spawn_link(fn ->
      :ok = Session.ack(session, 1)
      send(test, {:subscribers, :sys.get_state(Session.pid(session)).subscribers})
    end)

    assert_receive {:subscribers, ^before}

    # Another process subscribing with `after` gets the events it missed.
    spawn_link(fn -> send(test, {:reply, Session.subscribe(session, after: {id, 2})}) end)
    assert_receive {:reply, {:ok, {:replay, replay}, _}}
    assert replay == Enum.drop(events, 2)
    assert {:ok, {:replay, []}, _} = Session.subscribe(session, after: {id, last})

    # Each subscription starts with fresh credits (replay-ring.md, "The credits").
    assert {:ok, {:replay, _}, _} = Session.subscribe(session, after: {id, 2})
    assert acked(session) == 2
    assert {:ok, %Snapshot{seq: ^last}, _} = Session.subscribe(session)
    assert acked(session) == last
    assert {:ok, {:replay, _}, _} = Session.subscribe(session, after: {id, 1})
    assert acked(session) == 1

    # An ack is cumulative from the replay base; lower or > last acks nothing.
    for {seq, expected} <- [{3, 3}, {2, 3}, {last + 1, 3}, {last, last}] do
      :ok = Session.ack(session, seq)
      actual = acked(session)
      assert actual == expected, "ack #{seq}: got #{inspect(actual)}"
    end
  end

  # The credit window is a heuristic above the 10,000 provider messages that
  # can wait for the session (ADR 0008 §5): an unacked subscriber ends with
  # :slow at 16,384 events, while one acking by the cadence keeps up with 20,000.
  test "unacked subscriber gets :slow at credits while acking subscriber gets 20,000 deltas",
       %{core: core} do
    {:ok, session} = Session.start(core, model: "test/burst.20000")
    test = self()

    slow =
      spawn_link(fn ->
        {:ok, _, ref} = Session.subscribe(session)
        send(test, :subscribed)
        send(test, {:slow, count_until_slow(ref, 0, 0)})
        receive do: (:report -> send(test, {:left, Process.info(self(), :messages)}))
      end)

    assert_receive :subscribed
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    assert acked_until(session, :turn_end) > 20_000
    assert_receive {:slow, {count, last}}
    assert {count, last} == {16_384, 16_384}
    send(slow, :report)
    assert_receive {:left, {:messages, []}}

    pid = Session.pid(session)
    refute Map.has_key?(:sys.get_state(pid).subscribers, slow)
    {:monitors, monitors} = Process.info(pid, :monitors)
    refute {:process, slow} in monitors
  end
end
