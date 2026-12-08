defmodule Helyx.Session.OpenTest do
  # The open of a session file (#579, #605, #665, #683, #718,
  # docs/features/session-lock.md). A second Core in the node takes the place
  # of a second OS process: each Core takes the lock of its data folder.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.Session
  alias Helyx.Test.UnsavedSession

  @moduletag :tmp_dir

  setup :start_core

  defp turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp open_saved(core, dir) do
    {:ok, session} = Session.start(core, model: "test/ok", sessions_dir: dir)
    {:ok, _, _} = Session.subscribe(session)
    turn(session, "hi")
    session
  end

  # The notice of a loss before the first subscribe reaches no client; the
  # snapshot tells the later client.
  test "the snapshot says whether the session saves", %{core: core, tmp_dir: dir} do
    {:ok, held} = Session.start(core, model: "test/ok", sessions_dir: dir)
    assert {:ok, %{persisting: true}, _ref} = Session.subscribe(held)

    {:ok, memory} = Session.start(core, model: "test/ok")
    assert {:ok, %{persisting: false}, _ref} = Session.subscribe(memory)

    {:ok, session} = Session.start(core, model: "test/ok", sessions_dir: dir)
    UnsavedSession.stop_saving(session)
    assert {:ok, %{persisting: false}, _ref} = Session.subscribe(session)
  end

  test "a resume that fails leaves no session and changes nothing", %{core: core, tmp_dir: dir} do
    {:ok, session} = Session.start(core, model: "test/ok", sessions_dir: dir)
    {:ok, _, _} = Session.subscribe(session)
    turn(session, "hi")
    stop_session(session, &GenServer.stop/1)
    store = Helyx.Core.store(core)

    :ok =
      Helyx.Store.execute(store, "UPDATE sessions SET model = 'gone/ok' WHERE id = ?1", [
        session.id
      ])

    before = Helyx.Test.SessionFile.entries(core, session.id)

    assert {:error, {:unknown_provider, "gone"}} =
             Session.resume(core, sessions_dir: dir, id: session.id)

    assert Helyx.Test.SessionFile.entries(core, session.id) == before
    assert Session.pid(session) == nil
  end

  # Holds the start request of `open` in the mailbox of the suspended
  # session supervisor.
  defp park_start(core, open) do
    sup = Process.whereis(Helyx.Core.session_supervisor(core))
    :ok = :sys.suspend(sup)
    {caller, ref} = spawn_monitor(open)

    await(
      fn -> Process.info(sup, :message_queue_len) == {:message_queue_len, 1} end,
      "the start request to reach the supervisor"
    )

    {sup, caller, ref}
  end

  # A stopped session whose resume waits in the supervisor, with its caller killed.
  defp park_resume_and_kill_caller(core, dir) do
    session = open_saved(core, dir)
    stop_session(session, &GenServer.stop/1)
    resume = fn -> Session.resume(core, sessions_dir: dir, id: session.id) end
    {sup, caller, ref} = park_start(core, resume)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    {session, sup}
  end

  # A start request that never reaches the supervisor writes nothing.
  test "a start request that exits writes nothing", %{core: core, tmp_dir: dir} do
    {sup, caller, ref} =
      park_start(core, fn -> Session.start(core, model: "test/ok", sessions_dir: dir) end)

    Process.exit(sup, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, {:killed, _call}}
    assert {:ok, []} = Helyx.Store.list_sessions(Helyx.Core.store(core))
  end

  test "a caller killed during its start request leaves no session", %{
    core: core,
    tmp_dir: dir
  } do
    {session, sup} = park_resume_and_kill_caller(core, dir)
    Process.exit(sup, :kill)

    assert Session.pid(session) == nil
    assert {:ok, _} = Helyx.Store.find(Helyx.Core.store(core), session.id)
  end

  # The arguments of `Helyx.Session.Server.start/3` for a new session whose
  # open function a test gives.
  defp start_args(core) do
    id = Helyx.Session.Id.new()
    {:ok, ref} = Helyx.ModelRef.parse("test/ok")
    {:ok, provider} = Helyx.Provider.find(core, ref.provider)
    {:ok, tools} = Helyx.Tool.specs(core)

    state = %Helyx.Session.Server.State{
      id: id,
      core: core,
      model: ref,
      provider: provider,
      cwd: File.cwd!()
    }

    {state, tools}
  end

  # Starts, in a new caller, a session whose open waits until the test sends
  # `:go`. `bounds` sets fields of the state, such as `deadline_ms`.
  defp start_held(core, bounds \\ []) do
    test = self()
    {state, tools} = start_args(core)
    state = struct!(state, bounds)

    open = fn state ->
      send(test, {:in_open, self()})

      receive do
        :go -> {:ok, state}
      end
    end

    {caller, _ref} =
      spawn_monitor(fn ->
        send(
          test,
          {:started,
           Helyx.Session.Server.start(state, {tools, Helyx.Tool.concurrent(tools), []}, open)}
        )
      end)

    assert_receive {:in_open, pid}
    {caller, pid}
  end

  # The deadline of the open kills the session process (#665). The rest is
  # the margin for load, so the open is reached (#718).
  @load_open_ms 2_000

  @tag :slow
  test "an open past its deadline gives :open_timeout, and no session is left", %{core: core} do
    {_caller, pid} =
      start_held(core,
        deadline_ms: %{open: @load_open_ms, prepare: Session.Server.State.prepare_ms()}
      )

    assert_receive {:started, {:error, :open_timeout}}
    refute Process.alive?(pid)
  end

  # A `receive` waits at most 4,294,967,295 ms; a longer deadline would
  # crash the process that kills. The session monitors it from the arm on.
  test "a deadline past the longest wait keeps its kill", %{core: core} do
    {caller, pid} =
      start_held(core, deadline_ms: %{open: 5_000_000_000, prepare: 1_000})

    # The caller watches the session too (`await_open/3`). The process that
    # kills sets its monitor after its start, so the test waits for it.
    wait_until(fn ->
      {:monitored_by, watchers} = Process.info(pid, :monitored_by)
      Enum.any?(watchers, &(is_pid(&1) and &1 != caller and Process.alive?(&1)))
    end)

    send(pid, :go)
    assert_receive {:started, {:ok, %Session{}, _}}
  end

  @tag :slow
  test "a caller that ends during an open past its deadline leaves no session", %{core: core} do
    {caller, pid} =
      start_held(core,
        deadline_ms: %{open: @load_open_ms, prepare: Session.Server.State.prepare_ms()}
      )

    ref = Process.monitor(pid)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, _, :process, ^caller, :killed}

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  # The open runs in the session process after the supervisor started it,
  # so a slow open holds no other start of the Core (#605).
  test "a start does not wait for the open of another session", %{core: core, tmp_dir: dir} do
    {caller, pid} = start_held(core)

    other = Task.async(fn -> Session.start(core, model: "test/ok", sessions_dir: dir) end)
    assert {:ok, _} = Task.await(other, Helyx.Test.Events.wait_ms())

    send(pid, :go)
    assert_receive {:started, {:ok, %Session{}, _}}
    assert_receive {:DOWN, _ref, :process, ^caller, :normal}
  end

  test "a caller that ends during its open leaves no session", %{core: core} do
    {caller, pid} = start_held(core)
    ref = Process.monitor(pid)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, _, :process, ^caller, :killed}

    # The session checks for its `:DOWN` of the caller once, after the open.
    await_down(pid, caller, "the session to get the end of its caller")

    send(pid, :go)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
  end

  # The start request reaches the supervisor after its caller ended, so the
  # session gets no go and runs no open.
  test "a caller killed before its start reaches the supervisor leaves no session", %{
    core: core,
    tmp_dir: dir
  } do
    {session, sup} = park_resume_and_kill_caller(core, dir)
    before = Helyx.Test.SessionFile.entries(core, session.id)
    :ok = :sys.resume(sup)
    # This call waits behind the parked start, so the session process exists
    # after it until it sees its caller gone.
    _ = :sys.get_state(sup)
    await(fn -> Session.pid(session) == nil end, "the session to stop")

    assert Helyx.Test.SessionFile.entries(core, session.id) == before
  end

  # The caller monitors the session before the go, so a crash of the open
  # reaches it with its reason, not `:noproc`.
  @tag capture_log: true
  test "an open that raises gives the crash as an error", %{core: core} do
    {state, tools} = start_args(core)
    open = fn _state -> raise "open" end

    assert {:error, {%RuntimeError{message: "open"}, [_ | _]}} =
             Helyx.Session.Server.start(state, {tools, Helyx.Tool.concurrent(tools), []}, open)
  end
end
