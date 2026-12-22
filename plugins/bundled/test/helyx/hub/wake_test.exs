defmodule Helyx.Hub.WakeTest do
  use ExUnit.Case, async: true

  import Helyx.Test.HubWake

  alias Helyx.{Hub, Session, Sessions}
  alias Helyx.Hub.Live
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Test.WireClient, as: Client

  @moduletag :tmp_dir

  setup context, do: serve(context)

  defp start_session(context, opts \\ []) do
    merged = Keyword.merge([cwd: File.cwd!(), model: "fake/echo"], opts)
    {:ok, s} = Sessions.start(context.core, merged)
    s
  end

  defp hub_start(context, mode) do
    opts = [cwd: File.cwd!(), model: "fake/echo", permission_mode: mode]
    {:ok, s} = Hub.start_session(context.hub, context.owner, opts)
    s
  end

  defp ws(socket, op, params), do: Client.request(socket, "r", op, params)
  defp rewind(hub, id, at), do: set(hub, id, at: at, due_at: at, next_try_at: at)
  defp settled_row(hub, id), do: wait_row(hub, id, &(&1.last_outcome != nil))

  defp deliver(context, id) do
    poll(context.hub)
    wait_row(context.hub, id, &(&1.last_outcome == "delivered"))
  end

  defp settled?(core, id) do
    snap = Events.snapshot(%Session{id: id, core: core})
    snap.turn == nil and length(snap.messages) >= 2
  end

  test "wake delivers one-shot and recurring schedules with product origins", context do
    s1 = start_session(context)
    once = due(context, context.owner, s1.id)
    row = deliver(context, once)
    assert %{run: 1, delivery_id: nil, due_at: nil, next_try_at: nil, last_at: at} = row
    assert is_integer(at)
    assert [{"wake up", origin}] = woken(context.core, s1.id)
    assert byte_size(origin) == 12 and origin != once
    Events.wait_until(fn -> idle?(context.hub) end)
    poll(context.hub)
    assert idle?(context.hub) and length(woken(context.core, s1.id)) == 1

    s2 = start_session(context)
    rec = due(context, context.owner, s2.id, %{"every" => 300})
    %{at: start_at, delivery_id: first} = row(context.hub, rec)
    poll(context.hub)
    r1 = wait_row(context.hub, rec, &(&1.run == 1 and &1.last_outcome == "delivered"))
    assert %{at: next, due_at: next, next_try_at: next, delivery_id: second} = r1
    assert next == start_at + 300 and second != first

    Events.wait_until(fn -> idle?(context.hub) and settled?(context.core, s2.id) end)
    rewind(context.hub, rec, now() - 1)
    poll(context.hub)
    wait_row(context.hub, rec, &(&1.run == 2 and &1.last_outcome == "delivered"))
    assert [{"wake up", ^first}, {"wake up", ^second}] = woken(context.core, s2.id)
    refute String.contains?(first <> second, rec)
  end

  test "a wake-up past its life is missed and skips multiple periods in one step", context do
    session = start_session(context)
    old = now() - 3_600 - 10 * 300
    once = due(context, context.owner, session.id)
    every = due(context, context.owner, session.id, %{"every" => 300})
    rewind(context.hub, once, old)
    rewind(context.hub, every, old)
    poll(context.hub)

    assert %{last_outcome: "missed", delivery_id: nil, run: 1} = settled_row(context.hub, once)
    missed = settled_row(context.hub, every)
    assert %{last_outcome: "missed", at: next, run: 1, next_try_at: next} = missed
    assert next > now() - 1 and rem(next - old, 300) == 0 and next - 300 <= now()
    assert woken(context.core, session.id) == []
  end

  test "wake resumes stopped sessions and refuses unowned or missing sessions", context do
    {ann, socket} = user(context, "ann")

    resumed = start(socket)
    %{"ok" => true} = ws(socket, "stop", %{"session" => resumed})
    deliver(context, due(context, ann, resumed, %{"prompt" => String.duplicate("é", 600)}))
    assert Session.pid(%Session{id: resumed, core: context.core})
    assert in_hub(context.hub, &Live.running?(&1, resumed))
    {:ok, record} = in_hub(context.hub, & &1.store.record(&1.db, resumed))
    assert record.prompt == String.duplicate("é", 512)

    unowned = start(socket)
    id1 = due(context, ann, unowned, %{"every" => 300})
    %{"ok" => true} = ws(socket, "hub.records.delete", %{"session" => unowned})
    poll(context.hub)
    refused = settled_row(context.hub, id1)
    assert %{last_outcome: "refused", delivery_id: nil, next_try_at: nil} = refused
    assert woken(context.core, unowned) == []

    gone = start(socket)
    %{"ok" => true} = ws(socket, "stop", %{"session" => gone})
    id2 = due(context, ann, gone)
    {:ok, db} = Exqlite.Sqlite3.open(Helyx.Store.db_path(context.data))
    :ok = Exqlite.Sqlite3.execute(db, "DELETE FROM sessions WHERE id = '#{gone}'")
    :ok = Exqlite.Sqlite3.close(db)
    poll(context.hub)
    assert %{last_outcome: "refused"} = settled_row(context.hub, id2)
    assert in_hub(context.hub, & &1.store.record(&1.db, gone)) == {:error, :not_found}
    resp = ws(socket, "hub.records.get", %{"session" => gone})
    assert %{"error" => %{"code" => "session_not_found"}} = resp
  end

  test "a running turn defers the wake-up without sending to the session", context do
    name = :"wake_block_#{System.unique_integer([:positive])}"
    Process.register(self(), name)
    call = %ToolCall{id: "c1", name: "block", arguments: %{"to" => Atom.to_string(name)}}
    :ok = Fake.script(context.core, "blocker", [[call]])
    session = start_session(context, model: "fake/blocker")
    :ok = Session.prompt(session, "go")
    assert_receive {:blocked, _}

    id = due(context, context.owner, session.id)
    before = row(context.hub, id)
    poll(context.hub)
    row = wait_row(context.hub, id, &(&1.next_try_at in (now() + 20)..(now() + 31)))
    assert Map.drop(row, [:next_try_at]) == Map.drop(before, [:next_try_at])
    assert woken(context.core, session.id) == []
    :ok = Session.abort(session)
  end

  test "wake_decide and wake_outcome enforce stale, missed, retry, and refused transitions",
       context do
    sid = start_session(context).id
    {hub, owner} = {context.hub, context.owner}

    stale = row(hub, due(context, owner, sid))
    shifted = %{stale | next_try_at: stale.next_try_at + 1}
    assert Hub.call(hub, {:wake_decide, shifted}) == {:error, :stale}
    assert row(hub, stale.id) == stale

    missed_id = due(context, owner, sid, %{"every" => 300})
    set(hub, missed_id, due_at: now() - 3_600, next_try_at: now() + 150)
    missed = row(hub, missed_id)
    assert Hub.call(hub, {:wake_decide, missed}) == {:error, :missed}
    assert %{last_outcome: "missed", run: 1, at: next} = row(hub, missed_id)
    assert next > missed.at and woken(context.core, sid) == []

    # Post-decide retry and refusal write against the post-decide row (`run + 1`).
    r1 = row(hub, due(context, owner, sid))
    :ok = Hub.call(hub, {:wake_decide, r1})
    assert %{run: run1, last_outcome: "unconfirmed"} = row(hub, r1.id)
    assert run1 == r1.run + 1
    :ok = Hub.call(hub, {:wake_outcome, r1, :back})
    assert %{run: back, next_try_at: retry_at} = row(hub, r1.id)
    assert back == r1.run and retry_at > now()

    r2 = row(hub, due(context, owner, sid))
    :ok = Hub.call(hub, {:wake_decide, r2})
    :ok = Hub.call(hub, {:wake_outcome, r2, :refused})
    ref_row = row(hub, r2.id)
    assert %{last_outcome: "refused", next_try_at: nil, delivery_id: nil} = ref_row
    assert ref_row.run == r2.run + 1
  end

  # Arm the idle timer and suspend the session so the timer queues ahead of the wake prompt.
  test "a scheduled prompt that meets the idle stop of the session reloads it", context do
    session = start_session(context, permission_mode: :supervised)
    id = due(context, context.owner, session.id)
    pid = Session.pid(session)
    Helyx.Test.Idle.arm_timer(session)
    :erlang.suspend_process(pid)
    Process.sleep(Helyx.Test.Idle.idle_ms() + Helyx.Test.Idle.load_ms())
    poll(context.hub)
    Events.wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 2} end)
    :erlang.resume_process(pid)

    wait_row(context.hub, id, &(&1.last_outcome == "delivered"))
    assert [{"wake up", _origin}] = woken(context.core, session.id)
    assert Events.snapshot(session).permission_mode == :supervised
  end

  test "wake preserves live permission mode and resumes idle or stopped sessions supervised",
       context do
    for mode <- [:supervised, :full_access] do
      session = start_session(context, permission_mode: mode)
      deliver(context, due(context, context.owner, session.id))
      assert Events.snapshot(session).permission_mode == mode
    end

    idle = hub_start(context, :supervised)
    first = Task.await(Task.async(fn -> Events.snapshot(idle) end))
    assert first.permission_mode == :supervised
    mon = Helyx.Test.Idle.monitor(idle)
    Helyx.Test.Idle.quiet(idle)
    assert {:shutdown, :idle} == Helyx.Test.Idle.down(mon)
    deliver(context, due(context, context.owner, idle.id))
    last = Events.snapshot(idle)
    assert last.instance_id != first.instance_id and last.permission_mode == :supervised

    stopped = hub_start(context, :full_access)
    :ok = Sessions.stop(stopped)
    id = due(context, context.owner, stopped.id)
    poll(context.hub)
    attach = Task.async(fn -> Hub.resume(context.hub, context.owner, stopped.id) end)
    wait_row(context.hub, id, &(&1.last_outcome == "delivered"))
    assert {:ok, attached} = Task.await(attach)
    assert Events.snapshot(attached).permission_mode == :supervised
    assert Events.snapshot(stopped).permission_mode == :supervised
  end
end
