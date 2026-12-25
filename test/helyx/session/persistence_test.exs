defmodule Helyx.Session.PersistenceTest do
  # The session file: writes, resume, write failures, and the supervisor
  # after a resume. Also the UTF-8 check of prompts.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Core, Event, Message, Session, Store, Usage}
  alias Helyx.Message.ToolCall
  alias Helyx.Test.{Connected, Idle, SessionFile}

  setup :start_core

  # The text that a resume gives an open call (transcript_test.exs pins it).
  @interrupted elem(Helyx.Session.Transcript.interrupted_result(), 1)
  @write_failed "the session store could not be written; the rest of this session is not saved"
  @removed "the session was removed from the store; the rest of this session is not saved"

  @tag :tmp_dir
  test "writes metadata, blocks, and rejects bad UTF-8", %{core: core, tmp_dir: dir} do
    {session, _ref} = start_subscribed(core, model: "test/blocks", sessions_dir: dir)
    assert {:error, :invalid_utf8} = Session.prompt(session, <<255, 254>>)
    turn(session, "hello")
    assert {:ok, %{cwd: nil, model: "test/blocks"}} = Store.find(Core.store(core), session.id)
    entries = SessionFile.entries(core, session.id)

    assert [
             %{"type" => "message", "role" => "user"},
             # No ModelContext: the record of a nil prompt (turn-record.md).
             %{"type" => "system_prompt", "system" => nil, "bytes" => 0},
             %{"type" => "message", "role" => "assistant", "stop_reason" => "end_turn"},
             %{"type" => "message", "role" => "tool_result", "tool_call_id" => "call_1"},
             %{"type" => "message", "role" => "assistant"}
           ] = entries

    assert [%{"type" => "thinking"}, %{"type" => "text"}, %{"type" => "tool_call"}] =
             Enum.at(entries, 2)["content"]
  end

  # The sessions folder holds prompts and tool output (#683).
  @tag :tmp_dir
  test "start sets mode 0700 on new sessions dirs and keeps existing modes", %{tmp_dir: tmp} do
    for {suffix, i} <- Enum.with_index(["", "/", "/.", "/new/.."]) do
      dir = Path.join(tmp, "new_#{i}")
      assert_dir_mode(dir <> suffix, dir, 0o700, "suffix=#{inspect(suffix)}")
    end

    # A path through a folder that is missing, then `..`, names one that exists.
    for {rel, i} <- Enum.with_index(["s", "s/new/..", "gone/../s"]) do
      base = Path.join(tmp, "exist_#{i}")
      dir = Path.join(base, "s")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o755)
      assert_dir_mode(Path.join(base, rel), dir, 0o755, "path=#{rel}")
    end
  end

  # `docs/features/usage-and-limits.md`, "Core checks".
  @tag :tmp_dir
  test "resume restores usages, transcript, and partial turns", %{core: core, tmp_dir: dir} do
    {s1, ref1} = start_subscribed(core, model: "test/usage", sessions_dir: dir)
    turn(s1, "hello")
    usages = Enum.map(snapshot(s1).messages, & &1.usage)
    assert [nil, %Usage{cost: 0.5}, nil, %Usage{} = unknown] = usages
    assert unknown == %Usage{}
    close_session(s1, ref1)

    {:ok, r1, _} = Session.resume(core, sessions_dir: dir)
    assert r1.id == s1.id
    assert Enum.map(snapshot(r1).messages, & &1.usage) == usages
    stop_session(r1, &GenServer.stop/1)

    {s2, ref2} = start_subscribed(core, model: "test/transcript", sessions_dir: dir)
    assert final_text(turn(s2, "hello")) == "user:hello"
    close_session(s2, ref2)

    {r2, r2_ref} = resume_subscribed(core, sessions_dir: dir, id: s2.id)
    assert r2.id == s2.id
    assert final_text(turn(r2, "again")) == "user:hello\nassistant:user:hello\nuser:again"
    close_session(r2, r2_ref)

    for {model, stop} <- [{"hang", :aborted}, {"crash", :error}] do
      assert_partial_resume(core, dir, model, stop)
    end
  end

  # The session process loads the transcript (#589), so no copy passes through
  # the supervisor. Short texts stay on the heap (~7 MB here); margin is 1 MB (#103).
  @tag :tmp_dir
  @tag :slow
  test "supervisor drops transcript on resume, attach, or death", %{core: core, tmp_dir: dir} do
    {:ok, handle} = SessionFile.create(core, "big000000000", File.cwd!(), "test/transcript")
    Enum.reduce(1..20_000, handle, &SessionFile.append_message(&2, Message.user("m#{&1}")))
    sup = Process.whereis(Core.session_supervisor(core))
    limit = memory(sup) + 1_000_000
    under = fn -> memory(sup) < limit end

    {:ok, session, _} = Session.resume(core, sessions_dir: dir)
    await(under, "supervisor memory under #{limit}")
    # Registry rejects the second start before init, and resume attaches (server-management.md).
    assert {:ok, ^session, _} = Session.resume(core, sessions_dir: dir)
    await(under, "supervisor memory under #{limit}")
    stop_session(session, &GenServer.stop/1)
    await(fn -> DynamicSupervisor.count_children(sup).active == 0 end, "supervisor child drop")

    # Start message waits in the suspended supervisor's mailbox while the caller dies.
    :erlang.suspend_process(sup)
    {caller, ref} = spawn_monitor(fn -> Session.resume(core, sessions_dir: dir) end)
    queued = fn -> Process.info(sup, :message_queue_len) != {:message_queue_len, 0} end
    await(queued, "the start message in the supervisor mailbox")
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
    :erlang.resume_process(sup)
    await(under, "supervisor memory under #{limit}")
  end

  @tag :tmp_dir
  test "resume repairs open calls and orphans without writes", %{core: core, tmp_dir: dir} do
    call = %ToolCall{id: "c1", name: "slow", arguments: %{}}
    stray = %ToolCall{id: "x", name: "slow", arguments: %{}}
    call_msg = %Message{role: :assistant, stop_reason: :tool_use, content: [call]}
    plain_call = %Message{role: :assistant, content: [call]}
    rid = {:resume_id, "claude-code", "h1"}
    expected_ids = %{"claude-code" => {"h1", 1, nil}}
    tr = &Message.tool_result(&1, {:ok, &2})

    # Reused call id: open call gets its interrupted result right after it, once.
    seed_session(core, "reuse0000000", "test/transcript", [
      call_msg,
      tr.(call, "first answer"),
      call_msg
    ])

    answered = [
      {:assistant, ""},
      {:tool_result, "first answer"},
      {:assistant, ""},
      {:tool_result, @interrupted}
    ]

    s1 = resume_unchanged(core, dir, "reuse0000000")
    {:ok, _, ref1} = Session.subscribe(s1)
    assert final_text(turn(s1, "one")) == format_roles(answered ++ [{:user, "one"}])
    close_session(s1, ref1)

    # Next resume places the result right after the call again, not at the end, once.
    s1 = resume_unchanged(core, dir, "reuse0000000")
    rt = roles_texts(snapshot(s1).messages)
    assert Enum.take(rt, 4) == answered
    assert [{:user, "one"}, {:assistant, _reply}] = Enum.drop(rt, 4)
    stop_session(s1, &GenServer.stop/1)

    # Resume label counts assistant messages before it, not inserted results.
    seed_session(core, "counts000000", "test/transcript", [plain_call, Message.user("next"), rid])
    {:ok, s2, _} = Session.resume(core, sessions_dir: dir, id: "counts000000")
    state = :sys.get_state(Session.pid(s2))
    assert length(state.transcript) == 3
    assert state.resume_ids == expected_ids
    stop_session(s2, &GenServer.stop/1)

    # Stray, duplicate, and late orphan results are dropped while keeping label count.
    seed_session(core, "orphan000000", "test/transcript", [
      Message.user("hi"),
      plain_call,
      tr.(stray, "unknown"),
      tr.(call, "answer"),
      tr.(call, "second"),
      Message.user("next"),
      tr.(call, "late"),
      rid
    ])

    repaired = [{:user, "hi"}, {:assistant, ""}, {:tool_result, "answer"}, {:user, "next"}]
    s3 = resume_unchanged(core, dir, "orphan000000")
    assert :sys.get_state(Session.pid(s3)).resume_ids == expected_ids
    {:ok, snap, _} = Session.subscribe(s3)
    assert roles_texts(snap.messages) == repaired
    assert final_text(turn(s3, "one")) == format_roles(repaired ++ [{:user, "one"}])
  end

  @tag :tmp_dir
  test "resume handles crash open calls and labelled providers", %{core: core, tmp_dir: dir} do
    {s1, ref1} = start_subscribed(core, model: "test/abort", sessions_dir: dir)
    :ok = Session.prompt(s1, "hello")

    assert_receive {:helyx_event,
                    %Event{type: :message_end, data: %{message: %{role: :assistant}}}}

    Process.demonitor(ref1, [:flush])
    stop_session(s1, &Process.exit(&1, :kill))
    {resumed, ref2} = resume_subscribed(core, sessions_dir: dir, id: s1.id)
    assert final_text(turn(resumed, "again")) == Enum.join(List.duplicate(@interrupted, 3), "|")
    close_session(resumed, ref2)

    # #584: the provider never got the derived result, so it starts fresh
    # and its first turn carries the result in the history.
    Process.register(self(), Connected.controller(core))
    call = %ToolCall{id: "c1", name: "slow", arguments: %{}}
    open = %Message{role: :assistant, model: "conn/hang", stop_reason: :tool_use, content: [call]}
    items = [Message.user("push"), {:resume_id, "conn", "L"}, open]
    seed_session(core, "label0000000", "conn/hang", items)
    {:ok, s2, _} = Session.resume(core, sessions_dir: dir, id: "label0000000")
    :ok = Session.prompt(s2, "again")
    assert_receive {:conn, :init, proc, {"hang", _tools, opts}}
    assert opts[:resume_id] == nil
    assert_receive {:conn, :turn, ^proc, {:turn, _turn_id, context}}
    assert Enum.any?(context.messages, &(Message.text(&1) == @interrupted))
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "killing Store before final reply still persists", %{core: core, tmp_dir: dir} do
    Process.register(self(), Connected.controller(core))
    {:ok, session} = Session.start(core, model: "conn/hang", sessions_dir: dir)
    watcher = Idle.watch(session)
    :ok = Session.prompt(session, "final prompt")
    assert_receive {:conn, :init, proc, {"hang", _tools, _opts}}
    assert_receive {:conn, :turn, ^proc, {:turn, turn_id, _context}}
    assert_receive {:helyx_event, %Event{type: :message_update, data: %{text_delta: "so far"}}}

    # Kill Store right before final assistant persistence and immediately finish the turn.
    {store_name, _pid} = kill_store(core)
    send(proc, {:finish, turn_id})
    events = collect_until(:turn_end)
    assert stop_reason(events) == :end_turn
    assert of_type(events, :notice) == []

    # Let the session idle-unload without sending another prompt.
    Idle.set_idle(session)
    mon = Idle.monitor(session)
    send(watcher, :stop)
    assert Idle.down(mon) == {:shutdown, :idle}
    assert {:ok, resumed} = Store.load_session(store_name, session.id, nil)
    assert roles_texts(resumed.messages) == [{:user, "final prompt"}, {:assistant, "so far"}]
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "read-only, deleted, and down Store stop saving once", %{core: core, tmp_dir: dir} do
    store_name = Core.store(core)

    # Read-only write failure turns persistence off once and the session lives.
    {s0, ref0} = start_subscribed(core, model: "test/ok", sessions_dir: dir)
    :ok = Store.execute(store_name, "PRAGMA query_only = ON")
    assert_stops_saving(s0, "hello", @write_failed, "again")
    close_session(s0, ref0)
    :ok = Store.execute(store_name, "PRAGMA query_only = OFF")

    # Deleted session is not resurrected after Store restarts and stops saving once.
    {s1, ref1} = start_subscribed(core, model: "test/ok", sessions_dir: dir)
    assert snapshot(s1).persisting
    assert stop_reason(turn(s1, "before delete")) == :end_turn
    {^store_name, store_pid} = kill_store(core)
    wait_until(fn -> Process.whereis(store_name) not in [nil, store_pid] end)
    assert :ok = Store.execute(store_name, "DELETE FROM sessions WHERE id = ?1", [s1.id])
    assert_stops_saving(s1, "after delete", @removed, "still unsaved")
    assert {:error, :not_found} = Store.find(store_name, s1.id)
    close_session(s1, ref1)

    # Permanently unavailable Store (Core suspended past retry window) stops saving once.
    {s2, _ref2} = start_subscribed(core, model: "test/ok", sessions_dir: dir)
    assert snapshot(s2).persisting
    assert stop_reason(turn(s2, "before outage")) == :end_turn
    :ok = :sys.suspend(core)

    try do
      {^store_name, _pid} = kill_store(core)
      assert Process.whereis(store_name) == nil

      log =
        capture_log(fn ->
          assert_stops_saving(s2, "secret_during_outage", @write_failed, "still during outage")
        end)

      assert log =~ ":noproc"
      refute log =~ "secret_during_outage"
    after
      :ok = :sys.resume(core)
    end
  end

  defp assert_dir_mode(sessions, dir, expected, label) do
    core = start_core([Helyx.Test.Provider], sessions_dir: sessions)
    {:ok, _} = Session.start(core, model: "test/ok", sessions_dir: sessions)
    actual = mode(dir)
    assert actual == expected, "#{label}: got 0o#{Integer.to_string(actual, 8)}"
  end

  defp assert_partial_resume(core, dir, model, stop) do
    {session, ref} = start_subscribed(core, model: "test/#{model}", sessions_dir: dir)
    :ok = Session.prompt(session, "hello")

    if stop == :aborted do
      assert_receive {:helyx_event, %Event{type: :message_update}}
      :ok = Session.abort(session)
    end

    assert stop_reason(collect_until(:turn_end)) == stop
    assert [_user, %{stop_reason: ^stop}] = snapshot(session).messages
    stop_str = Atom.to_string(stop)
    last = List.last(SessionFile.entries(core, session.id))
    assert %{"role" => "assistant", "stop_reason" => ^stop_str} = last
    :ok = Session.set_model(session, "test/transcript")
    seen = "user:hello\nassistant:so far\nuser:next"
    assert final_text(turn(session, "next")) == seen
    close_session(session, ref)
    {resumed, ref2} = resume_subscribed(core, sessions_dir: dir, id: session.id)
    # The answer of the "next" turn holds the context it saw.
    assert final_text(turn(resumed, "again")) == "#{seen}\nassistant:#{seen}\nuser:again"
    close_session(resumed, ref2)
  end

  defp assert_stops_saving(session, first, notice, second) do
    events = turn(session, first)
    assert stop_reason(events) == :end_turn
    assert [%{text: ^notice}] = of_type(events, :notice)
    assert snapshot(session).persisting == false
    # Persistence stays off permanently with no repeated notices.
    events = turn(session, second)
    assert stop_reason(events) == :end_turn
    assert of_type(events, :notice) == []
  end

  defp start_subscribed(core, opts) do
    {:ok, session} = Session.start(core, opts)
    {:ok, _, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp resume_subscribed(core, opts) do
    {:ok, session, _} = Session.resume(core, opts)
    {:ok, _, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp resume_unchanged(core, dir, id) do
    written = SessionFile.entries(core, id)
    {:ok, session, _} = Session.resume(core, sessions_dir: dir, id: id)
    assert SessionFile.entries(core, id) == written
    session
  end

  defp close_session(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  defp turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp seed_session(core, id, model, items) do
    {:ok, handle} = SessionFile.create(core, id, File.cwd!(), model)

    Enum.reduce(items, handle, fn
      {:resume_id, provider, rid}, h -> SessionFile.append_resume_id(h, provider, rid)
      msg, h -> SessionFile.append_message(h, msg)
    end)
  end

  defp kill_store(core) do
    store_name = Core.store(core)
    store_pid = Process.whereis(store_name)
    assert is_pid(store_pid)
    ref = Process.monitor(store_pid)
    Process.exit(store_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^store_pid, :killed}
    {store_name, store_pid}
  end

  defp roles_texts(msgs), do: Enum.map(msgs, &{&1.role, Message.text(&1)})
  defp format_roles(pairs), do: Enum.map_join(pairs, "\n", fn {r, t} -> "#{r}:#{t}" end)
  defp memory(pid), do: pid |> Process.info(:memory) |> elem(1)
  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
