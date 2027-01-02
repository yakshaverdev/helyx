defmodule Helyx.Session.ForkTest do
  # Copy-on-fork session branching (`Sessions.fork/3` and `Store.fork_session/4`):
  # prefix copy at latest or specific message_id, linear seq, model/summary/tools
  # semantics, harness resume_id & provider compaction stripping, visibility,
  # dangling tool call repair, and transactional rollback on validation errors.
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [final_text: 1, start_core: 2]

  alias Helyx.{Core, Message, Session, Sessions, Store, Summary}
  alias Helyx.Session.Id
  alias Helyx.Sessions.Live

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    plugins = [
      Helyx.Test.Provider,
      Helyx.Test.ProviderOther,
      Helyx.Test.Tool.Upcase,
      Helyx.Test.Tool.Context
    ]

    %{core: start_core(plugins, sessions_dir: dir)}
  end

  defp prompt_turn(session, text) do
    {:ok, _snap, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, text)
    events = collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    events
  end

  defp tool_names(session) do
    session |> prompt_turn("names") |> final_text()
  end

  test "forks at message_id and latest with parent provenance, stripped harness state, model/summary fidelity, and parent isolation",
       %{core: core, tmp_dir: dir} do
    {:ok, _dropped} = Sessions.watch(core, [])

    {:ok, src} =
      Sessions.start(core, model: "test/ok", cwd: dir, permission_mode: :full_access)

    _ = prompt_turn(src, "alpha question")

    # Record harness resume_id and provider-side compaction after turn 1, then switch model.
    store = Core.store(core)
    {:ok, resumed_1} = Store.load_session(store, src.id)
    assert [u1, a1] = resumed_1.messages

    {:ok, handle} = Store.append_resume_id(resumed_1.handle, "claude-code", "parent-harness-1")
    {:ok, _handle} = Store.append_compaction(handle, "claude-code", :manual, 1000, 200, a1.id)

    :ok = Session.set_model(src, "test/tools")
    _ = prompt_turn(src, "beta follow-up")

    {:ok, resumed_2} = Store.load_session(store, src.id)
    assert [^u1, ^a1, u2, a2] = resumed_2.messages

    summary = %Summary{text: "compacted summary", first_kept_id: u2.id, tokens_before: 500}
    {:ok, _handle} = Store.append_summary(resumed_2.handle, summary, a2.id)

    # 1. Fork at a1.id (before model_change, turn 2, and Helyx summary).
    {:ok, fork_early} =
      Sessions.fork(core, src.id, at: a1.id, permission_mode: :full_access)

    expected_early_parent = %{kind: :fork, id: src.id, at: a1.id}
    fork_early_id = fork_early.id

    assert fork_early_id != src.id

    assert {:ok, %{parent: ^expected_early_parent, model: "test/ok"}} =
             Store.find(store, fork_early_id)

    # Live feed and list_live expose the fork parent link.
    assert_receive {:helyx_feed, _pid,
                    %Live{id: ^fork_early_id, model: "test/ok", parent: ^expected_early_parent}}

    assert Enum.any?(
             Sessions.list_live(core),
             &(&1.id == fork_early_id and &1.parent == expected_early_parent)
           )

    # Stored entries keep monotonic seq and strip harness resume_id + provider compaction.
    {:ok, early_entries} = Store.list_entries(store, session_id: fork_early_id)
    seqs = Enum.map(early_entries, & &1.seq)
    assert seqs == Enum.sort(seqs) and length(Enum.uniq(seqs)) == length(seqs)
    refute Enum.any?(early_entries, &(&1.type in ["resume_id", "compaction", "summary"]))

    {:ok, loaded_early} = Store.load_session(store, fork_early_id)
    assert Enum.map(loaded_early.messages, & &1.id) == [u1.id, a1.id]
    assert loaded_early.model == "test/ok"
    assert loaded_early.resume_ids == %{}
    assert loaded_early.summary == nil
    assert loaded_early.compacted == nil

    # Forked session is a first-class user-visible session in list_saved, pick, and search.
    {:ok, saved, nil} = Sessions.list_saved(core, cwd: dir)
    saved_ids = Enum.map(saved, & &1.id)
    assert src.id in saved_ids
    assert fork_early_id in saved_ids

    {:ok, hits} = Store.search(store, "alpha", cwd: dir)
    assert fork_early_id in Enum.map(hits, & &1.session_id)

    # Prompting the fork diverges without mutating the parent session.
    {:ok, parent_entries_before} = Store.list_entries(store, session_id: src.id)
    _ = prompt_turn(fork_early, "diverged branch prompt")
    assert {:ok, ^parent_entries_before} = Store.list_entries(store, session_id: src.id)

    {:ok, loaded_after_diverge} = Store.load_session(store, fork_early_id)
    assert length(loaded_after_diverge.messages) == 4

    # Fork right after a provider compaction entry (before any Helyx summary) strips compaction
    # metadata too (`compacted: nil`).
    {:ok, fork_post_compaction} =
      Sessions.fork(core, src.id, at: u2.id, permission_mode: :full_access)

    {:ok, loaded_post_compaction} = Store.load_session(store, fork_post_compaction.id)
    assert loaded_post_compaction.compacted == nil
    assert loaded_post_compaction.model == "test/tools"

    # 2. Fork at latest (at omitted) with a 3rd distinct model ("other/m") + cwd override
    #    preserves Helyx summary while still stripping harness resume_id + provider compaction.
    other_cwd = Path.join(dir, "branch-dir")
    File.mkdir_p!(other_cwd)

    {:ok, fork_latest} =
      Sessions.fork(core, src.id,
        cwd: other_cwd,
        model: "other/m",
        permission_mode: :full_access
      )

    expected_latest_parent = %{kind: :fork, id: src.id, at: a2.id}

    {:ok, loaded_latest} = Store.load_session(store, fork_latest.id)
    assert loaded_latest.parent == expected_latest_parent
    assert loaded_latest.cwd == other_cwd
    assert loaded_latest.model == "other/m"
    assert loaded_latest.resume_ids == %{}
    assert loaded_latest.summary == summary
    assert loaded_latest.compacted == {a2.id, nil}
    assert Enum.map(loaded_latest.messages, & &1.id) == [u1.id, a1.id, u2.id, a2.id]
    assert {:ok, fork_latest_picked, ^other_cwd} = Store.pick(store, other_cwd, [])
    assert fork_latest_picked == fork_latest.id

    # Stopping and resuming keeps the overridden model (trailing model_change) and cleared resume_ids.
    :ok = Sessions.stop(fork_latest)
    {:ok, resumed_fork, :started} = Sessions.resume(core, id: fork_latest.id)
    {:ok, snap, ref} = Session.subscribe(resumed_fork)
    Process.demonitor(ref, [:flush])
    assert snap.model == "other/m"
    assert Enum.map(snap.messages, & &1.id) == [u1.id, a1.id, u2.id, a2.id]

    # 3. Forking the fork at u1.id (before model_change), u2.id (after model_change), and latest
    #    proves all three distinct models ("test/ok", "test/tools", "other/m") are preserved.
    {:ok, nested_before} = Sessions.fork(core, fork_latest.id, at: u1.id)
    {:ok, nested_mid} = Sessions.fork(core, fork_latest.id, at: u2.id)
    {:ok, nested_latest} = Sessions.fork(core, fork_latest.id)

    assert {:ok, %{model: "test/ok", parent: %{kind: :fork, id: fork_latest_id, at: u1_id}}} =
             Store.find(store, nested_before.id)

    assert {:ok, %{model: "test/tools"}} = Store.find(store, nested_mid.id)
    assert {:ok, %{model: "other/m"}} = Store.find(store, nested_latest.id)

    assert fork_latest_id == fork_latest.id
    assert u1_id == u1.id
  end

  test "repairs dangling tool calls on fork, narrows tools without widening, and rejects invalid inputs with zero orphan rows",
       %{core: core, tmp_dir: dir} do
    store = Core.store(core)

    # 1. Dangling tool call: seed a session with user -> assistant(tool_call) -> tool_result -> assistant,
    #    then fork at the assistant(tool_call) message and verify Transcript.repair heals it.
    {:ok, src_id} = {:ok, Id.new()}
    {:ok, h} = Store.create_session(store, src_id, dir, "test/ok")
    call = %Message.ToolCall{id: "c1", name: "upcase", arguments: %{"text" => "hi"}}
    m_user = %{Message.user("call upcase") | id: Id.new(), origin: %{kind: :user, id: nil}}
    m_call = %Message{id: Id.new(), role: :assistant, content: [call], stop_reason: :tool_use}
    m_res = %{Message.tool_result(call, {:ok, "HI"}) | id: Id.new()}
    m_done = %Message{id: Id.new(), role: :assistant, content: [%Message.Text{text: "done"}]}

    {:ok, h} = Store.append_message(h, m_user)
    {:ok, h} = Store.append_message(h, m_call)
    {:ok, h} = Store.append_message(h, m_res)
    {:ok, _h} = Store.append_message(h, m_done)

    {:ok, repaired_fork} =
      Sessions.fork(core, src_id, at: m_call.id, permission_mode: :full_access)

    {:ok, snap, ref} = Session.subscribe(repaired_fork)
    Process.demonitor(ref, [:flush])

    assert [
             %Message{id: user_id, role: :user},
             %Message{id: call_id, role: :assistant},
             %Message{role: :tool_result, tool_call_id: "c1", is_error: true}
           ] = snap.messages

    assert {user_id, call_id} == {m_user.id, m_call.id}
    assert "ok" == repaired_fork |> prompt_turn("continue after repair") |> final_text()

    # 2. Tools restriction narrowing: fork preserves source restriction and never widens it.
    {:ok, restricted} =
      Sessions.start(core,
        model: "test/tools",
        cwd: dir,
        tools: ["upcase", "context"],
        permission_mode: :full_access
      )

    assert tool_names(restricted) == "context,upcase"

    {:ok, narrowed} =
      Sessions.fork(core, restricted.id,
        tools: ["upcase", "extra"],
        permission_mode: :full_access
      )

    assert tool_names(narrowed) == "upcase"
    assert {:ok, %{tools: ["upcase"]}} = Store.find(store, narrowed.id)

    # 3. Validation errors roll back cleanly without leaving orphan rows.
    {:ok, before_rows} = Helyx.DB.all(store, "SELECT id FROM sessions ORDER BY id")

    for {source, opts, expected} <- [
          {"bad", [], {:error, :invalid_id}},
          {"AAAAAAAAAAAA", [], {:error, :not_found}},
          {src_id, [at: ""], {:error, :unknown_message}},
          {src_id, [at: "AAAAAAAAAAAA"], {:error, :unknown_message}},
          {src_id, [cwd: "bad\0cwd"], {:error, :invalid_cwd}},
          {src_id, [model: "missing/m"], {:error, {:unknown_provider, "missing"}}},
          {src_id, [tools: "bad"], {:error, :invalid_tools}},
          {src_id, [permission_mode: :bogus], {:error, :invalid_mode}}
        ] do
      got = Sessions.fork(core, source, opts)

      assert got == expected,
             "source=#{inspect(source)} opts=#{inspect(opts)} got=#{inspect(got)}"
    end

    assert {:ok, ^before_rows} = Helyx.DB.all(store, "SELECT id FROM sessions ORDER BY id")

    # Duplicate target id in Store.fork_session fails cleanly with :eexist.
    assert {:error, {:create_failed, :eexist}} = Store.fork_session(store, src_id, src_id)

    # Expired deadline on Store.fork_session refuses without creating an orphan row.
    expired_id = Id.new()
    past = System.monotonic_time(:millisecond) - 1
    assert {:error, :timeout} = Store.fork_session(store, src_id, expired_id, deadline: past)
    assert {:error, :not_found} = Store.find(store, expired_id)

    # Caller that dies while a fork waits behind a busy writer leaves zero orphan rows.
    dead_id = Id.new()
    parent_pid = self()

    holder =
      Task.async(fn ->
        Helyx.DB.transaction(store, fn _conn ->
          send(parent_pid, {:writer_locked, self()})
          receive do: (:release_writer -> :ok)
        end)
      end)

    assert_receive {:writer_locked, writer_pid}

    forker =
      spawn(fn ->
        send(parent_pid, {:forker_started, self()})
        _ = Store.fork_session(store, src_id, dead_id)
      end)

    assert_receive {:forker_started, ^forker}
    ref = Process.monitor(forker)
    Process.sleep(20)
    Process.exit(forker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^forker, :killed}

    send(writer_pid, :release_writer)
    assert :ok = Task.await(holder)
    # Drain the Store writer mailbox so any queued fork finishes before we assert.
    assert :ok = Helyx.DB.transaction(store, fn _conn -> :ok end)
    assert {:error, :not_found} = Store.find(store, dead_id)
    assert {:ok, ^before_rows} = Helyx.DB.all(store, "SELECT id FROM sessions ORDER BY id")

    # Original requester dying during Sessions.fork/3 while the session process waits behind
    # a busy writer also rolls back and leaves zero orphan rows.
    holder2 =
      Task.async(fn ->
        Helyx.DB.transaction(store, fn _conn ->
          send(parent_pid, {:writer_locked_2, self()})
          receive do: (:release_writer_2 -> :ok)
        end)
      end)

    assert_receive {:writer_locked_2, writer_pid_2}

    requester =
      spawn(fn ->
        send(parent_pid, {:requester_started, self()})
        _ = Sessions.fork(core, src_id, permission_mode: :full_access)
      end)

    assert_receive {:requester_started, ^requester}
    req_ref = Process.monitor(requester)
    Process.sleep(30)
    Process.exit(requester, :kill)
    assert_receive {:DOWN, ^req_ref, :process, ^requester, :killed}

    send(writer_pid_2, :release_writer_2)
    assert :ok = Task.await(holder2)
    assert :ok = Helyx.DB.transaction(store, fn _conn -> :ok end)
    assert {:ok, ^before_rows} = Helyx.DB.all(store, "SELECT id FROM sessions ORDER BY id")

    # In-memory Core (no :sessions_dir) returns {:error, :not_found}.
    mem_core = start_core([Helyx.Test.Provider], [])
    assert {:error, :not_found} = Sessions.fork(mem_core, src_id)
  end
end
