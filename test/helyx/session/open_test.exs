defmodule Helyx.Session.OpenTest do
  # The open of a session file (#579, #605, #665, #683, #718,
  # docs/features/session-lock.md). A second Core in the node takes the place
  # of a second OS process: each Core takes the lock of its data folder.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Core, ModelRef, Provider, Session, Store, Tool}
  alias Helyx.Session.{Id, Server}
  alias Helyx.Test.{Events, SessionFile, UnsavedSession}

  @moduletag :tmp_dir

  setup :start_core

  # Deadline kills the session process (#665); rest is load margin (#718).
  @load_open_ms 2_000

  # Loss notice before first subscribe reaches no client; snapshot tells later clients.
  test "snapshot flags persistence and failed resume is clean", %{core: core, tmp_dir: dir} do
    {:ok, held} = Session.start(core, model: "test/ok", sessions_dir: dir)
    assert snapshot(held).persisting == true
    stop_session(held, &GenServer.stop/1)
    {:ok, memory} = Session.start(core, model: "test/ok")
    assert snapshot(memory).persisting == false
    {:ok, unsaved} = Session.start(core, model: "test/ok", sessions_dir: dir)
    UnsavedSession.stop_saving(unsaved)
    assert snapshot(unsaved).persisting == false

    session = create_stopped_session(core, dir)
    sql = "UPDATE sessions SET model = 'gone/ok' WHERE id = ?1"
    :ok = Store.execute(Core.store(core), sql, [session.id])
    before = SessionFile.entries(core, session.id)
    res = Session.resume(core, sessions_dir: dir, id: session.id)
    assert {:error, {:unknown_provider, "gone"}} = res
    assert SessionFile.entries(core, session.id) == before
    assert Session.pid(session) == nil
  end

  test "parked start and resume clean up on caller or sup exit", %{core: core, tmp_dir: dir} do
    # A start request that never reaches the supervisor writes nothing.
    start = fn -> Session.start(core, model: "test/ok", sessions_dir: dir) end
    {sup, caller, ref} = park_start(core, start)
    Process.exit(sup, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, {:killed, _call}}
    assert {:ok, []} = Helyx.DB.all(Core.store(core), "SELECT id FROM sessions")
    await(fn -> Process.whereis(Core.session_supervisor(core)) not in [nil, sup] end, "restart")

    session = create_stopped_session(core, dir)
    before = SessionFile.entries(core, session.id)

    # Caller ends before start reaches supervisor: session gets no go and runs no open.
    sup = park_killed_resume(core, dir, session.id)
    :ok = :sys.resume(sup)
    # Waits behind parked start so session exists until it observes its caller gone.
    _ = :sys.get_state(sup)
    await(fn -> Session.pid(session) == nil end, "the session to stop")
    assert SessionFile.entries(core, session.id) == before

    # Caller killed during parked resume and supervisor killed: no session, row kept.
    sup = park_killed_resume(core, dir, session.id)
    sup_ref = Process.monitor(sup)
    Process.exit(sup, :kill)
    assert_receive {:DOWN, ^sup_ref, :process, ^sup, :killed}
    assert Session.pid(session) == nil
    assert {:ok, _} = Store.find(Core.store(core), session.id)
  end

  test "open runs concurrently, keeps long killer, handles death", %{core: core, tmp_dir: dir} do
    # `receive` caps at 4,294,967,295 ms; longer deadlines keep a live killer monitor.
    {caller, ref, pid} = start_held(core, %{open: 5_000_000_000, prepare: 1_000})

    # Killer monitors the session after start; wait for a live watcher besides caller.
    wait_until(fn ->
      {:monitored_by, watchers} = Process.info(pid, :monitored_by)
      Enum.any?(watchers, &(is_pid(&1) and &1 != caller and Process.alive?(&1)))
    end)

    # Open runs inside the session process so a slow open does not block other starts (#605).
    other = Task.async(fn -> Session.start(core, model: "test/ok", sessions_dir: dir) end)
    assert {:ok, _} = Task.await(other, Events.wait_ms())
    send(pid, :go)
    assert_receive {:started, ^caller, {:ok, %Session{}, _}}
    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}

    {caller2, ref2, pid2} = start_held(core)
    pid2_ref = Process.monitor(pid2)
    Process.exit(caller2, :kill)
    assert_receive {:DOWN, ^ref2, :process, ^caller2, :killed}
    # Session checks for its `:DOWN` of the caller once, after open returns.
    await_down(pid2, caller2, "the session to get the end of its caller")
    send(pid2, :go)
    assert_receive {:DOWN, ^pid2_ref, :process, ^pid2, :normal}
  end

  @tag :slow
  test "open past deadline times out and kills session if caller dies", %{core: core} do
    bounds = %{open: @load_open_ms, prepare: Server.State.prepare_ms()}
    {caller1, ref1, pid1} = start_held(core, bounds)
    {caller2, ref2, pid2} = start_held(core, bounds)
    pid2_ref = Process.monitor(pid2)
    Process.exit(caller2, :kill)
    assert_receive {:DOWN, ^ref2, :process, ^caller2, :killed}
    assert_receive {:started, ^caller1, {:error, :open_timeout}}
    assert_receive {:DOWN, ^ref1, :process, ^caller1, :normal}
    refute Process.alive?(pid1)
    assert_receive {:DOWN, ^pid2_ref, :process, ^pid2, :killed}
  end

  # Caller monitors session before go, so an open crash reaches it, not `:noproc`.
  @tag capture_log: true
  test "an open that raises gives the crash as an error", %{core: core} do
    {state, tools} = start_args(core)
    res = Server.start(state, tools, fn _ -> raise "open" end)
    assert {:error, {%RuntimeError{message: "open"}, [_ | _]}} = res
  end

  test "live sessions and their hands carry distinct opaque OTP process labels",
       %{core: core, tmp_dir: dir} do
    secret_dir = Path.join(dir, "secret-project-path")
    File.mkdir_p!(secret_dir)
    {:ok, s1} = Session.start(core, model: "test/ok", cwd: secret_dir)
    {:ok, s2} = Session.start(core, model: "test/ok", cwd: secret_dir)

    children =
      for {:undefined, pid, :worker, _} <-
            DynamicSupervisor.which_children(Core.session_supervisor(core)),
          do: {pid, :proc_lib.get_label(pid)}

    p1 = Session.pid(s1)
    p2 = Session.pid(s2)
    assert {p1, {Helyx.Session.Server, s1.id}} in children
    assert {p2, {Helyx.Session.Server, s2.id}} in children
    assert Process.info(p1, :label) == {:label, {Helyx.Session.Server, s1.id}}
    assert Process.info(p1, :registered_name) == {:registered_name, []}

    for {session, pid} <- [{s1, p1}, {s2, p2}] do
      {:links, links} = Process.info(pid, :links)
      hands_labels = for link <- links, is_pid(link), do: :proc_lib.get_label(link)
      assert {Helyx.Session.Hands, session.id} in hands_labels
    end
  end

  defp create_stopped_session(core, dir) do
    {:ok, session} = Session.start(core, model: "test/ok", sessions_dir: dir)
    {:ok, _, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "hi")
    collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
    session
  end

  # Holds the start request of `open` in the mailbox of the suspended supervisor.
  defp park_start(core, open) do
    sup = Process.whereis(Core.session_supervisor(core))
    await(fn -> DynamicSupervisor.count_children(sup).active == 0 end, "supervisor child drop")
    :ok = :sys.suspend(sup)
    {caller, ref} = spawn_monitor(open)
    q = fn -> Process.info(sup, :message_queue_len) == {:message_queue_len, 1} end
    await(q, "the start request to reach the supervisor")
    {sup, caller, ref}
  end

  defp park_killed_resume(core, dir, id) do
    resume = fn -> Session.resume(core, sessions_dir: dir, id: id) end
    {sup, caller, ref} = park_start(core, resume)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    sup
  end

  defp start_args(core) do
    {:ok, ref} = ModelRef.parse("test/ok")
    {:ok, provider} = Provider.find(core, ref.provider)
    {:ok, tools} = Tool.specs(core)

    state = %Server.State{
      id: Id.new(),
      core: core,
      cwd: File.cwd!(),
      model: ref,
      provider: provider
    }

    {state, {tools, Tool.concurrent(tools), []}}
  end

  # Starts a session whose open waits for `:go`; `deadlines` merges into `state.deadline_ms`.
  defp start_held(core, deadlines \\ %{}) do
    test = self()
    {state, tools} = start_args(core)
    state = %{state | deadline_ms: Map.merge(state.deadline_ms, deadlines)}

    open = fn state ->
      send(test, {:in_open, self()})

      receive do
        :go -> {:ok, state}
      end
    end

    run = fn -> send(test, {:started, self(), Server.start(state, tools, open)}) end
    {caller, ref} = spawn_monitor(run)
    assert_receive {:in_open, pid}
    {caller, ref, pid}
  end
end
