defmodule Helyx.Hub.WakeTasksTest do
  use ExUnit.Case, async: true

  import Helyx.Test.HubWake

  alias Helyx.{Hub, Session, Sessions}
  alias Helyx.Hub.Wake
  alias Helyx.Test.Events
  alias Helyx.Test.WireClient, as: Client

  @moduletag :tmp_dir

  setup context, do: serve(context)

  # Polls inside the Wake process and gates every spawned Task before its first write.
  defp poll_suspended(hub) do
    test = self()
    wake = Hub.wake(hub)

    :sys.replace_state(wake, fn state ->
      orig = state.deliver

      gated = fn h, c, d, r ->
        send(test, {:delivery_gated, self()})

        receive do
          :go -> orig.(h, c, d, r)
        end
      end

      state = Wake.poll(%{state | deliver: gated})
      tasks = for {ref, t} <- state.tasks, do: Map.merge(t, %{pid: t.task.pid, ref: ref})
      send(test, {:polled, tasks})
      %{state | deliver: orig}
    end)

    assert_received {:polled, tasks}
    for %{pid: pid} <- tasks, do: assert_receive({:delivery_gated, ^pid}, 2_000)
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
    ids = for session <- sessions, do: due(context, session)
    second = due(context, hd(sessions))
    set(context.hub, hd(ids), next_try_at: 1)
    set(context.hub, second, next_try_at: 2)

    tasks = poll_suspended(context.hub)
    assert length(tasks) == 4
    assert tasks |> Enum.map(& &1.session) |> Enum.uniq() |> length() == 4

    Enum.each(tasks, &send(&1.pid, :go))

    session = %Session{core: context.core, id: hd(sessions)}
    Events.wait_until(fn -> idle?(context.hub) and Events.snapshot(session).turn == nil end)
    poll(context.hub)
    for id <- [second | ids], do: wait_row(context.hub, id, &(&1.last_outcome == "delivered"))
  end

  test "deleting a schedule or expiring its Task kills the Task cleanly", context do
    socket = open(context)
    hub = context.hub

    id1 = due(context, start(socket))
    [t1] = poll_suspended(hub)
    ref1 = Process.monitor(t1.pid)
    assert %{"ok" => true} = ws(socket, "hub.schedules.delete", %{"schedule" => id1})
    refute Process.alive?(t1.pid)
    assert_receive {:DOWN, ^ref1, :process, _, :killed}
    assert row(hub, id1) == nil
    Events.wait_until(fn -> idle?(hub) end)

    stopped = start(socket)
    %{"ok" => true} = ws(socket, "stop", %{"session" => stopped})
    id2 = due(context, stopped)
    [t2] = poll_suspended(hub)
    ref2 = Process.monitor(t2.pid)
    started_row = row(hub, id2)

    send(Hub.wake(hub), {:wake_kill, t2.ref})
    assert_receive {:DOWN, ^ref2, :process, _, :killed}
    Events.wait_until(fn -> idle?(hub) end)
    assert row(hub, id2) == started_row
    assert started_row.next_try_at in (now() + 140)..(now() + 150)
    refute running?(context, stopped)

    # Killing the delete caller while Store is blocked still cancels the delivery Task.
    store = Process.whereis(Helyx.Core.store(context.core))
    id3 = due(context, start(socket))
    [t3] = poll_suspended(hub)
    ref3 = Process.monitor(t3.pid)
    :erlang.suspend_process(store)

    try do
      caller = spawn(fn -> Hub.delete_schedule(hub, id3) end)
      Events.wait_until(fn -> elem(Process.info(store, :message_queue_len), 1) >= 1 end)
      Process.exit(caller, :kill)
    after
      :erlang.resume_process(store)
    end

    assert_receive {:DOWN, ^ref3, :process, _, :killed}, 2_000
    assert row(hub, id3) == nil
    Events.wait_until(fn -> idle?(hub) end)

    # Same atomicity for subscription delete.
    s_sub = start(socket)

    {:ok, %{subscription: sub}} =
      Hub.subscribe(hub, %{"session" => s_sub, "prompt" => "hook: {{payload}}", "label" => "hook"})

    now_s = now()

    delivery = %{
      id: "del_sub_kill",
      session_id: s_sub,
      prompt: "hi",
      at: now_s - 1,
      every: nil,
      run: 0,
      delivery_id: "del_sub_kill",
      due_at: now_s - 1,
      next_try_at: now_s - 1,
      last_at: nil,
      last_outcome: nil,
      created_at: now_s,
      subscription_id: sub.id
    }

    :ok =
      Helyx.Hub.Store.SQLite.put_delivery(
        Helyx.Core.store(context.core),
        delivery,
        16,
        60,
        3_600,
        now_s,
        :infinity
      )

    [t4] = poll_suspended(hub)
    ref4 = Process.monitor(t4.pid)
    :erlang.suspend_process(store)

    try do
      caller = spawn(fn -> Hub.unsubscribe(hub, sub.id) end)
      Events.wait_until(fn -> elem(Process.info(store, :message_queue_len), 1) >= 1 end)
      Process.exit(caller, :kill)
    after
      :erlang.resume_process(store)
    end

    assert_receive {:DOWN, ^ref4, :process, _, :killed}, 2_000
    assert row(hub, delivery.id) == nil
    Events.wait_until(fn -> idle?(hub) end)
  end

  test "stopping Hub kills in-flight Tasks and pending schedules fire after restart", context do
    [s1, s2] = [started(context), started(context)]
    _inflight = due(context, s1)
    [task] = poll_suspended(context.hub)
    ref = Process.monitor(task.pid)

    params = %{"session" => s2, "at" => now() + 600, "prompt" => "after the restart"}
    {:ok, %{id: id}} = Hub.schedule(context.hub, params)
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
