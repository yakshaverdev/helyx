defmodule Helyx.Session.PersistenceTest do
  # The session file: writes, resume, write failures, and the supervisor
  # after a resume. Also the UTF-8 check of prompts.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Session}

  setup :start_core

  @tag :tmp_dir
  test "a session with a sessions dir writes session metadata and completed messages", %{
    core: core,
    tmp_dir: dir
  } do
    {:ok, session} = Session.start(core, model: "test/blocks", sessions_dir: dir)
    {:ok, _, _} = Session.subscribe(session)

    :ok = Session.prompt(session, "hello")
    collect_until(:turn_end)

    assert {:ok, %{cwd: cwd, model: "test/blocks"}} =
             Helyx.Store.find(Helyx.Core.store(core), session.id)

    assert cwd == File.cwd!()
    entries = Helyx.Test.SessionFile.entries(core, session.id)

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
  for suffix <- ["", "/", "/.", "/new/.."] do
    @tag :tmp_dir
    test "a start creates a new sessions folder with mode 0700: #{inspect(suffix)}", %{
      tmp_dir: tmp
    } do
      dir = Path.join(tmp, "sessions")
      sessions = dir <> unquote(suffix)
      core = start_core([Helyx.Test.Provider], sessions_dir: sessions)

      {:ok, _session} = Session.start(core, model: "test/ok", sessions_dir: sessions)

      assert mode(dir) == 0o700
    end
  end

  # A path through a folder that is missing, then `..`, names one that exists.
  for path <- ["sessions", "sessions/new/..", "gone/../sessions"] do
    @tag :tmp_dir
    test "a start keeps the mode of a sessions folder that exists: #{path}", %{
      tmp_dir: tmp
    } do
      dir = Path.join(tmp, "sessions")
      File.mkdir!(dir)
      File.chmod!(dir, 0o755)
      sessions = Path.join(tmp, unquote(path))
      core = start_core([Helyx.Test.Provider], sessions_dir: sessions)

      {:ok, _session} = Session.start(core, model: "test/ok", sessions_dir: sessions)

      assert mode(dir) == 0o755
    end
  end

  # `docs/features/usage-and-limits.md`, "Core checks".
  @tag :tmp_dir
  test "a resumed session has the usage of each message of the live session", %{
    core: core,
    tmp_dir: dir
  } do
    {:ok, session} = Session.start(core, model: "test/usage", sessions_dir: dir)
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "hello")
    collect_until(:turn_end)
    {:ok, live, _ref} = Session.subscribe(session)
    stop_session(session, &GenServer.stop/1)

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir)
    {:ok, snapshot, _ref} = Session.subscribe(resumed)

    usages = Enum.map(live.messages, & &1.usage)
    assert [nil, %Helyx.Usage{cost: 0.5}, nil, %Helyx.Usage{} = unknown] = usages
    assert unknown == %Helyx.Usage{}
    assert Enum.map(snapshot.messages, & &1.usage) == usages
  end

  @tag :tmp_dir
  test "resume restores the transcript and the next provider call sees it", %{
    core: core,
    tmp_dir: dir
  } do
    {:ok, session} = Session.start(core, model: "test/transcript", sessions_dir: dir)
    {:ok, _, _} = Session.subscribe(session)

    :ok = Session.prompt(session, "hello")
    assert final_text(collect_until(:turn_end)) == "user:hello"

    stop_session(session, &GenServer.stop/1)

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir)
    assert resumed.id == session.id
    {:ok, _, _} = Session.subscribe(resumed)

    :ok = Session.prompt(resumed, "again")

    assert final_text(collect_until(:turn_end)) ==
             "user:hello\nassistant:user:hello\nuser:again"
  end

  for {model, stop} <- [{"hang", :aborted}, {"crash", :error}] do
    @tag :tmp_dir
    test "a text-only partial message of an #{stop} turn joins with stop #{stop}", %{
      core: core,
      tmp_dir: dir
    } do
      {:ok, session} = Session.start(core, model: "test/#{unquote(model)}", sessions_dir: dir)
      {:ok, _, _} = Session.subscribe(session)
      :ok = Session.prompt(session, "hello")

      if unquote(stop) == :aborted do
        assert_receive {:helyx_event, %Event{type: :message_update}}
        :ok = Session.abort(session)
      end

      assert stop_reason(collect_until(:turn_end)) == unquote(stop)
      {:ok, snapshot, _ref} = Session.subscribe(session)
      assert [_user, %{stop_reason: unquote(stop)}] = snapshot.messages

      last = List.last(Helyx.Test.SessionFile.entries(core, session.id))
      assert %{"role" => "assistant", "stop_reason" => unquote("#{stop}")} = last

      :ok = Session.set_model(session, "test/transcript")
      :ok = Session.prompt(session, "next")
      assert final_text(collect_until(:turn_end)) == "user:hello\nassistant:so far\nuser:next"

      stop_session(session, &GenServer.stop/1)
      {:ok, resumed, _} = Session.resume(core, sessions_dir: dir)
      {:ok, _, _} = Session.subscribe(resumed)
      :ok = Session.prompt(resumed, "again")

      # The answer of the "next" turn holds the context it saw.
      seen = "user:hello\nassistant:so far\nuser:next"

      assert final_text(collect_until(:turn_end)) ==
               "#{seen}\nassistant:#{seen}\nuser:again"
    end
  end

  describe "the session supervisor after a resume (#103)" do
    # The session process loads the transcript (#589), so no copy of it passes
    # through the supervisor. Short texts stay on the heap; this transcript
    # is about 7 MB there, and the margin is 1 MB.
    @describetag :tmp_dir

    setup %{core: core} do
      {:ok, handle} =
        Helyx.Test.SessionFile.create(core, "big000000000", File.cwd!(), "test/transcript")

      Enum.reduce(1..20_000, handle, fn i, handle ->
        Helyx.Test.SessionFile.append_message(handle, Helyx.Message.user("m#{i}"))
      end)

      sup = Process.whereis(Helyx.Core.session_supervisor(core))
      {:memory, before} = Process.info(sup, :memory)
      %{sup: sup, limit: before + 1_000_000}
    end

    @tag :slow
    test "keeps no copy after a start and after a start that the Registry rejects", %{
      core: core,
      tmp_dir: dir,
      sup: sup,
      limit: limit
    } do
      {:ok, session, _} = Session.resume(core, sessions_dir: dir)
      await(fn -> memory(sup) < limit end, "supervisor memory under #{limit}")

      # The Registry rejects the second start in the supervisor, before the
      # init, and the resume attaches (docs/features/server-management.md).
      assert {:ok, ^session, _} = Session.resume(core, sessions_dir: dir)
      await(fn -> memory(sup) < limit end, "supervisor memory under #{limit}")
    end

    @tag :slow
    test "keeps no copy when the caller dies during the start", %{
      core: core,
      tmp_dir: dir,
      sup: sup,
      limit: limit
    } do
      # The start message waits in the mailbox of the suspended supervisor
      # while the caller dies.
      :erlang.suspend_process(sup)
      {caller, ref} = spawn_monitor(fn -> Session.resume(core, sessions_dir: dir) end)

      await(
        fn -> Process.info(sup, :message_queue_len) != {:message_queue_len, 0} end,
        "the start message in the supervisor mailbox"
      )

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
      :erlang.resume_process(sup)

      await(fn -> memory(sup) < limit end, "supervisor memory under #{limit}")
    end
  end

  defp memory(pid), do: pid |> Process.info(:memory) |> elem(1)

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  # The text that a resume gives an open call (transcript_test.exs pins it).
  @interrupted elem(Helyx.Session.Transcript.interrupted_result(), 1)

  @tag :tmp_dir
  test "a resume writes nothing, and each open call gets its interrupted result right after it, once",
       %{core: core, tmp_dir: dir} do
    call = %Helyx.Message.ToolCall{id: "c1", name: "slow", arguments: %{}}

    {:ok, handle} =
      Helyx.Test.SessionFile.create(core, "reuse0000000", File.cwd!(), "test/transcript")

    [
      %Helyx.Message{role: :assistant, stop_reason: :tool_use, content: [call]},
      Helyx.Message.tool_result(call, {:ok, "first answer"}),
      %Helyx.Message{role: :assistant, stop_reason: :tool_use, content: [call]}
    ]
    |> Enum.reduce(handle, &Helyx.Test.SessionFile.append_message(&2, &1))

    answered = [
      {:assistant, ""},
      {:tool_result, "first answer"},
      {:assistant, ""},
      {:tool_result, @interrupted}
    ]

    written = Helyx.Test.SessionFile.entries(core, "reuse0000000")
    {:ok, session, _} = Session.resume(core, sessions_dir: dir)
    assert Helyx.Test.SessionFile.entries(core, "reuse0000000") == written

    # The provider request has the result of the reused id, right after it.
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "one")

    assert final_text(collect_until(:turn_end)) ==
             Enum.map_join(answered ++ [{:user, "one"}], "\n", fn {r, t} -> "#{r}:#{t}" end)

    stop_session(session, &GenServer.stop/1)

    # The turn appended after the open call; the next resume puts the
    # result right after the call again, not at the end, and only once.
    written = Helyx.Test.SessionFile.entries(core, "reuse0000000")
    {:ok, session, _} = Session.resume(core, sessions_dir: dir)
    assert Helyx.Test.SessionFile.entries(core, "reuse0000000") == written
    {:ok, snapshot, _} = Session.subscribe(session)
    roles_texts = Enum.map(snapshot.messages, &{&1.role, Helyx.Message.text(&1)})
    assert Enum.take(roles_texts, 4) == answered
    assert [{:user, "one"}, {:assistant, _reply}] = Enum.drop(roles_texts, 4)
  end

  @tag :tmp_dir
  test "a resume label counts the assistant messages before it, not the inserted results", %{
    core: core,
    tmp_dir: dir
  } do
    call = %Helyx.Message.ToolCall{id: "c1", name: "slow", arguments: %{}}

    {:ok, handle} =
      Helyx.Test.SessionFile.create(core, "counts000000", File.cwd!(), "test/transcript")

    handle
    |> Helyx.Test.SessionFile.append_message(%Helyx.Message{role: :assistant, content: [call]})
    |> Helyx.Test.SessionFile.append_message(Helyx.Message.user("next"))
    |> Helyx.Test.SessionFile.append_resume_id("claude-code", "h1")

    {:ok, session, _} = Session.resume(core, sessions_dir: dir)
    state = :sys.get_state(Session.pid(session))
    assert length(state.transcript) == 3
    assert state.resume_ids == %{"claude-code" => {"h1", 1, nil}}
  end

  @tag :tmp_dir
  test "a resume drops each result with no open call, keeps the label count, and writes nothing",
       %{core: core, tmp_dir: dir} do
    call = %Helyx.Message.ToolCall{id: "c1", name: "slow", arguments: %{}}
    stray = %Helyx.Message.ToolCall{id: "x", name: "slow", arguments: %{}}

    {:ok, handle} =
      Helyx.Test.SessionFile.create(core, "orphan000000", File.cwd!(), "test/transcript")

    handle
    |> Helyx.Test.SessionFile.append_message(Helyx.Message.user("hi"))
    |> Helyx.Test.SessionFile.append_message(%Helyx.Message{role: :assistant, content: [call]})
    |> Helyx.Test.SessionFile.append_message(Helyx.Message.tool_result(stray, {:ok, "unknown"}))
    |> Helyx.Test.SessionFile.append_message(Helyx.Message.tool_result(call, {:ok, "answer"}))
    |> Helyx.Test.SessionFile.append_message(Helyx.Message.tool_result(call, {:ok, "second"}))
    |> Helyx.Test.SessionFile.append_message(Helyx.Message.user("next"))
    |> Helyx.Test.SessionFile.append_message(Helyx.Message.tool_result(call, {:ok, "late"}))
    |> Helyx.Test.SessionFile.append_resume_id("claude-code", "h1")

    repaired = [{:user, "hi"}, {:assistant, ""}, {:tool_result, "answer"}, {:user, "next"}]

    written = Helyx.Test.SessionFile.entries(core, "orphan000000")
    {:ok, session, _} = Session.resume(core, sessions_dir: dir)
    assert Helyx.Test.SessionFile.entries(core, "orphan000000") == written
    assert :sys.get_state(Session.pid(session)).resume_ids == %{"claude-code" => {"h1", 1, nil}}

    # A client mounts from the snapshot: no result there lacks its call.
    {:ok, snapshot, _} = Session.subscribe(session)
    assert Enum.map(snapshot.messages, &{&1.role, Helyx.Message.text(&1)}) == repaired

    # The provider gets the repaired history.
    :ok = Session.prompt(session, "one")

    assert final_text(collect_until(:turn_end)) ==
             Enum.map_join(repaired ++ [{:user, "one"}], "\n", fn {r, t} -> "#{r}:#{t}" end)
  end

  @tag :tmp_dir
  test "resume after a crash mid-turn says that every open tool call may have run",
       %{core: core, tmp_dir: dir} do
    {:ok, session} = Session.start(core, model: "test/abort", sessions_dir: dir)
    {:ok, _, _} = Session.subscribe(session)

    :ok = Session.prompt(session, "hello")

    assert_receive {:helyx_event,
                    %Event{type: :message_end, data: %{message: %{role: :assistant}}}}

    stop_session(session, &Process.exit(&1, :kill))
    {:ok, _, _} = Session.resume(core, sessions_dir: dir)

    resumed = %Session{id: session.id, core: core}
    {:ok, _, _} = Session.subscribe(resumed)

    :ok = Session.prompt(resumed, "again")
    assert final_text(collect_until(:turn_end)) == Enum.join(List.duplicate(@interrupted, 3), "|")
  end

  # #584: the provider never got the derived result, so it starts fresh,
  # and its first turn carries the result in the history.
  @tag :tmp_dir
  test "a resume with an interrupted call of a labelled provider starts that provider fresh",
       %{core: core, tmp_dir: dir} do
    alias Helyx.Test.Connected
    Process.register(self(), Connected.controller(core))
    call = %Helyx.Message.ToolCall{id: "c1", name: "slow", arguments: %{}}
    {:ok, handle} = Helyx.Test.SessionFile.create(core, "label0000000", File.cwd!(), "conn/hang")

    handle
    |> Helyx.Test.SessionFile.append_message(Helyx.Message.user("push"))
    |> Helyx.Test.SessionFile.append_resume_id("conn", "L")
    |> Helyx.Test.SessionFile.append_message(%Helyx.Message{
      role: :assistant,
      model: "conn/hang",
      stop_reason: :tool_use,
      content: [call]
    })

    {:ok, session, _} = Session.resume(core, sessions_dir: dir)
    :ok = Session.prompt(session, "again")
    assert_receive {:conn, :init, proc, {"hang", _tools, opts}}
    assert opts[:resume_id] == nil
    assert_receive {:conn, :turn, ^proc, {:turn, _turn_id, context}}
    assert Enum.any?(context.messages, &(Helyx.Message.text(&1) == @interrupted))
  end

  test "a prompt that is not valid UTF-8 is rejected and the session lives", %{core: core} do
    {:ok, session} = Session.start(core, model: "test/ok")
    {:ok, _, _} = Session.subscribe(session)

    assert {:error, :invalid_utf8} = Session.prompt(session, <<255, 254>>)

    :ok = Session.prompt(session, "hello")
    assert stop_reason(collect_until(:turn_end)) == :end_turn
  end

  @tag :tmp_dir
  test "a write failure turns persistence off and the session lives", %{core: core, tmp_dir: dir} do
    {:ok, session} = Session.start(core, model: "test/ok", sessions_dir: dir)
    {:ok, _, _} = Session.subscribe(session)

    :ok = Helyx.Store.execute(Helyx.Core.store(core), "PRAGMA query_only = ON")

    :ok = Session.prompt(session, "hello")
    events = collect_until(:turn_end)
    assert stop_reason(events) == :end_turn
    assert [%{text: "the session store could not be written" <> _}] = notices(events)

    # The notice goes out once: persistence stays off.
    :ok = Session.prompt(session, "again")
    events = collect_until(:turn_end)
    assert stop_reason(events) == :end_turn
    assert notices(events) == []
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "killing the Store mid-session recovers persistence and flushes missed entries in order after restart",
       %{core: core, tmp_dir: dir} do
    {:ok, session} = Session.start(core, model: "test/ok", sessions_dir: dir)
    {:ok, %{persisting: true}, _} = Session.subscribe(session)

    :ok = Session.prompt(session, "before crash")
    assert stop_reason(collect_until(:turn_end)) == :end_turn

    store_name = Helyx.Core.store(core)
    store_pid = Process.whereis(store_name)
    assert is_pid(store_pid)

    # Suspend Core so Store stays down across a full turn and model switch, then kill Store.
    :ok = :sys.suspend(core)

    try do
      ref = Process.monitor(store_pid)
      Process.exit(store_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^store_pid, :killed}
      assert Process.whereis(store_name) == nil

      # Turn and model change run while Store is down: session lives and buffers all entry types.
      :ok = Session.prompt(session, "during outage")
      events = collect_until(:turn_end)
      assert stop_reason(events) == :end_turn

      assert [
               %{
                 text:
                   "the session store could not be written; saving is temporarily paused until the store recovers"
               }
             ] = notices(events)

      :ok = Session.set_model(session, "test/transcript")

      assert_receive {:helyx_event,
                      %Event{type: :model_change, data: %{model: "test/transcript"}}}

      assert {:ok, %{persisting: false}, _} = Session.subscribe(session)
    after
      :ok = :sys.resume(core)
    end

    # Wait for Core to restart Store under its :one_for_one supervision strategy.
    wait_until(fn ->
      pid = Process.whereis(store_name)
      is_pid(pid) and pid != store_pid and Process.alive?(pid)
    end)

    # Next turn recovers the handle, flushes the missed messages and model_change, and resumes saving.
    :ok = Session.prompt(session, "after recovery")
    events = collect_until(:turn_end)
    assert stop_reason(events) == :end_turn
    assert [%{text: "the session store recovered; saving resumed"}] = notices(events)
    assert {:ok, %{persisting: true}, _} = Session.subscribe(session)

    # Killing Store while Core is running also recovers seamlessly on the next turn.
    restarted_pid = Process.whereis(store_name)
    ref2 = Process.monitor(restarted_pid)
    Process.exit(restarted_pid, :kill)
    assert_receive {:DOWN, ^ref2, :process, ^restarted_pid, :killed}

    wait_until(fn ->
      pid = Process.whereis(store_name)
      is_pid(pid) and pid != restarted_pid and Process.alive?(pid)
    end)

    :ok = Session.prompt(session, "after second restart")
    assert stop_reason(collect_until(:turn_end)) == :end_turn
    assert {:ok, %{persisting: true}, _} = Session.subscribe(session)

    assert {:ok, resumed} = Helyx.Store.load_session(store_name, session.id, File.cwd!())
    assert resumed.model == "test/transcript"

    user_texts =
      for %Helyx.Message{role: :user} = m <- resumed.messages, do: Helyx.Message.text(m)

    assert user_texts == [
             "before crash",
             "during outage",
             "after recovery",
             "after second restart"
           ]

    assert length(resumed.messages) == 8

    assert {:ok, entries} = Helyx.Store.list_entries(store_name, session_id: session.id)

    assert Enum.any?(
             entries,
             &(&1.type == "model_change" and &1.payload["model"] == "test/transcript")
           )
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "deleting a session during a Store outage stops saving instead of resurrecting it",
       %{core: core, tmp_dir: dir} do
    {:ok, session} = Session.start(core, model: "test/ok", sessions_dir: dir)
    {:ok, %{persisting: true}, _} = Session.subscribe(session)

    :ok = Session.prompt(session, "before delete")
    assert stop_reason(collect_until(:turn_end)) == :end_turn

    store_name = Helyx.Core.store(core)
    store_pid = Process.whereis(store_name)

    :ok = :sys.suspend(core)

    try do
      ref = Process.monitor(store_pid)
      Process.exit(store_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^store_pid, :killed}

      :ok = Session.prompt(session, "during outage")
      events = collect_until(:turn_end)
      assert stop_reason(events) == :end_turn
      assert [%{text: _paused}] = notices(events)
      assert {:ok, %{persisting: false}, _} = Session.subscribe(session)
    after
      :ok = :sys.resume(core)
    end

    wait_until(fn ->
      pid = Process.whereis(store_name)
      is_pid(pid) and pid != store_pid and Process.alive?(pid)
    end)

    # Explicitly delete the session before the next write attempts recovery.
    assert :ok = Helyx.Store.delete_session(store_name, session.id)

    :ok = Session.prompt(session, "after delete")
    events = collect_until(:turn_end)
    assert stop_reason(events) == :end_turn

    assert [
             %{
               text:
                 "the session was removed from the store; the rest of this session is not saved"
             }
           ] =
             notices(events)

    assert {:ok, %{persisting: false}, _} = Session.subscribe(session)
    assert {:error, :not_found} = Helyx.Store.find(store_name, session.id)

    # Persistence stays off permanently with no repeated notices.
    :ok = Session.prompt(session, "still unsaved")
    events = collect_until(:turn_end)
    assert stop_reason(events) == :end_turn
    assert notices(events) == []
    assert {:error, :not_found} = Helyx.Store.find(store_name, session.id)
  end

  defp notices(events), do: for(%Event{type: :notice, data: data} <- events, do: data)
end
