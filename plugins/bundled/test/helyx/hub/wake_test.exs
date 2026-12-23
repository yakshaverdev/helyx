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
    merged =
      Keyword.merge([cwd: File.cwd!(), model: "fake/echo", permission_mode: :supervised], opts)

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

  test "wake preserves live permission mode, defers full_access, and resumes idle/stopped supervised",
       context do
    sup = start_session(context, permission_mode: :supervised)
    deliver(context, due(context, context.owner, sup.id))
    assert Events.snapshot(sup).permission_mode == :supervised

    interactive = start_session(context, permission_mode: :full_access)
    sched_id = due(context, context.owner, interactive.id, %{"every" => 300})

    {:ok, %{secret: secret, path: path, subscription: sub}} =
      Hub.subscribe(context.hub, context.owner, %{
        "session" => interactive.id,
        "prompt" => "hook: {{payload}}"
      })

    sig = "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, secret, "p"), case: :lower)

    assert Req.post!(
             url: "http://127.0.0.1:#{context.port}" <> path,
             body: "p",
             headers: [{"x-hub-signature-256", sig}],
             retry: false
           ).status == 202

    # Incompatible live full_access defers both schedule and webhook without altering mode or poisoning either.
    poll(context.hub)
    deferred = wait_row(context.hub, sched_id, &(&1.next_try_at in (now() + 20)..(now() + 31)))
    assert deferred.last_outcome == nil
    Events.wait_until(fn -> idle?(context.hub) end)
    poll(context.hub)
    Events.wait_until(fn -> idle?(context.hub) end)
    {:ok, [pending_sub]} = Hub.subscriptions(context.hub, context.owner, nil)
    assert pending_sub.id == sub.id and pending_sub.last_outcome == nil
    assert woken(context.core, interactive.id) == []
    assert Events.snapshot(interactive).permission_mode == :full_access

    # Switching to :supervised lets both the recurring schedule and webhook complete.
    :ok = Session.set_mode(interactive, permission_mode: :supervised)
    set(context.hub, sched_id, next_try_at: now() - 1)
    deliver(context, sched_id)
    Events.wait_until(fn -> idle?(context.hub) and settled?(context.core, interactive.id) end)

    sub_row_id =
      in_hub(context.hub, fn s ->
        {:ok, rows} = s.store.due(s.db, now() + 60, 10)
        Enum.find(rows, &(&1.subscription_id == sub.id)).id
      end)

    set(context.hub, sub_row_id, next_try_at: now() - 1)
    poll(context.hub)

    Events.wait_until(fn ->
      {:ok, [s]} = Hub.subscriptions(context.hub, context.owner, nil)
      s.id == sub.id and s.last_outcome == "delivered"
    end)

    assert Req.post!(
             url: "http://127.0.0.1:#{context.port}" <> path,
             body: "p",
             headers: [{"x-hub-signature-256", sig}],
             retry: false
           ).status == 202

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

    # Temporary :supervised resumes from Hub/Delivery do not permanently downgrade stored limits.
    :ok = Sessions.stop(attached)
    {:ok, reopened, :started} = Sessions.resume(context.core, id: stopped.id)
    assert Events.snapshot(reopened).permission_mode == :full_access
  end

  test "revoking a token or removing a user stops deliveries, running turns, and legacy null grants",
       context do
    {:ok, %{id: ann}} = Hub.add_user(context.hub, "ann")

    connect = fn uid, name ->
      {:ok, tok} = Hub.create_token(context.hub, uid, name)
      tid = hd(String.split(tok, "."))
      {:ok, sock} = Client.upgrade(context.port)
      Client.send_frame(sock, Map.put(Client.hello(Client.challenge(sock), tok), "token", tid))
      {:frame, %{"type" => "welcome"}} = Client.recv(sock)
      {tid, sock}
    end

    {token_id, socket} = connect.(ann, "ci")

    start_sup = fn sock, model ->
      %{"result" => %{"session" => id}} =
        ws(sock, "start", %{
          "cwd" => File.cwd!(),
          "model" => model,
          "permission_mode" => "supervised"
        })

      id
    end

    live_id = start_sup.(socket, "fake/echo")
    stopped_id = start_sup.(socket, "fake/echo")
    %{"ok" => true} = ws(socket, "stop", %{"session" => stopped_id})

    future = now() + 600

    %{"result" => %{"schedule" => %{"id" => live_sched}}} =
      ws(socket, "hub.schedules.create", %{
        "session" => live_id,
        "at" => future,
        "prompt" => "live timer"
      })

    %{"result" => %{"schedule" => %{"id" => stopped_sched}}} =
      ws(socket, "hub.schedules.create", %{
        "session" => stopped_id,
        "at" => future,
        "prompt" => "stopped timer"
      })

    %{"result" => %{"secret" => secret, "path" => path, "subscription" => %{"id" => sub_id}}} =
      ws(socket, "hub.subscriptions.create", %{
        "session" => live_id,
        "prompt" => "hook: {{payload}}"
      })

    sig = "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, secret, "evt"), case: :lower)

    assert Req.post!(
             url: "http://127.0.0.1:#{context.port}" <> path,
             body: "evt",
             headers: [{"x-hub-signature-256", sig}],
             retry: false
           ).status == 202

    # In-flight race: suspend live session so live_sched's prompt sits in mailbox, then revoke token.
    rewind(context.hub, live_sched, now() - 1)
    live_pid = Session.pid(%Session{id: live_id, core: context.core})
    :erlang.suspend_process(live_pid)
    poll(context.hub)

    Events.wait_until(fn ->
      Process.info(live_pid, :message_queue_len) == {:message_queue_len, 1}
    end)

    revoke = Task.async(fn -> Hub.revoke_token(context.hub, token_id) end)
    Events.wait_until(fn -> idle?(context.hub) end)
    :erlang.resume_process(live_pid)
    assert Task.await(revoke) == :ok

    assert Req.post!(
             url: "http://127.0.0.1:#{context.port}" <> path,
             body: "evt",
             headers: [{"x-hub-signature-256", sig}],
             retry: false
           ).status == 404

    rewind(context.hub, stopped_sched, now() - 1)
    poll(context.hub)
    assert %{last_outcome: "refused"} = settled_row(context.hub, stopped_sched)

    Events.wait_until(fn ->
      {:ok, [sub]} = Hub.subscriptions(context.hub, ann, nil)
      sub.id == sub_id and sub.last_outcome == "refused"
    end)

    # Legacy migrated row (token_id = NULL) is also refused.
    legacy_session = start_session(context)
    legacy_sched = due(context, context.owner, legacy_session.id)
    set(context.hub, legacy_sched, token_id: "NULL")
    poll(context.hub)
    assert %{last_outcome: "refused"} = settled_row(context.hub, legacy_sched)

    assert woken(context.core, live_id) == []
    assert woken(context.core, legacy_session.id) == []
    assert Session.pid(%Session{id: stopped_id, core: context.core}) == nil

    # Two-token isolation, follow-up revocation, deferred-schedule preservation, and remove_user.
    gate = :"rev_abort_#{System.unique_integer([:positive])}"
    Process.register(self(), gate)
    block1 = %ToolCall{id: "b1", name: "block", arguments: %{"to" => Atom.to_string(gate)}}
    block2 = %ToolCall{id: "b2", name: "block", arguments: %{"to" => Atom.to_string(gate)}}

    {tok_a_id, sock_a} = connect.(ann, "tok-a")
    {tok_b_id, sock_b} = connect.(ann, "tok-b")
    model = "abort_#{System.unique_integer([:positive])}"
    running_id = start_sup.(sock_a, "fake/#{model}")
    :ok = Fake.script(context.core, model, [[block1], ["t1 done"], [block1], [block2]])

    %{"ok" => true} = ws(sock_b, "prompt", %{"session" => running_id, "text" => "turn 1"})
    assert_receive {:blocked, ^running_id}
    %{"ok" => true} = ws(sock_b, "follow_up", %{"session" => running_id, "text" => "turn 2"})

    :ok = Hub.revoke_token(context.hub, tok_a_id)
    running_session = %Session{id: running_id, core: context.core}
    assert Events.snapshot(running_session).turn != nil

    :ok = Hub.revoke_token(context.hub, tok_b_id)
    assert Events.snapshot(running_session).turn == nil
    refute_receive {:blocked, ^running_id}, 100

    {tok_c_id, sock_c} = connect.(ann, "tok-c")
    model_c = "abort_c_#{System.unique_integer([:positive])}"
    sched_sid = start_sup.(sock_c, "fake/#{model_c}")
    :ok = Fake.script(context.core, model_c, [["t1"], [block1], [block2]])
    %{"ok" => true} = ws(sock_c, "prompt", %{"session" => sched_sid, "text" => "t1"})
    %{"ok" => true} = ws(sock_c, "follow_up", %{"session" => sched_sid, "text" => "t2"})
    assert_receive {:blocked, ^sched_sid}

    %{"result" => %{"schedule" => %{"id" => defer_sched}}} =
      ws(sock_c, "hub.schedules.create", %{
        "session" => sched_sid,
        "at" => future,
        "prompt" => "deferred"
      })

    rewind(context.hub, defer_sched, now() - 1)
    poll(context.hub)
    wait_row(context.hub, defer_sched, &(&1.next_try_at > now() + 10))

    :ok = Hub.revoke_token(context.hub, tok_c_id)
    assert Events.snapshot(%Session{id: sched_sid, core: context.core}).turn == nil
    refute_receive {:blocked, ^sched_sid}, 100

    {:ok, %{id: carol}} = Hub.add_user(context.hub, "carol")
    {_tok_d_id, sock_d} = connect.(carol, "tok-d")
    model_d = "rm_#{System.unique_integer([:positive])}"
    rm_sid = start_sup.(sock_d, "fake/#{model_d}")
    :ok = Fake.script(context.core, model_d, [[block1], [block2]])
    %{"ok" => true} = ws(sock_d, "prompt", %{"session" => rm_sid, "text" => "t1"})
    %{"ok" => true} = ws(sock_d, "follow_up", %{"session" => rm_sid, "text" => "t2"})
    assert_receive {:blocked, ^rm_sid}

    :ok = Hub.remove_user(context.hub, carol)
    assert Events.snapshot(%Session{id: rm_sid, core: context.core}).turn == nil
    refute_receive {:blocked, ^rm_sid}, 100
  end
end
