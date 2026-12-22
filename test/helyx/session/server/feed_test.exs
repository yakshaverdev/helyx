defmodule Helyx.Session.Server.FeedTest do
  # The session feed of a Core (docs/features/session-feed.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, ModelRef, Session, Sessions}
  alias Helyx.Session.Server.{Feed, State}
  alias Helyx.Sessions.{Live, Sync}

  @moduletag :tmp_dir

  setup :start_core

  defp start_session(core, opts \\ []),
    do: Sessions.start(core, Keyword.merge([cwd: "/repo", model: "test/ok"], opts))

  defp turn(session, text) do
    {:ok, _, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, text)
    events = collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    events
  end

  # The next notice of the feed, which may be a Live or an event.
  defp next_feed do
    receive do
      {:helyx_feed, _pid, notice} -> notice
    after
      wait_ms() -> flunk("no feed message")
    end
  end

  # The notices of one turn, from the first to the Live that ends it. The
  # caller consumed the Live of the start.
  defp turn_feed do
    case next_feed() do
      %Live{status: :idle} = live -> [live]
      notice -> [notice | turn_feed()]
    end
  end

  # Spawns a separate watcher process (so one test can watch twice or fill a
  # watcher's mailbox) and waits until its watch is registered.
  defp spawn_watcher(core, types, loop) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, dropped} = Sessions.watch(core, types)
        send(parent, {:watching, dropped})
        loop.(parent, Process.monitor(parent))
      end)

    assert_receive {:watching, dropped}
    {pid, dropped}
  end

  defp forward(parent, monitor) do
    receive do
      {:helyx_feed, _pid, notice} ->
        send(parent, {:watched, notice})
        forward(parent, monitor)

      {:DOWN, ^monitor, :process, ^parent, _reason} ->
        :ok
    end
  end

  defp full_loop(core, parent, monitor) do
    receive do
      :sync ->
        send(parent, {:synced, Sessions.sync(core)})
        full_loop(core, parent, monitor)

      :stop ->
        :ok

      {:DOWN, ^monitor, :process, ^parent, _reason} ->
        :ok
    end
  end

  test "lifecycle: start, turn, list_live, model change, stop, resume, and child parent",
       %{core: core} do
    assert {:ok, _dropped} = Sessions.watch(core, [:model_change])
    {:ok, %{id: sid} = session} = start_session(core)
    pid = Session.pid(session)

    assert_receive {:helyx_feed, ^pid, %Live{instance_id: instance} = started}
    assert %Live{id: ^sid, cwd: "/repo", model: "test/ok", status: :idle} = started

    assert :ok = Session.set_model(session, "test/priced")
    assert %Live{model: "test/priced"} = next_feed()
    assert %Event{type: :model_change, data: %{model: "test/priced"}} = next_feed()

    assert %{outcome: :done} = List.last(turn(session, "hi")).data

    assert [
             %Live{status: :running, instance_id: ^instance},
             %Live{status: :idle, instance_id: ^instance, model: "test/priced"} = live
           ] = turn_feed()

    assert [^live] = Sessions.list_live(core)

    # A stop sends no notice; the monitor of the envelope pid gets the :DOWN,
    # and a resume opens a new instance id.
    ref = Process.monitor(pid)
    :ok = Sessions.stop(session)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}
    assert Session.end_reason(reason) == :stopped
    refute_received {:helyx_feed, _pid, _notice}

    assert {:ok, resumed, _} = Sessions.resume(core, id: sid)
    resumed_pid = Session.pid(resumed)
    assert_receive {:helyx_feed, ^resumed_pid, %Live{id: ^sid, instance_id: other}}
    assert other != instance

    # A child Live names its parent on start and keeps it across resume.
    link = %{session_id: sid, call_id: "call-1"}
    {:ok, %{id: child_id} = child} = start_session(core, parent: link)
    child_pid = Session.pid(child)
    assert_receive {:helyx_feed, ^child_pid, %Live{id: ^child_id, parent: ^link}}

    :ok = Sessions.stop(child)
    assert {:ok, resumed_child, :started} = Sessions.resume(core, id: child_id)
    resumed_child_pid = Session.pid(resumed_child)
    assert_receive {:helyx_feed, ^resumed_child_pid, %Live{id: ^child_id, parent: ^link}}
  end

  test "status Live precedes its events and watchers get only the event types they named",
       %{core: core} do
    assert {:ok, _dropped} = Sessions.watch(core, [:turn_start, :turn_end])
    spawn_watcher(core, [], &forward/2)

    {:ok, session} = start_session(core)
    assert %Live{status: :idle} = next_feed()
    turn(session, "hi")

    assert [
             %Live{status: :running},
             %Event{type: :turn_start},
             %Event{type: :turn_end},
             %Live{status: :idle}
           ] = turn_feed()

    # A watcher that named no type gets no event at all: the Live that ends
    # the turn comes after every event of it, so none is on its way.
    assert_receive {:watched, %Live{status: :idle}}
    assert_receive {:watched, %Live{status: :running}}
    assert_receive {:watched, %Live{status: :idle}}
    refute_received {:watched, %Event{}}

    # Replacing the watch with :message_end drops :message_update and turn events.
    assert {:ok, _dropped} = Sessions.watch(core, [:message_end])
    turn(session, "again")

    notices = turn_feed()
    assert %Live{status: :running} = hd(notices)
    assert %Live{status: :idle} = List.last(notices)
    types = for %Event{type: type} <- notices, do: type
    assert types != []
    refute :message_update in types
    assert Enum.all?(types, &(&1 == :message_end))
  end

  test "watch validates types, replaces prior watch, gates sync/1, and stops on unwatch",
       %{core: core} do
    assert Sessions.sync(core) == {:error, :not_watching}

    for bad <- [[:no_such_type], :turn_end, [:turn_end, "message_end"]] do
      actual = Sessions.watch(core, bad)

      assert actual == {:error, :invalid_types},
             "watch(#{inspect(bad)}) returned #{inspect(actual)}"
    end

    assert {:ok, _first} = Sessions.watch(core, [])
    assert Sessions.sync(core) == :ok
    assert {:ok, _second} = Sessions.watch(core, [])

    {:ok, session} = start_session(core)
    turn(session, "hi")
    assert %Live{status: :idle} = next_feed()
    # One copy of each notice, not one for each watch.
    assert [%Live{status: :running}, %Live{status: :idle}] = turn_feed()

    :ok = Sessions.unwatch(core)
    spawn_watcher(core, [], &forward/2)
    {:ok, %{id: other_id}} = start_session(core)
    assert_receive {:watched, %Live{id: ^other_id}}

    # The call to the session runs after its open, so its Live went out.
    assert [_, _] = Sessions.list_live(core)
    refute_received {:helyx_feed, _pid, _notice}
  end

  test "past max_feed_queue/0, Live notices and Sync replies drop and count", %{core: core} do
    {watcher, dropped} = spawn_watcher(core, [], &full_loop(core, &1, &2))
    {:ok, one} = start_session(core)
    {:ok, _two} = start_session(core)

    # The Live of each open arrives below the bound; fillers bring the queue to max.
    queue = fn -> elem(Process.info(watcher, :message_queue_len), 1) end
    wait_until(fn -> queue.() == 2 end)

    max = Sessions.max_feed_queue()
    for _ <- 1..(max - 2), do: send(watcher, :filler)
    wait_until(fn -> queue.() == max end)

    # One session runs a turn: both its running and idle Lives drop at the bound.
    turn(one, "hi")
    wait_until(fn -> Sessions.dropped(dropped) == 2 end)
    assert queue.() == max

    # One dropped Sync for each of the two sessions strictly above the bound (max + 2).
    for _ <- 1..2, do: send(watcher, :filler)
    wait_until(fn -> queue.() == max + 2 end)
    send(watcher, :sync)
    assert_receive {:synced, :ok}
    wait_until(fn -> Sessions.dropped(dropped) == 4 end)
    assert queue.() == max + 2
    send(watcher, :stop)
  end

  test "sync/1 precedes prompt/ask, reports open ask ids, and clears them once answered" do
    core = start_core([Helyx.Test.Provider, Helyx.Test.Tool.Ask])
    assert {:ok, _dropped} = Sessions.watch(core, [:ask, :ask_end])
    {:ok, %{id: id} = session} = start_session(core, model: "test/ask")
    {:ok, _snapshot, ref} = Session.subscribe(session, answers: true)
    pid = Session.pid(session)
    assert %Live{status: :idle} = next_feed()

    # Both messages go from the test process to the session, so the session
    # handles the sync before it takes the prompt.
    assert :ok = Sessions.sync(core)
    :ok = Session.prompt(session, "go")

    assert %Sync{asks: []} = next_feed()
    assert %Live{status: :running} = next_feed()
    assert %Event{type: :ask, data: %{ask_id: ask_id}} = next_feed()

    assert :ok = Sessions.sync(core)

    assert_receive {:helyx_feed, ^pid,
                    %Sync{live: %Live{id: ^id, status: :running}, asks: [^ask_id]}}

    :ok = Session.answer(session, ask_id, %{"pick" => ["x"]})
    _events = collect_until(:turn_end)

    assert :ok = Sessions.sync(core)
    assert_receive {:helyx_feed, ^pid, %Sync{live: %Live{id: ^id}, asks: []}}
    Process.demonitor(ref, [:flush])
  end

  test "sync/1 skips pre-open state and does not block on a suspended session", %{core: core} do
    assert {:ok, _dropped} = Sessions.watch(core, [])

    state = %State{
      id: "before_open",
      instance_id: nil,
      core: core,
      model: %ModelRef{provider: "test", model: "ok"},
      provider: Helyx.Test.Provider,
      cwd: "/repo"
    }

    assert Feed.reply(state, self()) == state
    refute_received {:helyx_feed, _pid, %Sync{}}

    {:ok, %{id: one_id} = one} = start_session(core)
    {:ok, %{id: two_id} = two} = start_session(core)
    {one_pid, two_pid} = {Session.pid(one), Session.pid(two)}
    assert_receive {:helyx_feed, ^one_pid, %Live{}}
    assert_receive {:helyx_feed, ^two_pid, %Live{}}

    :ok = :sys.suspend(one_pid)
    assert :ok = Sessions.sync(core)

    # The session that runs answers; the one that does not cannot.
    assert_receive {:helyx_feed, ^two_pid, %Sync{live: %Live{id: ^two_id}}}
    refute_received {:helyx_feed, ^one_pid, %Sync{}}

    :ok = :sys.resume(one_pid)
    assert_receive {:helyx_feed, ^one_pid, %Sync{live: %Live{id: ^one_id}}}
  end
end
