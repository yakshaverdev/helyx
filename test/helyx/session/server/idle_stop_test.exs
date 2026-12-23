defmodule Helyx.Session.Server.IdleStopTest do
  # The idle stop of a session (docs/features/idle-unload.md): a session
  # that no one watches and that has no work stops with `{:shutdown, :idle}`
  # and resumes from its file; subscribers, open asks, queued work, live
  # background runs, missing files, and `nil` hold it.
  #
  # Tests that need the session live start Core without `:idle_stop_ms` and
  # arm the timer only when ready (`Helyx.Test.Idle`).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.Idle
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Message, Session}
  alias Helyx.Session.Server.{Flow, IdleStop}

  @moduletag :tmp_dir

  test "unwatched idle session stops with {:shutdown, :idle}, resumes, and re-arms on subscribe/attach",
       %{tmp_dir: dir} do
    core = start_core([Helyx.Test.Provider], sessions_dir: dir)
    {:ok, session} = start(core, [])
    watcher = watch(session)

    :ok = Session.prompt(session, "hello")
    collect_until(:turn_end)

    set_idle(session)
    {pid, ref} = monitor(session)
    send(watcher, :stop)

    assert down({pid, ref}) == {:shutdown, :idle}
    assert Session.end_reason({:shutdown, :idle}) == :stopped
    assert Helyx.Sessions.list_live(core) == []

    await(
      fn -> Registry.lookup(Helyx.Core.sessions_registry(core), session.id) == [] end,
      "the session entry to leave the registry"
    )

    assert {:ok, resumed, _origin} = Helyx.Sessions.resume(core, id: session.id)
    assert resumed.id == session.id
    {:ok, snapshot, _ref} = Session.subscribe(resumed)
    assert Enum.map(snapshot.messages, &Message.text/1) == ["hello", "ok"]

    # Subscribing cancels an armed timer; unsubscribing re-arms it.
    {:ok, sub_session} = start(core, [])
    quiet(sub_session, 60_000)
    sub_watcher = watch(sub_session)
    assert state(sub_session).idle_stop == nil

    set_idle(sub_session)
    sub_mon = monitor(sub_session)
    send(sub_watcher, :stop)
    assert down(sub_mon) == {:shutdown, :idle}

    # Attaching via resume re-arms the full wait with a fresh timer ref.
    attach_core = start_core([Helyx.Test.Provider], sessions_dir: dir, idle_stop_ms: 60_000)
    {:ok, attach_session} = start(attach_core, [])
    before = state(attach_session).idle_stop

    assert {:ok, ^attach_session, :attached} =
             Helyx.Sessions.resume(attach_core, id: attach_session.id)

    after_attach = state(attach_session).idle_stop
    assert is_reference(after_attach) and after_attach != before
  end

  test "active turn, queued follow-up, and live background run hold the session until done",
       %{tmp_dir: dir} do
    core = start_core([Helyx.Test.Provider, Helyx.Test.Tool.Background], sessions_dir: dir)

    # Prompt before timer fires cancels it; turn end stops the session.
    gate = Helyx.Test.Gate.open()
    {:ok, gated} = start(core, model: "test/gate." <> gate)
    quiet(gated, 60_000)
    :ok = Session.prompt(gated, "hello")
    assert_receive {:waiting, run}
    assert %{phase: %{turn: _turn}, idle_stop: nil} = state(gated)

    set_idle(gated)
    gated_mon = monitor(gated)
    send(run, :go)
    assert down(gated_mon) == {:shutdown, :idle}

    # Queued follow-up holds the session until aborted.
    {:ok, queued} = start(core, model: "test/gate." <> gate)
    q_watcher = watch(queued)
    :ok = Session.prompt(queued, "go")
    assert_receive {:waiting, _q_run}
    :ok = Session.follow_up(queued, "next")
    assert %{phase: %{turn: _turn}, idle_stop: nil, queue: %{follow_ups: [_]}} = state(queued)

    :ok = Session.abort(queued)
    aborted = collect_until(:turn_end)
    [%{messages: [dropped]}] = of_type(aborted, :queue_dropped)
    assert Message.text(dropped) == "next"

    set_idle(queued)
    q_mon = monitor(queued)
    send(q_watcher, :stop)
    assert down(q_mon) == {:shutdown, :idle}

    # Live background run holds the session after unwatch; its end arms the timer.
    {:ok, bg} = start(core, model: "test/bg." <> gate)
    bg_watcher = watch(bg)
    :ok = Session.prompt(bg, "hello")
    assert_receive {:waiting, bg_run}
    collect_until(:turn_end)

    unwatch(bg_watcher, bg)
    assert %{phase: %Flow.Idle{}, idle_stop: nil, queue: %{ends: %{running: 1}}} = state(bg)

    set_idle(bg)
    bg_mon = monitor(bg)
    send(bg_run, :go)
    assert down(bg_mon) == {:shutdown, :idle}
  end

  test "subscriber, open ask, no-file session, and nil idle_stop_ms prevent unloading",
       %{tmp_dir: dir} do
    file_core = start_core([Helyx.Test.Provider, Helyx.Test.Tool.Ask], sessions_dir: dir)
    no_file_core = start_core([Helyx.Test.Provider], idle_stop_ms: idle_ms())

    # 1. Subscriber holds the session.
    {:ok, sub_session} = start(file_core, [])
    sub_watcher = watch(sub_session)
    set_idle(sub_session)
    send(Session.pid(sub_session), {:unsubscribe, self()})
    assert state(sub_session).idle_stop == nil

    # 2. Open ask holds the session.
    {:ok, ask_session} = start(file_core, model: "test/ask")
    ask_watcher = watch(ask_session, answers: true)
    :ok = Session.prompt(ask_session, "go")
    assert %Event{data: %{ask_id: ask_id}} = List.last(collect_until(:ask))
    set_idle(ask_session)
    send(Session.pid(ask_session), {:unsubscribe, self()})
    assert state(ask_session).idle_stop == nil

    # 3. Session without a file never unloads.
    {:ok, no_file_session} = start(no_file_core, [])

    # 4. nil idle_stop_ms disables unloading.
    {:ok, nil_session} = start(file_core, [])
    :ok = Session.prompt(nil_session, "hello")

    # Wait once for all four hold invariants.
    Process.sleep(idle_ms() + load_ms())

    assert is_pid(Session.pid(sub_session)) and state(sub_session).idle_stop == nil
    assert is_pid(sub_watcher)
    assert is_pid(Session.pid(ask_session)) and state(ask_session).idle_stop == nil
    assert %{save: :never, idle_stop: nil} = state(no_file_session)
    assert is_pid(Session.pid(no_file_session))
    assert %{deadline_ms: %{idle_stop: nil}, idle_stop: nil} = state(nil_session)
    assert is_pid(Session.pid(nil_session))

    # Answering the ask ends the turn, then unsubscribing lets the session unload.
    :ok = Session.answer(ask_session, ask_id, %{"q" => "one"})
    assert [%{outcome: :done}] = of_type(collect_until(:turn_end), :turn_end)

    ask_mon = monitor(ask_session)
    send(ask_watcher, :stop)
    assert down(ask_mon) == {:shutdown, :idle}
  end

  test "validates idle_stop_ms option bounds on Core start", %{tmp_dir: dir} do
    max = IdleStop.max_ms()

    for ms <- [max, max - 1] do
      core = start_core([Helyx.Test.Provider], sessions_dir: dir, idle_stop_ms: ms)
      assert Helyx.Core.config(core, :idle_stop_ms) == ms
      {:ok, session} = start(core, [])
      assert state(session).idle_stop != nil
    end

    min_core = start_core([Helyx.Test.Provider], idle_stop_ms: 1)
    assert Helyx.Core.config(min_core, :idle_stop_ms) == 1

    for bad <- [0, -1, 1.5, "100", :never, max + 1] do
      assert {:error, {:invalid_option, :idle_stop_ms}} =
               Helyx.Core.start_link(
                 name: :"core_#{System.unique_integer([:positive])}",
                 plugins: [Helyx.Test.Provider],
                 idle_stop_ms: bad
               )
    end
  end
end
