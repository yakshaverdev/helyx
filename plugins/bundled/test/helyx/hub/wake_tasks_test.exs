defmodule Helyx.Hub.WakeTasksTest do
  use ExUnit.Case, async: true

  import Helyx.Test.HubWake

  alias Helyx.{Hub, Session, Sessions}
  alias Helyx.Hub.Wake
  alias Helyx.Test.Events
  alias Helyx.Test.WireClient, as: Client

  @moduletag :tmp_dir

  setup context,
    do: serve(context, if(n = context[:max_live], do: [max_live_sessions: n], else: []))

  # Polls inside the Hub process and suspends every spawned Task before its first Hub call.
  defp poll_suspended(hub) do
    test = self()

    :sys.replace_state(hub, fn state ->
      state = Wake.poll(state)
      tasks = for {ref, t} <- state.wake.tasks, do: Map.merge(t, %{pid: t.task.pid, ref: ref})
      Enum.each(tasks, &:erlang.suspend_process(&1.pid))
      send(test, {:polled, tasks})
      state
    end)

    assert_received {:polled, tasks}
    tasks
  end

  defp started(context) do
    {:ok, session} =
      Sessions.start(context.core,
        cwd: File.cwd!(),
        model: "fake/echo",
        permission_mode: :supervised
      )

    session.id
  end

  defp ws(socket, op, params), do: Client.request(socket, "r", op, params)
  defp running?(context, id), do: Session.pid(%Session{id: id, core: context.core}) != nil

  test "runs at most 4 Tasks and at most 1 per session", context do
    sessions = for _ <- 1..5, do: started(context)
    ids = for session <- sessions, do: due(context, context.owner, session)
    second = due(context, context.owner, hd(sessions))
    set(context.hub, hd(ids), next_try_at: 1)
    set(context.hub, second, next_try_at: 2)

    tasks = poll_suspended(context.hub)
    assert length(tasks) == 4
    assert tasks |> Enum.map(& &1.session) |> Enum.uniq() |> length() == 4
    in_hub(context.hub, fn _ -> Enum.each(tasks, &:erlang.resume_process(&1.pid)) end)

    session = %Session{core: context.core, id: hd(sessions)}
    Events.wait_until(fn -> idle?(context.hub) and Events.snapshot(session).turn == nil end)
    poll(context.hub)
    for id <- [second | ids], do: wait_row(context.hub, id, &(&1.last_outcome == "delivered"))
  end

  test "deleting a schedule or expiring its Task kills the Task cleanly", context do
    {ann, socket} = user(context, "ann")
    hub = context.hub

    id1 = due(context, ann, start(socket))
    [t1] = poll_suspended(hub)
    ref1 = Process.monitor(t1.pid)
    assert %{"ok" => true} = ws(socket, "hub.schedules.delete", %{"schedule" => id1})
    refute Process.alive?(t1.pid)
    assert_receive {:DOWN, ^ref1, :process, _, :killed}
    assert row(hub, id1) == nil
    Events.wait_until(fn -> idle?(hub) end)

    stopped = start(socket)
    %{"ok" => true} = ws(socket, "stop", %{"session" => stopped})
    id2 = due(context, ann, stopped)
    [t2] = poll_suspended(hub)
    ref2 = Process.monitor(t2.pid)
    started_row = row(hub, id2)

    send(hub, {:wake_kill, t2.ref})
    assert_receive {:DOWN, ^ref2, :process, _, :killed}
    Events.wait_until(fn -> idle?(hub) end)
    assert row(hub, id2) == started_row
    assert started_row.next_try_at in (now() + 140)..(now() + 150)
    refute running?(context, stopped)
    assert in_hub(hub, &(&1.reserved == %{}))
  end

  @tag max_live: 1
  test "a wake-up at the owner's live session cap retries later", context do
    {ann, socket} = user(context, "ann")
    stopped = start(socket)
    %{"ok" => true} = ws(socket, "stop", %{"session" => stopped})
    _running = start(socket)
    id = due(context, ann, stopped)
    poll(context.hub)

    row = wait_row(context.hub, id, &(&1.next_try_at in (now() + 20)..(now() + 31)))
    assert %{run: 0, last_outcome: nil} = row
    refute running?(context, stopped)
  end

  test "stopping Hub kills in-flight Tasks and pending schedules fire after restart", context do
    [s1, s2] = [started(context), started(context)]
    _inflight = due(context, context.owner, s1)
    [task] = poll_suspended(context.hub)
    ref = Process.monitor(task.pid)

    params = %{"session" => s2, "at" => now() + 600, "prompt" => "after the restart"}
    {:ok, %{id: id}} = Hub.schedule(context.hub, context.owner, params)
    :ok = stop_supervised(Helyx.Transport.WebSocket)
    :ok = stop_supervised(:hub)
    assert_receive {:DOWN, ^ref, :process, _, _reason}

    {:ok, db} = Exqlite.Sqlite3.open(Helyx.Store.db_path(context.data))
    past = now() - 1
    sql = "UPDATE schedules SET at = #{past}, due_at = #{past}, next_try_at = #{past}"
    :ok = Exqlite.Sqlite3.execute(db, sql <> " WHERE id = '#{id}'")
    :ok = Exqlite.Sqlite3.close(db)

    hub = start_supervised!(Supervisor.child_spec({Hub, context.hub_opts}, id: :hub))
    wait_row(hub, id, &(&1.last_outcome == "delivered"))
    assert [{"after the restart", _}] = woken(context.core, s2)
  end
end
