defmodule Helyx.Session.CompactionTest do
  # The compaction of the provider's own history
  # (docs/features/harness-compaction.md), through the session with the
  # fake connected provider and a provider of `Helyx.Provider.Loop`.
  use ExUnit.Case, async: true

  import Helyx.Test.Events

  alias Helyx.{Event, Message, Session, Usage}
  alias Helyx.Session.Server.{Flow, Wait}
  alias Helyx.Session.Transcript
  alias Helyx.Test.{Connected, SessionCase, SessionFile}

  @done {:done, %{stop_reason: :end_turn, usage: nil}}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [Connected, Helyx.Test.Provider]
    start_supervised!({Helyx.Core, name: core, plugins: plugins, sessions_dir: dir})
    Process.register(self(), Connected.controller(core))
    %{core: core}
  end

  defp start(core, model, opts \\ []) do
    {:ok, session} = Session.start(core, [model: model] ++ opts)
    {:ok, _, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp stop({session, ref}) do
    Process.demonitor(ref, [:flush])
    SessionCase.stop_session(session, &GenServer.stop/1)
  end

  defp turn_outcome, do: List.last(collect_until(:turn_end)).data

  defp prompt_events(session, text \\ "one") do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp emit_batch(proc, turn_id, events),
    do: send(proc, {:batch, Enum.map(events, &{:event, turn_id, &1})})

  # Starts a compaction on an idle "hang" session and returns its request.
  defp compacting(core, model \\ "conn/hang") do
    {session, ref} = start(core, model)
    assert :ok = Session.compact(session, "keep the plan")
    assert_receive {:conn, :compact, proc, {:compact, turn_id, "keep the plan"}}
    {session, ref, proc, turn_id}
  end

  defp held_compact(core, opts, instructions) do
    {session, ref} = start(core, "conn/late_interrupt", opts)
    :ok = Session.prompt(session, "one")
    assert_receive {:conn, :turn, proc, _}
    assert :ok = Session.compact(session, instructions)
    assert_receive {:held, from}
    {session, ref, proc, from}
  end

  defp finish_compaction(proc, after_ \\ 2) do
    assert_receive {:conn, :compact, ^proc, {:compact, turn_id, _}}
    emit_batch(proc, turn_id, [{:compaction, 9, after_}, @done])
    assert turn_outcome() == %{outcome: :done}
  end

  defp compaction_entries(core, session_id),
    do: for(%{"type" => "compaction"} = e <- SessionFile.entries(core, session_id), do: e)

  test "manual compaction rejects bad UTF-8, runs turn, queues steer", %{core: core} do
    {session, _ref} = start(core, "conn/hang")
    assert {:error, :invalid_utf8} = Session.compact(session, <<255>>)
    refute_received {:conn, :compact, _, _}

    assert :ok = Session.compact(session, "keep the plan")
    assert_receive {:conn, :compact, proc, {:compact, turn_id, "keep the plan"}}
    assert_receive {:helyx_event, %Event{type: :turn_start, turn_id: ^turn_id, data: data}}
    assert data == %{origin: :compaction}

    # A second compaction and a prompt are refused; a steer waits for the
    # next turn, as a compaction cannot be steered.
    assert {:error, :turn_running} = Session.compact(session)
    assert {:error, :turn_running} = Session.prompt(session, "now")
    assert :ok = Session.steer(session, "after")
    refute_received {:conn, :steer, _, _}

    emit_batch(proc, turn_id, [{:compaction, 300, 40}, @done])
    events = collect_until(:turn_end)

    assert [%{trigger: :manual, tokens_before: 300, tokens_after: 40}] =
             of_type(events, :compaction)

    assert List.last(events).data == %{outcome: :done}
    assert messages(events) == []

    # The steer opens the next turn.
    assert_receive {:conn, :turn, ^proc, {:turn, _id, context}}
    assert Message.text(List.last(context.messages)) == "after"
  end

  test "compaction turn errors and mid-turn abort", %{core: core} do
    {s1, r1, proc1, id1} = compacting(core)
    emit_batch(proc1, id1, [@done])
    assert turn_outcome() == %{outcome: :error, error: "the provider reported no compaction"}
    stop({s1, r1})

    {s2, r2, proc2, id2} = compacting(core, "conn/context")
    send(proc2, {:need_context, id2, "x"})
    assert %{outcome: :error, error: error} = turn_outcome()
    assert error =~ "need_context"
    stop({s2, r2})

    {s3, _r3} = start(core, "conn/hang")
    :ok = Session.prompt(s3, "one")
    assert_receive {:conn, :turn, _proc, _}
    assert_receive {:helyx_event, %Event{type: :message_update}}
    assert :ok = Session.compact(s3)
    assert turn_outcome() == %{outcome: :aborted}
    assert {:error, :turn_running} = Session.compact(s3)
    assert_receive {:conn, :compact, _proc, {:compact, turn_id, ""}}
    assert_receive {:helyx_event, %Event{type: :turn_start, turn_id: ^turn_id}}
    refute_received {:conn, :turn, _, _}
  end

  test "waiting compaction: abort drops, follow-up queues after", %{core: core, tmp_dir: dir} do
    {s1, r1, p1, from1} = held_compact(core, [], "")
    pid = Session.pid(s1)
    abort = Task.async(fn -> Session.abort(s1) end)
    # The abort call reaches the session before the interrupt answer.
    SessionCase.await(
      fn -> match?(%Wait{callers: [_ | _]}, :sys.get_state(pid).phase.wait) end,
      "the abort call in the wait"
    )

    send(p1, {:answer, from1, :ok})
    assert :ok = Task.await(abort)
    assert turn_outcome() == %{outcome: :aborted}
    assert %Flow.Idle{} = :sys.get_state(pid).phase
    refute_received {:conn, :compact, _, _}
    stop({s1, r1})

    {s2, _r2, p2, from2} = held_compact(core, [sessions_dir: dir], "keep")
    assert turn_outcome() == %{outcome: :aborted}
    assert :ok = Session.follow_up(s2, "f")
    send(p2, {:answer, from2, :ok})
    assert_receive {:conn, :compact, ^p2, {:compact, turn_id, "keep"}}
    refute_received {:conn, :turn, _, _}
    emit_batch(p2, turn_id, [{:compaction, 9, 2}, @done])
    assert_receive {:conn, :turn, ^p2, {:turn, _id, context}}
    assert Message.text(List.last(context.messages)) == "f"

    assert [%{"trigger" => "manual", "tokens_before" => 9, "tokens_after" => 2}] =
             compaction_entries(core, s2.id)
  end

  test "no-history notice, auto compaction, and token bounds", %{core: core, tmp_dir: dir} do
    {no_hist, nh_ref} = start(core, "test/ok")
    prompt_events(no_hist, "before")
    provider = :sys.get_state(Session.pid(no_hist)).phase.provider.pid
    assert :ok = Session.compact(no_hist)
    events = collect_until(:turn_end)
    assert [%{text: text}] = of_type(events, :notice)
    assert text =~ "no history"
    assert List.last(events).data == %{outcome: :done}
    assert messages(events) == []
    assert of_type(events, :compaction) == []
    assert List.last(prompt_events(no_hist, "after")).data == %{outcome: :done}
    assert :sys.get_state(Session.pid(no_hist)).phase.provider.pid == provider
    stop({no_hist, nh_ref})

    {session, ref} = start(core, "conn/events.compaction", sessions_dir: dir)
    auto_events = prompt_events(session)

    assert [%{trigger: :auto, tokens_before: 5, tokens_after: nil}] =
             of_type(auto_events, :compaction)

    assert [%{role: :user}, %{role: :assistant}] = messages(auto_events)
    assert [entry] = compaction_entries(core, session.id)
    assert %{"provider" => "conn", "trigger" => "auto", "tokens_before" => 5} = entry
    assert entry["tokens_after"] == nil

    Process.demonitor(ref, [:flush])
    SessionFile.stop(session)
    assert {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, id: session.id)
    {:ok, snapshot, r_ref} = Session.subscribe(resumed)
    assert [%{role: :user}, %{role: :assistant}] = snapshot.messages
    stop({resumed, r_ref})

    {s_max, r_max} = start(core, "conn/events.compaction_max")
    max_events = prompt_events(s_max)
    assert [%{tokens_before: 1_000_000_000, tokens_after: 0}] = of_type(max_events, :compaction)
    stop({s_max, r_max})

    for name <- ["compaction_over", "compaction_neg"] do
      {s, r} = start(core, "conn/events." <> name)
      bad_events = prompt_events(s)
      compactions = of_type(bad_events, :compaction)
      assert compactions == [], "name=#{name}, got: #{inspect(compactions)}"
      assert %{outcome: :error, error: error} = List.last(bad_events).data
      assert error =~ "bad_stream_event", "name=#{name}, got: #{inspect(error)}"
      stop({s, r})
    end
  end

  describe "the context estimate after a compaction (#712)" do
    defp assert_resumed_context(core, dir, session, refs) do
      {:ok, live, sub_ref} = Session.subscribe(session)
      Enum.each([sub_ref | refs], &Process.demonitor(&1, [:flush]))
      SessionFile.stop(session)
      {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, id: session.id)
      {:ok, snapshot, res_ref} = Session.subscribe(resumed)
      assert snapshot.context == live.context
      stop({resumed, res_ref})
      live.context
    end

    # A turn whose usage has 800 context tokens, then a compaction to
    # `after_` tokens, and a turn with no usage: "two" and "so far", 9 bytes.
    test "re-subscribe and resume keep live estimate", %{core: core, tmp_dir: dir} do
      usage = %Usage{context_tokens: 800, context_window: 1000}

      for after_ <- [40, nil] do
        {session, ref} = start(core, "conn/hang", sessions_dir: dir)
        :ok = Session.prompt(session, "one")
        assert_receive {:conn, :turn, proc, {:turn, turn_id, _}}
        done = {:done, %{stop_reason: :end_turn, usage: usage}}
        emit_batch(proc, turn_id, [{:text_delta, "a"}, done])
        collect_until(:turn_end)
        assert :ok = Session.compact(session)
        finish_compaction(proc, after_)
        :ok = Session.prompt(session, "two")
        assert_receive {:conn, :turn, ^proc, {:turn, turn_id, _}}
        send(proc, {:finish, turn_id})
        collect_until(:turn_end)

        assert %{tokens: ^after_, window: 1000, bytes: 9} =
                 assert_resumed_context(core, dir, session, [ref])
      end

      # The interrupted result of a resume is not on disk, so the entry names
      # the message before the compaction.
      call = %Message.ToolCall{id: "c1", name: "slow", arguments: %{}}
      open = %Message{role: :assistant, stop_reason: :tool_use, content: [call], usage: usage}
      {:ok, file} = SessionFile.create(core, "open00000000", File.cwd!(), "conn/hang")
      SessionFile.append_message(file, open)

      {:ok, session, _} = Session.resume(core, sessions_dir: dir, id: "open00000000")
      {:ok, _, ref} = Session.subscribe(session)
      assert :ok = Session.compact(session)
      assert_receive {:conn, :compact, proc, {:compact, turn_id, _}}
      emit_batch(proc, turn_id, [{:compaction, 9, 40}, @done])
      collect_until(:turn_end)
      assert %{tokens: 40, bytes: 0} = assert_resumed_context(core, dir, session, [ref])
    end
  end

  describe "a reconnect after a compaction" do
    defp idle_compact(session, proc, turn_id) do
      send(proc, {:finish, turn_id})
      collect_until(:turn_end)
      assert :ok = Session.compact(session)
    end

    defp resumable(session) do
      %{transcript: transcript, resume_ids: ids} = :sys.get_state(Session.pid(session))
      Transcript.resumable(transcript, ids, "conn")
    end

    # Starts a turn labelled "L" (reply "so far" open), runs `action`, restarts
    # from disk as after a crash/quit, and asserts the reconnected resume_id.
    defp check_reconnect(core, dir, expected, action) do
      {session, ref} = start(core, "conn/hang", sessions_dir: dir)
      :ok = Session.prompt(session, "one")
      assert_receive {:conn, :init, proc, {"hang", _tools, _opts}}
      assert_receive {:conn, :turn, ^proc, {:turn, turn_id, _}}
      emit_batch(proc, turn_id, [{:resume_id, "L", 0}])
      assert_receive {:helyx_event, %Event{type: :resume_id}}
      action.(session, proc, turn_id)

      Process.demonitor(ref, [:flush])
      SessionFile.stop(session)
      {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, id: session.id)
      :ok = Session.prompt(resumed, "two")
      assert_receive {:conn, :init, proc2, {"hang", _tools, opts}}
      assert_receive {:conn, :turn, ^proc2, _}
      SessionFile.stop(resumed)
      assert opts[:resume_id] == expected
    end

    test "resumes only when compaction is the latest committed boundary", %{
      core: core,
      tmp_dir: dir
    } do
      # After an aborted reply, the compacted history resumes.
      check_reconnect(core, dir, "L", fn s, p, _ ->
        assert :ok = Session.compact(s)
        assert turn_outcome() == %{outcome: :aborted}
        finish_compaction(p)
        assert {"L", _, _} = resumable(s)
      end)

      # After an idle compaction, the history resumes.
      check_reconnect(core, dir, "L", fn s, p, id ->
        idle_compact(s, p, id)
        finish_compaction(p)
      end)

      # With no compaction after an abort, the program starts fresh.
      check_reconnect(core, dir, nil, fn s, _, _ ->
        assert :ok = Session.abort(s)
        assert turn_outcome() == %{outcome: :aborted}
      end)

      # A reply after the compaction that an abort cuts starts fresh.
      check_reconnect(core, dir, nil, fn s, p, id ->
        idle_compact(s, p, id)
        finish_compaction(p)
        :ok = Session.prompt(s, "after")
        assert_receive {:conn, :turn, ^p, _}
        assert_receive {:helyx_event, %Event{type: :message_update}}
        assert :ok = Session.abort(s)
        assert turn_outcome() == %{outcome: :aborted}
      end)

      # A new resume id after the compaction drops it.
      check_reconnect(core, dir, nil, fn s, p, id ->
        idle_compact(s, p, id)
        assert_receive {:conn, :compact, ^p, {:compact, c_id, _}}
        emit_batch(p, c_id, [{:compaction, 9, 2}, {:resume_id, "M", 0}, @done])
        assert turn_outcome() == %{outcome: :done}
        assert resumable(s) == nil
      end)
    end
  end
end
