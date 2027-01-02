defmodule Helyx.Session.ExecutionIdTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]
  import Helyx.Test.SessionCase, only: [start_core: 2, stop_session: 2]

  alias Helyx.{Message, Session, Sessions, Store}

  # Scripted in-process provider whose turn behaviour is registered per core.
  defmodule ScriptProvider do
    @behaviour Helyx.Provider

    @impl true
    def id, do: "script"

    @impl true
    def init(_model, _tools, opts) do
      {:ok, %{core: Keyword.get(opts, :core), turn: nil, script: nil}}
    end

    @impl true
    def info(_msg, state), do: {:ok, [], state}

    @impl true
    def request({:turn, turn_id, context}, from, state) do
      script = :persistent_term.get({__MODULE__, state.core})
      {events, next_script} = script.(:turn, turn_id, context, state)

      {:ok, [{:reply, from, :ok} | Enum.map(events, &{:event, turn_id, &1})],
       %{state | turn: turn_id, script: next_script}}
    end

    def request({:tool_result, turn_id, call_id, exec_id, result}, from, state) do
      {events, next_script} =
        if is_function(state.script, 5),
          do: state.script.(:tool_result, turn_id, call_id, exec_id, result),
          else: state.script.(:tool_result, turn_id, call_id, result)

      {:ok, [{:reply, from, :ok} | Enum.map(events, &{:event, turn_id, &1})],
       %{state | script: next_script}}
    end

    def request({:approval, turn_id, approval_id, decision}, from, state) do
      {events, next_script} = state.script.(:approval, turn_id, approval_id, decision)

      {:ok, [{:reply, from, :ok} | Enum.map(events, &{:event, turn_id, &1})],
       %{state | script: next_script}}
    end

    def request(:abort, from, state), do: {:ok, [{:reply, from, :ok}], state}
    def request(:close, from, state), do: {:ok, [{:reply, from, :ok}], state}
  end

  # Audit hook that records every before_tool/after_tool input and optionally denies.
  defmodule AuditHook do
    @behaviour Helyx.Hook

    @impl true
    def limit(_point), do: 5_000

    @impl true
    def before_tool(input) do
      core = Helyx.Tool.context().core
      {test, mode} = :persistent_term.get({__MODULE__, core})
      send(test, {:hook, :before_tool, input})

      case mode do
        :allow -> :allow
        {:deny, reason} -> {:deny, reason}
        fun when is_function(fun, 1) -> fun.(input)
      end
    end

    @impl true
    def after_tool(input) do
      core = Helyx.Tool.context().core
      {test, _mode} = :persistent_term.get({__MODULE__, core})
      send(test, {:hook, :after_tool, input, input.result})
      :keep
    end
  end

  # Probe tool supporting progress, ask, nested child calls, and in-run Store inspection.
  defmodule ProbeTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "probe"

    @impl true
    def description, do: "inspects tool context and exercises asks/progress/nesting"

    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(args, _cwd) do
      ctx = Helyx.Tool.context()
      {test, sessions_dir} = :persistent_term.get({__MODULE__, ctx.core})
      send(test, {:probe_ctx, args["tag"], ctx})

      if args["check_store"] && is_binary(sessions_dir) do
        {:ok, resumed} = Store.load_session(Helyx.Core.store(ctx.core), ctx.session_id)
        send(test, {:probe_store, args["tag"], resumed.tool_executions})
      end

      if args["progress"], do: Helyx.Tool.progress(args["progress"])

      if args["ask"] do
        {:ok, %{"ok" => true}} = Helyx.Tool.ask(%{"prompt" => args["ask"]})
      end

      if args["block_nested_parent"] do
        ref = Helyx.Tool.start_call("probe", %{"tag" => "child_ok"})

        receive do
          {^ref, {:ok, _}} ->
            send(test, {:parent_after_child, ctx.execution_id})

            receive do
              :never -> :ok
            end
        end
      end

      if args["block_until"] do
        send(test, {:probe_blocked, args["tag"], self()})

        receive do
          :release -> :ok
        end
      end

      if args["nest"] do
        child_args =
          Map.merge(
            %{"tag" => "child", "check_store" => true, "progress" => "child-step"},
            if(args["nest_ask"], do: %{"ask" => args["nest_ask"]}, else: %{})
          )

        ref = Helyx.Tool.start_call("probe", child_args)

        receive do
          {^ref, {:ok, text}} -> {:ok, "parent:" <> text}
          {^ref, other} -> {:error, "child failed: " <> inspect(other)}
        end
      else
        {:ok, "ok:" <> to_string(args["tag"])}
      end
    end
  end

  # Side-effecting mail draft tool backed by an Agent fake destination keyed by execution_id.
  defmodule MailDraftTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "create_draft"

    @impl true
    def description, do: "creates a mail draft keyed by execution_id"

    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def concurrent?, do: true

    @impl true
    def run(args, _cwd) do
      ctx = Helyx.Tool.context()
      {dest, test} = :persistent_term.get({__MODULE__, ctx.core})
      exec_id = ctx.execution_id

      status =
        Agent.get_and_update(dest, fn state ->
          if Map.has_key?(state.drafts, exec_id) do
            {{:duplicate, state.drafts[exec_id]}, %{state | dupes: state.dupes + 1}}
          else
            draft = %{id: "draft-#{map_size(state.drafts) + 1}", exec_id: exec_id, args: args}
            {{:created, draft}, %{state | drafts: Map.put(state.drafts, exec_id, draft)}}
          end
        end)

      send(test, {:draft_written, args["tag"], exec_id, status})

      if args["block"] do
        receive do
          :release -> :ok
        end
      end

      {:ok, inspect(status)}
    end
  end

  # Side-effecting document revision publisher with ambiguous/unconfirmed writes.
  defmodule DocPublishTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "publish_revision"

    @impl true
    def description, do: "publishes a document revision keyed by execution_id"

    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(args, _cwd) do
      ctx = Helyx.Tool.context()
      {pub, test} = :persistent_term.get({__MODULE__, ctx.core})
      exec_id = ctx.execution_id

      rev =
        Agent.get_and_update(pub, fn state ->
          case Map.fetch(state.by_exec, exec_id) do
            {:ok, existing} ->
              {{:already_committed, existing}, state}

            :error ->
              entry = %{
                rev: state.next_rev,
                exec_id: exec_id,
                doc: args["doc"],
                body: args["body"]
              }

              next = %{
                state
                | next_rev: state.next_rev + 1,
                  by_exec: Map.put(state.by_exec, exec_id, entry)
              }

              {{:committed, entry}, next}
          end
        end)

      send(test, {:doc_published, exec_id, rev})

      if args["drop_confirmation"] do
        receive do
          :never -> :ok
        end
      end

      {:ok, inspect(rev)}
    end
  end

  defp register_pt(key, value) do
    :persistent_term.put(key, value)
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  defp assistant_calls_script(calls_per_turn) do
    fn :turn, _turn_id, _ctx, _state ->
      calls = Agent.get_and_update(calls_per_turn, fn [head | tail] -> {head, tail} end)
      pending = MapSet.new(calls, & &1.id)

      events =
        Enum.map(calls, &{:tool_call, &1}) ++
          [{:message_end, :tool_use, nil}] ++
          Enum.map(calls, &{:tool_request, &1.id, &1.name, &1.arguments})

      {events, result_collector(pending)}
    end
  end

  defp result_collector(pending) do
    fn :tool_result, _turn_id, call_id, result ->
      remaining = MapSet.delete(pending, call_id)

      if MapSet.size(remaining) == 0 do
        {[
           {:tool_result, call_id, result},
           {:text_delta, "done"},
           {:done, %{stop_reason: :end_turn, usage: nil}}
         ], nil}
      else
        {[{:tool_result, call_id, result}], result_collector(remaining)}
      end
    end
  end

  defp hook_entries(dir, session_id) do
    case Store.with_db(dir, &Store.list_entries/1) do
      {:ok, {:ok, rows}} ->
        for %{session_id: ^session_id, type: "hook", payload: entry} <- rows, do: entry

      _ ->
        []
    end
  end

  @tag :tmp_dir
  test "correlates execution_id across context, hooks, audit, asks, progress, results, nested calls, and unmapped requests",
       %{tmp_dir: dir} do
    core =
      start_core([ScriptProvider, AuditHook, ProbeTool],
        sessions_dir: dir
      )

    register_pt({AuditHook, core}, {self(), :allow})
    register_pt({ProbeTool, core}, {self(), dir})

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             # Turn 1: single call exercising progress + ask + nested child call.
             [
               %Message.ToolCall{
                 id: "c1",
                 name: "probe",
                 arguments: %{
                   "tag" => "t1",
                   "progress" => "step-1",
                   "ask" => "approve?",
                   "nest" => true
                 }
               }
             ],
             # Turn 2: two calls with identical args in one message, reusing "c1".
             [
               %Message.ToolCall{id: "c1", name: "probe", arguments: %{"tag" => "dup"}},
               %Message.ToolCall{id: "c2", name: "probe", arguments: %{"tag" => "dup"}}
             ],
             # Turn 3: deliberate retry of the same logical operation with reused call_id "c1".
             [
               %Message.ToolCall{id: "c1", name: "probe", arguments: %{"tag" => "dup"}}
             ]
           ]
         end},
        id: :turns_agent
      )

    register_pt({ScriptProvider, core}, assistant_calls_script(turns))

    {:ok, session} = Sessions.start(core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(session, answers: true)

    # Turn 1: answer the ask when it arrives and collect all turn events.
    :ok = Session.prompt(session, "run probe")

    assert_receive {:helyx_event, %{type: :ask, data: ask}}
    assert is_binary(ask.execution_id)
    assert ask.call_id == "c1"

    snap =
      Task.async(fn ->
        {:ok, snap, _ref} = Session.subscribe(session)
        snap
      end)
      |> Task.await()

    assert [%{ask_id: ask_id, execution_id: snap_exec_id}] = snap.asks
    assert ask_id == ask.ask_id
    assert snap_exec_id == ask.execution_id

    :ok = Session.answer(session, ask.ask_id, %{"ok" => true})
    events1 = collect_until(:turn_end)
    turn1_id = List.last(events1).turn_id

    [%{message: %Message{role: :assistant, id: msg1_id}}] =
      Enum.filter(
        of_type(events1, :message_end),
        &(&1.message.role == :assistant and &1.message.stop_reason == :tool_use)
      )

    expected_t1_exec = "#{msg1_id}:0"
    assert ask.execution_id == expected_t1_exec

    # Parent tool context + nested child tool context.
    assert_receive {:probe_ctx, "t1", parent_ctx}
    assert parent_ctx.execution_id == expected_t1_exec
    assert parent_ctx.message_id == msg1_id
    assert parent_ctx.turn_id == turn1_id
    assert parent_ctx.session_id == session.id
    refute Map.has_key?(parent_ctx, :parent_execution_id)

    assert_receive {:probe_ctx, "child", child_ctx}
    assert child_ctx.parent_execution_id == expected_t1_exec
    assert String.starts_with?(child_ctx.execution_id, expected_t1_exec <> "/")
    assert child_ctx.message_id == msg1_id
    assert child_ctx.turn_id == turn1_id

    # Nested tool_execution was persisted in Store BEFORE the child tool executed.
    assert_receive {:probe_store, "child", persisted_execs}

    assert Enum.any?(persisted_execs, fn entry ->
             entry.execution_id == child_ctx.execution_id and
               entry.parent_execution_id == expected_t1_exec and
               entry.parent_call_id == "c1" and
               entry.tool == "probe" and
               entry.turn_id == turn1_id
           end)

    # Hooks received identical execution_ids for parent and nested child.
    assert_receive {:hook, :before_tool,
                    %{call_id: "c1", execution_id: ^expected_t1_exec, message_id: ^msg1_id}}

    assert_receive {:hook, :after_tool, %{call_id: "c1", execution_id: ^expected_t1_exec},
                    {:ok, _}}

    child_exec_id = child_ctx.execution_id

    assert_receive {:hook, :before_tool,
                    %{
                      execution_id: ^child_exec_id,
                      parent_execution_id: ^expected_t1_exec,
                      parent_call_id: "c1",
                      message_id: ^msg1_id
                    }}

    assert_receive {:hook, :after_tool,
                    %{execution_id: ^child_exec_id, parent_execution_id: ^expected_t1_exec},
                    {:ok, _}}

    # Tool progress events carried execution_id (and parent_execution_id for nested child).
    updates = of_type(events1, :tool_execution_update)
    assert Enum.any?(updates, &(&1.call_id == "c1" and &1.execution_id == expected_t1_exec))

    assert Enum.any?(
             updates,
             &(&1.execution_id == child_exec_id and &1.parent_execution_id == expected_t1_exec)
           )

    # Recorded tool_execution_end preserves provider call_id and carries execution_id.
    assert [%{message: %Message{tool_call_id: "c1", execution_id: ^expected_t1_exec}}] =
             of_type(events1, :tool_execution_end)

    # Hook audit entries in SQLite carry execution_id and parent_execution_id.
    audits = hook_entries(dir, session.id)

    assert Enum.any?(
             audits,
             &(&1["point"] == "before_tool" and &1["execution_id"] == expected_t1_exec)
           )

    assert Enum.any?(
             audits,
             &(&1["point"] == "before_tool" and
                 &1["execution_id"] == child_exec_id and
                 &1["parent_execution_id"] == expected_t1_exec)
           )

    # Turn 2: two identical-arg calls in one assistant message get distinct execution_ids,
    # and reused call_id "c1" gets a new execution_id distinct from Turn 1.
    :ok = Session.prompt(session, "identical calls")
    events2 = collect_until(:turn_end)

    [%{message: r2a}, %{message: r2b}] = of_type(events2, :tool_execution_end)
    assert r2a.execution_id != r2b.execution_id
    assert r2a.execution_id != expected_t1_exec
    assert r2b.execution_id != expected_t1_exec

    # Turn 3: deliberate retry gets a fresh execution_id distinct from earlier attempts.
    :ok = Session.prompt(session, "retry")
    events3 = collect_until(:turn_end)
    [%{message: r3}] = of_type(events3, :tool_execution_end)
    assert r3.tool_call_id == "c1"
    assert r3.execution_id not in [expected_t1_exec, r2a.execution_id, r2b.execution_id]

    # Unmapped harness-style tool_request (arrives with no assistant tool_call yet):
    # persists "x:..." in Store BEFORE tool runs, and keeps the exact same execution_id
    # even if the provider later emits tool_call + tool_result for that call_id.
    register_pt(
      {ScriptProvider, core},
      fn :turn, _turn_id, _ctx, _state ->
        call = %Message.ToolCall{
          id: "mcp_1",
          name: "probe",
          arguments: %{"tag" => "mcp", "check_store" => true}
        }

        {[{:tool_request, call.id, call.name, call.arguments}],
         fn :tool_result, _tid, "mcp_1", result ->
           {[
              {:tool_call, call},
              {:message_end, :tool_use, nil},
              {:tool_result, "mcp_1", result},
              {:text_delta, "done"},
              {:done, %{stop_reason: :end_turn, usage: nil}}
            ], nil}
         end}
      end
    )

    :ok = Session.prompt(session, "unmapped mcp call")
    events4 = collect_until(:turn_end)

    assert_receive {:probe_ctx, "mcp", mcp_ctx}
    assert String.starts_with?(mcp_ctx.execution_id, "x:")
    assert is_nil(mcp_ctx.message_id)

    assert_receive {:probe_store, "mcp", mcp_persisted}

    assert Enum.any?(mcp_persisted, fn entry ->
             entry.execution_id == mcp_ctx.execution_id and
               entry.call_id == "mcp_1" and
               entry.tool == "probe"
           end)

    mcp_exec_id = mcp_ctx.execution_id

    assert [%{message: %Message{tool_call_id: "mcp_1", execution_id: ^mcp_exec_id}}] =
             of_type(events4, :tool_execution_end)

    # In-memory session (sessions_dir: nil) populates execution_id in-process without persistence.
    mem_core = start_core([ScriptProvider, AuditHook, ProbeTool], [])
    register_pt({AuditHook, mem_core}, {self(), :allow})
    register_pt({ProbeTool, mem_core}, {self(), nil})

    mem_turns =
      start_supervised!(
        {Agent,
         fn -> [[%Message.ToolCall{id: "m1", name: "probe", arguments: %{"tag" => "mem"}}]] end},
        id: :mem_turns
      )

    register_pt({ScriptProvider, mem_core}, assistant_calls_script(mem_turns))
    {:ok, mem_session} = Sessions.start(mem_core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(mem_session)
    :ok = Session.prompt(mem_session, "in memory")
    mem_events = collect_until(:turn_end)

    assert_receive {:probe_ctx, "mem", mem_ctx}
    assert is_binary(mem_ctx.execution_id)
    mem_exec_id = mem_ctx.execution_id

    assert [%{message: %Message{execution_id: ^mem_exec_id}}] =
             of_type(mem_events, :tool_execution_end)
  end

  @tag :tmp_dir
  test "mail draft recovery: crash/restart, delayed duplicate, concurrent calls, revoked access, and older transcript",
       %{tmp_dir: dir} do
    dest = start_supervised!({Agent, fn -> %{drafts: %{}, dupes: 0} end}, id: :mail_dest)
    core = start_core([ScriptProvider, AuditHook, MailDraftTool], sessions_dir: dir)
    register_pt({AuditHook, core}, {self(), :allow})
    register_pt({MailDraftTool, core}, {dest, self()})

    # 1. Crash after external draft write, before tool_result is saved.
    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               %Message.ToolCall{
                 id: "draft_1",
                 name: "create_draft",
                 arguments: %{"tag" => "crash1", "to" => "a@example.com", "block" => true}
               }
             ]
           ]
         end},
        id: :mail_turns_1
      )

    register_pt({ScriptProvider, core}, assistant_calls_script(turns))
    {:ok, session} = Sessions.start(core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "draft email")

    assert_receive {:draft_written, "crash1", crashed_exec_id, {:created, draft1}}
    stop_session(session, &Process.exit(&1, :kill))

    # Resume repairs the open call with the exact execution_id and interrupted warning.
    {:ok, resumed, _} = Sessions.resume(core, id: session.id)
    {:ok, snap, _ref} = Session.subscribe(resumed)

    repaired =
      Enum.find(snap.messages, &(&1.role == :tool_result and &1.tool_call_id == "draft_1"))

    assert repaired.execution_id == crashed_exec_id
    assert repaired.is_error == true
    assert Message.text(repaired) =~ "Check its effects before you repeat it."

    # Recovery reconciles against the destination using execution_id -> finds existing draft,
    # creating zero duplicates.
    existing = Agent.get(dest, &Map.get(&1.drafts, repaired.execution_id))
    assert existing == draft1
    assert Agent.get(dest, &map_size(&1.drafts)) == 1

    # Delayed duplicate delivery for the same execution_id is rejected idempotently.
    dup_status =
      Agent.get_and_update(dest, fn state ->
        if Map.has_key?(state.drafts, crashed_exec_id) do
          {{:duplicate, state.drafts[crashed_exec_id]}, %{state | dupes: state.dupes + 1}}
        else
          {:unexpected, state}
        end
      end)

    assert dup_status == {:duplicate, draft1}
    assert Agent.get(dest, &{map_size(&1.drafts), &1.dupes}) == {1, 1}

    # 2. Concurrent calls with identical args: one finishes, one crashes mid-flight.
    turns2 =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               %Message.ToolCall{
                 id: "c_ok",
                 name: "create_draft",
                 arguments: %{"tag" => "ok", "to" => "team@example.com", "body" => "same"}
               },
               %Message.ToolCall{
                 id: "c_crash",
                 name: "create_draft",
                 arguments: %{
                   "tag" => "stuck",
                   "to" => "team@example.com",
                   "body" => "same",
                   "block" => true
                 }
               }
             ]
           ]
         end},
        id: :mail_turns_2
      )

    register_pt({ScriptProvider, core}, assistant_calls_script(turns2))
    :ok = Session.prompt(resumed, "send two concurrent drafts")

    assert_receive {:draft_written, "ok", ok_exec_id, {:created, _}}
    assert_receive {:draft_written, "stuck", stuck_exec_id, {:created, _}}
    assert ok_exec_id != stuck_exec_id
    # Wait until the completed call's tool_execution_end is persisted before crashing the second.
    assert_receive {:helyx_event,
                    %{type: :tool_execution_end, data: %{message: %{tool_call_id: "c_ok"}}}}

    stop_session(resumed, &Process.exit(&1, :kill))

    {:ok, resumed2, _} = Sessions.resume(core, id: session.id)
    {:ok, snap2, _ref} = Session.subscribe(resumed2)
    results2 = Enum.filter(snap2.messages, &(&1.role == :tool_result))

    ok_msg = Enum.find(results2, &(&1.tool_call_id == "c_ok"))
    stuck_msg = Enum.find(results2, &(&1.tool_call_id == "c_crash"))
    assert ok_msg.execution_id == ok_exec_id and ok_msg.is_error == false
    assert stuck_msg.execution_id == stuck_exec_id and stuck_msg.is_error == true
    assert Agent.get(dest, &map_size(&1.drafts)) == 3

    # 3. Revoked access on restart: before_tool denies the call, tool never runs.
    :persistent_term.put({AuditHook, core}, {self(), {:deny, "mail access revoked"}})

    turns3 =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               %Message.ToolCall{
                 id: "c_denied",
                 name: "create_draft",
                 arguments: %{"tag" => "denied"}
               }
             ]
           ]
         end},
        id: :mail_turns_3
      )

    register_pt({ScriptProvider, core}, assistant_calls_script(turns3))
    :ok = Session.prompt(resumed2, "try again after revoke")
    events_denied = collect_until(:turn_end)

    refute_received {:draft_written, "denied", _, _}
    assert Agent.get(dest, &map_size(&1.drafts)) == 3

    [%{message: denied_msg}] = of_type(events_denied, :tool_execution_end)
    assert denied_msg.is_error == true
    assert Message.text(denied_msg) =~ "mail access revoked"

    assert Enum.any?(
             hook_entries(dir, session.id),
             &(&1["answer"] == "deny" and &1["execution_id"] == denied_msg.execution_id)
           )

    stop_session(resumed2, fn _ -> Sessions.stop(resumed2) end)

    # 4. Older pre-#1008 transcript (no execution_id stored on message JSON) backfills on resume.
    old_sid = "OLDTRANS0001"
    {:ok, handle} = Store.create_session(Helyx.Core.store(core), old_sid, nil, "script/ok")
    call0 = %Message.ToolCall{id: "old_0", name: "create_draft", arguments: %{}}
    call1 = %Message.ToolCall{id: "old_1", name: "create_draft", arguments: %{}}

    assistant = %Message{
      role: :assistant,
      id: "OLDMSG000001",
      content: [call0, call1],
      stop_reason: :tool_use
    }

    old_result = %{
      Message.tool_result(call0, {:ok, "done"})
      | id: "OLDRES000001",
        execution_id: nil
    }

    {:ok, handle} =
      Store.append_message(handle, %{
        Message.user("legacy")
        | id: "OLDUSR000001",
          origin: %{kind: :user, id: nil}
      })

    {:ok, handle} = Store.append_message(handle, assistant)
    {:ok, _handle} = Store.append_message(handle, old_result)

    # Seed destination as if call1 had applied externally under its deterministic execution_id.
    Agent.update(dest, fn state ->
      %{state | drafts: Map.put(state.drafts, "OLDMSG000001:1", %{id: "legacy-draft"})}
    end)

    {:ok, legacy_session, _} = Sessions.resume(core, id: old_sid)
    {:ok, legacy_snap, _ref} = Session.subscribe(legacy_session)
    legacy_results = Enum.filter(legacy_snap.messages, &(&1.role == :tool_result))

    assert [
             %Message{tool_call_id: "old_0", execution_id: "OLDMSG000001:0", is_error: false},
             %Message{tool_call_id: "old_1", execution_id: "OLDMSG000001:1", is_error: true}
           ] = legacy_results

    assert %{id: "legacy-draft"} = Agent.get(dest, &Map.get(&1.drafts, "OLDMSG000001:1"))
  end

  @tag :tmp_dir
  test "document revision publish: unconfirmed write stays unknown until reconciled by execution_id",
       %{tmp_dir: dir} do
    pub = start_supervised!({Agent, fn -> %{next_rev: 1, by_exec: %{}} end}, id: :doc_pub)
    core = start_core([ScriptProvider, DocPublishTool], sessions_dir: dir)
    register_pt({DocPublishTool, core}, {pub, self()})

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               %Message.ToolCall{
                 id: "pub_1",
                 name: "publish_revision",
                 arguments: %{"doc" => "spec", "body" => "v2", "drop_confirmation" => true}
               }
             ],
             [
               %Message.ToolCall{
                 id: "pub_1",
                 name: "publish_revision",
                 arguments: %{"doc" => "spec", "body" => "v3"}
               }
             ]
           ]
         end},
        id: :doc_turns
      )

    register_pt({ScriptProvider, core}, assistant_calls_script(turns))

    {:ok, session} = Sessions.start(core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "publish v2")

    # External write succeeded, then session stopped before confirming.
    assert_receive {:doc_published, exec_id_1, {:committed, %{rev: 1, body: "v2"}}}
    stop_session(session, &Process.exit(&1, :kill))

    # On resume, the outcome remains unknown (interrupted error carrying execution_id).
    {:ok, resumed, _} = Sessions.resume(core, id: session.id)
    {:ok, snap, _ref} = Session.subscribe(resumed)

    repaired = Enum.find(snap.messages, &(&1.role == :tool_result and &1.tool_call_id == "pub_1"))
    assert repaired.execution_id == exec_id_1
    assert repaired.is_error == true
    assert Message.text(repaired) =~ "may have run in full, in part, or not at all"

    # Reconciling by execution_id when the publisher is temporarily unavailable keeps
    # the outcome unknown (never blindly re-publishing) until lookup succeeds.
    assert :unavailable ==
             Agent.get(pub, fn _ -> :unavailable end)

    # Once reachable, reconciling by execution_id resolves the ambiguous write without
    # creating a duplicate v2.
    assert %{rev: 1, body: "v2"} = Agent.get(pub, &Map.get(&1.by_exec, repaired.execution_id))
    assert Agent.get(pub, &map_size(&1.by_exec)) == 1

    # A deliberate subsequent publish attempt receives a fresh execution_id.
    :ok = Session.prompt(resumed, "publish v3")
    events2 = collect_until(:turn_end)

    assert_receive {:doc_published, exec_id_2, {:committed, %{rev: 2, body: "v3"}}}
    assert exec_id_2 != exec_id_1

    assert [%{message: %Message{execution_id: ^exec_id_2, is_error: false}}] =
             of_type(events2, :tool_execution_end)
  end

  @tag :tmp_dir
  @tag capture_log: true
  test "fail-closed store persistence, partial approval, nested ask parent_execution_id, unmapped resume/fork, duplicate call_ids, explicit correlation, hard cap, concurrent origins, unjoined recovery, and codec/fold bounds",
       %{tmp_dir: dir} do
    dest = start_supervised!({Agent, fn -> %{drafts: %{}, dupes: 0} end}, id: :edge_dest)
    core = start_core([ScriptProvider, AuditHook, ProbeTool, MailDraftTool], sessions_dir: dir)
    store = Helyx.Core.store(core)
    register_pt({AuditHook, core}, {self(), :allow})
    register_pt({ProbeTool, core}, {self(), dir})
    register_pt({MailDraftTool, core}, {dest, self()})

    # 1. Partial-message approval hook persists tool_execution BEFORE running, and nested ask
    #    carries both execution_id and parent_execution_id.
    register_pt(
      {AuditHook, core},
      {self(),
       fn input ->
         if input.provider != nil do
           {:ok, loaded} = Store.load_session(store, input.session_id)
           send(self(), {:checked_approval_store, input.execution_id, loaded.tool_executions})

           send(
             elem(:persistent_term.get({ProbeTool, core}), 0),
             {:approval_store, input.execution_id, loaded.tool_executions}
           )
         end

         :allow
       end}
    )

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        call = %Message.ToolCall{id: "ap1", name: "Bash", arguments: %{"command" => "ls"}}

        {[
           {:tool_call, call},
           {:approval, "req_1", "ap1"}
         ],
         fn :approval, _tid, "req_1", :allow ->
           {[
              {:tool_result, "ap1", {:ok, "listed"}},
              {:done, %{stop_reason: :end_turn, usage: nil}}
            ], nil}
         end}
      end
    )

    {:ok, s_ap} = Sessions.start(core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(s_ap, answers: true)
    :ok = Session.prompt(s_ap, "approve partial")
    _ap_events = collect_until(:turn_end)

    assert_receive {:approval_store, ap_exec_id, ap_execs}

    assert Enum.any?(ap_execs, fn e ->
             e.execution_id == ap_exec_id and e.call_id == "ap1" and is_binary(e.message_id)
           end)

    # Nested ask carries both nested execution_id and parent_execution_id.
    register_pt({AuditHook, core}, {self(), :allow})

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        call = %Message.ToolCall{
          id: "nask1",
          name: "probe",
          arguments: %{"tag" => "p", "nest" => true, "nest_ask" => "child-ok?"}
        }

        {[
           {:tool_call, call},
           {:message_end, :tool_use, nil},
           {:tool_request, call.id, call.name, call.arguments}
         ],
         fn :tool_result, _tid, "nask1", result ->
           {[{:tool_result, "nask1", result}, {:done, %{stop_reason: :end_turn, usage: nil}}],
            nil}
         end}
      end
    )

    :ok = Session.prompt(s_ap, "nested ask")
    assert_receive {:helyx_event, %{type: :ask, data: nested_ask}}
    assert is_binary(nested_ask.execution_id)
    assert is_binary(nested_ask.parent_execution_id)
    assert String.starts_with?(nested_ask.execution_id, nested_ask.parent_execution_id <> "/")
    :ok = Session.answer(s_ap, nested_ask.ask_id, %{"ok" => true})
    _ = collect_until(:turn_end)

    # Nested execution completion status is folded as :completed in Store.
    {:ok, loaded_ap} = Store.load_session(store, s_ap.id)

    assert Enum.any?(loaded_ap.tool_executions, fn e ->
             e.execution_id == nested_ask.execution_id and e.status == :completed
           end)

    stop_session(s_ap, fn _ -> Sessions.stop(s_ap) end)

    # 2. Store failure (read-only DB) fails closed BEFORE executing external side effects
    #    for persisted, partial, unmapped, and nested tool calls.
    {:ok, s_ro} = Sessions.start(core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(s_ro)

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        :ok = Store.execute(store, "PRAGMA query_only = ON")
        call = %Message.ToolCall{id: "ro1", name: "create_draft", arguments: %{"tag" => "ro"}}

        {[{:tool_request, call.id, call.name, call.arguments}],
         fn :tool_result, _tid, "ro1", result ->
           send(elem(:persistent_term.get({ProbeTool, core}), 0), {:ro_result, result})
           {[{:done, %{stop_reason: :end_turn, usage: nil}}], nil}
         end}
      end
    )

    :ok = Session.prompt(s_ro, "read only")
    _ = collect_until(:turn_end)
    assert_receive {:ro_result, {:error, ro_err}}
    assert ro_err =~ "persistence failed"
    refute_received {:draft_written, "ro", _, _}
    assert Agent.get(dest, &map_size(&1.drafts)) == 0
    :ok = Store.execute(store, "PRAGMA query_only = OFF")
    stop_session(s_ro, fn _ -> Sessions.stop(s_ro) end)

    # 3. Unmapped x:... execution ID is preserved across BOTH resume AND fork when session
    #    crashes after assistant message_end and before tool_result.
    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        call = %Message.ToolCall{id: "u1", name: "create_draft", arguments: %{"tag" => "u1"}}

        {[{:tool_request, call.id, call.name, call.arguments}],
         fn :tool_result, _tid, "u1", _result ->
           {[{:tool_call, call}, {:message_end, :tool_use, nil}], nil}
         end}
      end
    )

    {:ok, s_unmap} = Sessions.start(core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(s_unmap)
    :ok = Session.prompt(s_unmap, "unmapped then crash")
    assert_receive {:draft_written, "u1", unmapped_exec_id, {:created, _}}
    assert String.starts_with?(unmapped_exec_id, "x:")
    assert_receive {:helyx_event, %{type: :message_end, data: %{message: %{role: :assistant}}}}
    stop_session(s_unmap, &Process.exit(&1, :kill))

    {:ok, s_unmap_resumed, _} = Sessions.resume(core, id: s_unmap.id)
    {:ok, snap_resumed, _} = Session.subscribe(s_unmap_resumed)

    assert %Message{tool_call_id: "u1", execution_id: ^unmapped_exec_id, is_error: true} =
             Enum.find(snap_resumed.messages, &(&1.role == :tool_result))

    {:ok, s_unmap_forked} = Sessions.fork(core, s_unmap.id)
    {:ok, snap_forked, _} = Session.subscribe(s_unmap_forked)

    assert %Message{tool_call_id: "u1", execution_id: ^unmapped_exec_id, is_error: true} =
             Enum.find(snap_forked.messages, &(&1.role == :tool_result))

    stop_session(s_unmap_resumed, fn _ -> Sessions.stop(s_unmap_resumed) end)
    stop_session(s_unmap_forked, fn _ -> Sessions.stop(s_unmap_forked) end)

    # 4. Duplicate provider call_ids in one assistant message requested sequentially before
    #    echoing results reserve distinct positions (:0 and :1).
    dup_c1 = %Message.ToolCall{id: "dup_same", name: "probe", arguments: %{"tag" => "d0"}}
    dup_c2 = %Message.ToolCall{id: "dup_same", name: "probe", arguments: %{"tag" => "d1"}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[
           {:tool_call, dup_c1},
           {:tool_call, dup_c2},
           {:message_end, :tool_use, nil},
           {:tool_request, dup_c1.id, dup_c1.name, dup_c1.arguments}
         ],
         fn :tool_result, _tid, "dup_same", r1 ->
           {[{:tool_request, dup_c2.id, dup_c2.name, dup_c2.arguments}],
            fn :tool_result, _tid, "dup_same", r2 ->
              {[
                 {:tool_result, "dup_same", r1},
                 {:tool_result, "dup_same", r2},
                 {:done, %{stop_reason: :end_turn, usage: nil}}
               ], nil}
            end}
         end}
      end
    )

    {:ok, s_dup} = Sessions.start(core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(s_dup)
    :ok = Session.prompt(s_dup, "dup ids")
    dup_events = collect_until(:turn_end)

    assert_receive {:probe_ctx, "d0", ctx_d0}
    assert_receive {:probe_ctx, "d1", ctx_d1}
    assert ctx_d0.execution_id != ctx_d1.execution_id
    assert String.ends_with?(ctx_d0.execution_id, ":0")
    assert String.ends_with?(ctx_d1.execution_id, ":1")

    [%{message: rd0}, %{message: rd1}] = of_type(dup_events, :tool_execution_end)
    assert rd0.execution_id == ctx_d0.execution_id
    assert rd1.execution_id == ctx_d1.execution_id

    # 5. Explicit execution_id correlation: stale 4-tuple reply arriving BEFORE Call 2's
    #    tool_request is rejected, while two approved native calls reusing an ID with identical
    #    valid results BOTH succeed.
    seq_c1 = %Message.ToolCall{id: "reuse", name: "probe", arguments: %{"tag" => "first"}}
    seq_c2 = %Message.ToolCall{id: "reuse", name: "probe", arguments: %{"tag" => "second"}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[
           {:tool_call, seq_c1},
           {:message_end, :tool_use, nil},
           {:tool_request, seq_c1.id, seq_c1.name, seq_c1.arguments}
         ],
         fn :tool_result, _tid, "reuse", exec_id_1, r1 ->
           {[
              {:tool_result, "reuse", exec_id_1, r1},
              {:tool_call, seq_c2},
              {:message_end, :tool_use, nil},
              # Stale duplicate carrying Call 1's execution_id BEFORE Call 2's tool_request!
              {:tool_result, "reuse", exec_id_1, r1},
              {:tool_request, seq_c2.id, seq_c2.name, seq_c2.arguments}
            ],
            fn :tool_result, _tid, "reuse", exec_id_2, r2 ->
              {[
                 # Stale 4-tuple carrying Call 1's execution_id is rejected
                 {:tool_result, "reuse", exec_id_1, r1},
                 # Genuine 4-tuple carrying Call 2's execution_id closes Call 2
                 {:tool_result, "reuse", exec_id_2, r2},
                 {:done, %{stop_reason: :end_turn, usage: nil}}
               ], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_dup, "delayed dup")
    delay_events = collect_until(:turn_end)

    assert [%{message: m_first}, %{message: m_second}] =
             of_type(delay_events, :tool_execution_end)

    assert Message.text(m_first) == "ok:first"
    assert Message.text(m_second) == "ok:second"

    # Two approved native calls reusing the same call_id and returning identical results.
    nat1 = %Message.ToolCall{id: "nat_reuse", name: "Bash", arguments: %{"cmd" => "1"}}
    nat2 = %Message.ToolCall{id: "nat_reuse", name: "Bash", arguments: %{"cmd" => "2"}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[{:tool_call, nat1}, {:message_end, :tool_use, nil}, {:approval, "na1", "nat_reuse"}],
         fn :approval, _tid, "na1", :allow ->
           {[
              {:tool_result, "nat_reuse", {:ok, "accepted"}},
              {:tool_call, nat2},
              {:message_end, :tool_use, nil},
              {:approval, "na2", "nat_reuse"}
            ],
            fn :approval, _tid, "na2", :allow ->
              {[
                 {:tool_result, "nat_reuse", {:ok, "accepted"}},
                 {:done, %{stop_reason: :end_turn, usage: nil}}
               ], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_dup, "identical native results")
    nat_events = collect_until(:turn_end)
    assert [%{message: mn1}, %{message: mn2}] = of_type(nat_events, :tool_execution_end)
    assert Message.text(mn1) == "accepted"
    assert Message.text(mn2) == "accepted"
    assert mn1.execution_id != mn2.execution_id

    # 6. Hard per-turn cap (256) on outstanding unmapped requests: 256 succeed, 257th is
    #    refused cleanly, and binding frees slots for subsequent unmapped requests.
    cap = 256

    unmapped_step =
      fn step_fn, idx ->
        call = %Message.ToolCall{
          id: "um_#{idx}",
          name: "probe",
          arguments: %{"tag" => "u_#{idx}"}
        }

        cond do
          idx <= cap ->
            {[{:tool_request, call.id, call.name, call.arguments}],
             fn :tool_result, _tid, _id, _res -> step_fn.(step_fn, idx + 1) end}

          idx == cap + 1 ->
            {[{:tool_request, call.id, call.name, call.arguments}],
             fn :tool_result, _tid, _id, cap_res ->
               send(elem(:persistent_term.get({ProbeTool, core}), 0), {:cap_res, cap_res})
               c1 = %Message.ToolCall{id: "um_1", name: "probe", arguments: %{"tag" => "u_1"}}

               {[
                  {:tool_call, c1},
                  {:message_end, :tool_use, nil},
                  {:tool_result, "um_1", {:ok, "ok:u_1"}},
                  # Binding um_1 freed 1 slot; next unmapped request must succeed.
                  {:tool_request, "um_freed", "probe", %{"tag" => "freed"}}
                ],
                fn :tool_result, _tid, "um_freed", freed_res ->
                  send(elem(:persistent_term.get({ProbeTool, core}), 0), {:freed_res, freed_res})
                  {[{:done, %{stop_reason: :end_turn, usage: nil}}], nil}
                end}
             end}
        end
      end

    register_pt({ScriptProvider, core}, fn :turn, _tid, _ctx, _st ->
      unmapped_step.(unmapped_step, 1)
    end)

    :ok = Session.prompt(s_dup, "unmapped hard cap")
    cap_events = collect_until(:turn_end)
    assert_receive {:probe_ctx, "u_1", ctx_u1}
    assert_receive {:cap_res, {:error, "too many unbound tool executions in one turn"}}
    assert_receive {:freed_res, {:ok, "ok:freed"}}
    assert [%{message: ru1}] = of_type(cap_events, :tool_execution_end)
    assert ru1.execution_id == ctx_u1.execution_id

    # 6a. Binding an unmapped request reserves {msg_id, 0} in claimed so a second identical
    #     call_id in the same assistant message receives :1 in both tool context and result.
    bind_c1 = %Message.ToolCall{id: "dup_bind", name: "probe", arguments: %{"tag" => "db0"}}
    bind_c2 = %Message.ToolCall{id: "dup_bind", name: "probe", arguments: %{"tag" => "db1"}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[{:tool_request, bind_c1.id, bind_c1.name, bind_c1.arguments}],
         fn :tool_result, _tid, "dup_bind", r1 ->
           {[
              {:tool_call, bind_c1},
              {:tool_call, bind_c2},
              {:message_end, :tool_use, nil},
              {:tool_request, bind_c2.id, bind_c2.name, bind_c2.arguments}
            ],
            fn :tool_result, _tid, "dup_bind", r2 ->
              {[
                 {:tool_result, "dup_bind", r1},
                 {:tool_result, "dup_bind", r2},
                 {:done, %{stop_reason: :end_turn, usage: nil}}
               ], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_dup, "bind reserves claimed")
    db_events = collect_until(:turn_end)
    assert_receive {:probe_ctx, "db0", ctx_db0}
    assert_receive {:probe_ctx, "db1", ctx_db1}
    assert String.starts_with?(ctx_db0.execution_id, "x:")
    assert String.ends_with?(ctx_db1.execution_id, ":1")
    assert [%{message: rdb0}, %{message: rdb1}] = of_type(db_events, :tool_execution_end)
    assert rdb0.execution_id == ctx_db0.execution_id
    assert rdb1.execution_id == ctx_db1.execution_id

    # 6b. Two concurrent joined MCP requests sharing the same origin_call_id after one approval
    #     must NOT share an execution_id: only the first consumes the approval.
    orig_call = %Message.ToolCall{id: "orig_dup", name: "probe", arguments: %{}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[
           {:tool_call, orig_call},
           {:message_end, :tool_use, nil},
           {:approval, "ap_orig", "orig_dup"}
         ],
         fn :approval, _tid, "ap_orig", :allow ->
           {[
              {:tool_request, "mcp_o1", "probe", %{"tag" => "o1", "block_until" => true},
               "orig_dup"},
              {:tool_request, "mcp_o2", "probe", %{"tag" => "o2"}, "orig_dup"}
            ],
            fn :tool_result, _tid, id1, _r1 ->
              fn_next = fn :tool_result, _tid, _id2, _r2 ->
                {[
                   {:tool_result, "orig_dup", {:ok, "done"}},
                   {:done, %{stop_reason: :end_turn, usage: nil}}
                 ], nil}
              end

              if id1 in ["mcp_o1", "mcp_o2"], do: {[], fn_next}, else: {[], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_dup, "concurrent origin")
    assert_receive {:probe_blocked, "o1", o1_pid}
    send(o1_pid, :release)
    orig_events = collect_until(:turn_end)
    assert_receive {:probe_ctx, "o1", ctx_o1}
    assert_receive {:probe_ctx, "o2", ctx_o2}
    assert String.ends_with?(ctx_o1.execution_id, ":0")
    assert ctx_o2.execution_id != ctx_o1.execution_id
    # Recorded result must keep Request 1's approved :0 ID, not Request 2's x:... ID.
    assert [%{message: %{tool_call_id: "orig_dup", execution_id: orig_end_id}}] =
             of_type(orig_events, :tool_execution_end)

    assert orig_end_id == ctx_o1.execution_id

    # 6c-pre. Joined request arriving BEFORE tool_call + mcp_call_open keeps its x:... ID
    #         (never falsely marked unjoined); unmapped request before 2 identical call_ids
    #         with 2nd request before message_end gives x:... and :1 cleanly; stale explicit
    #         execution_id is rejected even with mcp_call_open; >256 sequential :unjoined
    #         calls and >256 open mcp_call_open markers both work without cap failures.
    pre_call = %Message.ToolCall{id: "pre_orig", name: "mcp__helyx__probe", arguments: %{}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[{:tool_request, "mcp_pre_1", "probe", %{"tag" => "pre_j"}, "pre_orig"}],
         fn :tool_result, _tid, "mcp_pre_1", exec_id, res ->
           {[
              {:tool_call, pre_call},
              {:mcp_call_open, "pre_orig"},
              {:message_end, :tool_use, nil},
              {:tool_result, "pre_orig", exec_id, res},
              {:done, %{stop_reason: :end_turn, usage: nil}}
            ], nil}
         end}
      end
    )

    :ok = Session.prompt(s_dup, "joined before tool_call")
    pre_events = collect_until(:turn_end)
    assert_receive {:probe_ctx, "pre_j", ctx_pre}
    assert String.starts_with?(ctx_pre.execution_id, "x:")
    pre_exec_id = ctx_pre.execution_id

    assert [%{message: %{tool_call_id: "pre_orig", execution_id: ^pre_exec_id}}] =
             of_type(pre_events, :tool_execution_end)

    # Unmapped request precedes 2 identical call_ids, and 2nd request arrives BEFORE message_end.
    pd1 = %Message.ToolCall{id: "pdup", name: "probe", arguments: %{"tag" => "pd0"}}
    pd2 = %Message.ToolCall{id: "pdup", name: "probe", arguments: %{"tag" => "pd1"}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[{:tool_request, pd1.id, pd1.name, pd1.arguments}],
         fn :tool_result, _tid, "pdup", ex1, r1 ->
           {[
              {:tool_call, pd1},
              {:tool_call, pd2},
              {:tool_request, pd2.id, pd2.name, pd2.arguments}
            ],
            fn :tool_result, _tid, "pdup", ex2, r2 ->
              {[
                 {:message_end, :tool_use, nil},
                 {:tool_result, "pdup", ex1, r1},
                 {:tool_result, "pdup", ex2, r2},
                 {:done, %{stop_reason: :end_turn, usage: nil}}
               ], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_dup, "unmapped then partial dup")
    pd_events = collect_until(:turn_end)
    assert_receive {:probe_ctx, "pd0", ctx_pd0}
    assert_receive {:probe_ctx, "pd1", ctx_pd1}
    assert String.starts_with?(ctx_pd0.execution_id, "x:")
    assert String.ends_with?(ctx_pd1.execution_id, ":1")
    assert [%{message: mpd0}, %{message: mpd1}] = of_type(pd_events, :tool_execution_end)
    assert mpd0.execution_id == ctx_pd0.execution_id and Message.text(mpd0) == "ok:pd0"
    assert mpd1.execution_id == ctx_pd1.execution_id and Message.text(mpd1) == "ok:pd1"

    # Open mcp_call_open must NOT bypass explicit execution_id rejection on stale replies.
    stale_c = %Message.ToolCall{id: "mcp_stale", name: "mcp__helyx__probe", arguments: %{}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[
           {:tool_call, stale_c},
           {:mcp_call_open, "mcp_stale"},
           {:message_end, :tool_use, nil},
           # Stale explicit execution_id must be rejected even though mcp_stale is open!
           {:tool_result, "mcp_stale", "old_msg:0", {:ok, "stale"}},
           # Genuine unjoined result closes it with nil execution_id and "real" text.
           {:tool_result, "mcp_stale", {:ok, "real"}},
           {:done, %{stop_reason: :end_turn, usage: nil}}
         ], nil}
      end
    )

    :ok = Session.prompt(s_dup, "mcp_call_open explicit stale")
    stale_events = collect_until(:turn_end)
    assert [%{message: m_stale}] = of_type(stale_events, :tool_execution_end)
    assert Message.text(m_stale) == "real"
    assert is_nil(m_stale.execution_id)

    # 260 sequential :unjoined requests succeed without hitting the 256 unmapped queue cap.
    unjoined_step =
      fn step_fn, idx ->
        if idx <= 260 do
          {[{:tool_request, "uj_seq_#{idx}", "probe", %{"tag" => "seq_#{idx}"}, :unjoined}],
           fn :tool_result, _tid, _id, res ->
             send(elem(:persistent_term.get({ProbeTool, core}), 0), {:seq_res, idx, res})
             step_fn.(step_fn, idx + 1)
           end}
        else
          {[{:done, %{stop_reason: :end_turn, usage: nil}}], nil}
        end
      end

    register_pt({ScriptProvider, core}, fn :turn, _tid, _ctx, _st ->
      unjoined_step.(unjoined_step, 1)
    end)

    :ok = Session.prompt(s_dup, "260 unjoined sequential")
    _ = collect_until(:turn_end)
    assert_receive {:seq_res, 260, {:ok, "ok:seq_260"}}

    # 260 open mcp_call_open markers in one turn all stay unjoined on provider failure (no :259).
    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        calls =
          for i <- 1..260,
              do: %Message.ToolCall{id: "om_#{i}", name: "mcp__helyx__probe", arguments: %{}}

        evs =
          Enum.flat_map(calls, fn c -> [{:tool_call, c}, {:mcp_call_open, c.id}] end) ++
            [{:message_end, :tool_use, nil}, {:error, "provider died"}]

        {evs, nil}
      end
    )

    :ok = Session.prompt(s_dup, "260 open mcp markers")
    om_events = collect_until(:turn_end)
    om_ends = of_type(om_events, :tool_execution_end)
    assert length(om_ends) == 260
    assert Enum.all?(om_ends, &is_nil(&1.message.execution_id))
    stop_session(s_dup, fn _ -> Sessions.stop(s_dup) end)

    # 6c. Repeated unmapped call_ids before assistant message arrives preserve FIFO order;
    #     delayed duplicate arriving WHILE Call 2 is still running is rejected;
    #     second approval for one call_id reuses the exact same execution_id;
    #     lost provider echo preserves confirmed :completed status in Store.Fold;
    #     nested child completion does NOT overwrite parent recovery ID after parent crash;
    #     slot-scoped :unjoined does NOT suppress later joined/message-backed calls to same tool.
    {:ok, s_r2} = Sessions.start(core, model: "script/ok")
    {:ok, _snap, _ref} = Session.subscribe(s_r2)

    # Repeated unmapped call_id "rep_u" twice before assistant message closes.
    rep1 = %Message.ToolCall{id: "rep_u", name: "probe", arguments: %{"tag" => "rep1"}}
    rep2 = %Message.ToolCall{id: "rep_u", name: "probe", arguments: %{"tag" => "rep2"}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[{:tool_request, rep1.id, rep1.name, rep1.arguments}],
         fn :tool_result, _tid, "rep_u", r1 ->
           {[{:tool_request, rep2.id, rep2.name, rep2.arguments}],
            fn :tool_result, _tid, "rep_u", r2 ->
              {[
                 {:tool_call, rep1},
                 {:tool_call, rep2},
                 {:message_end, :tool_use, nil},
                 {:tool_result, "rep_u", r1},
                 {:tool_result, "rep_u", r2},
                 {:done, %{stop_reason: :end_turn, usage: nil}}
               ], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_r2, "repeated unmapped")
    rep_events = collect_until(:turn_end)
    assert_receive {:probe_ctx, "rep1", ctx_rep1}
    assert_receive {:probe_ctx, "rep2", ctx_rep2}
    assert ctx_rep1.execution_id != ctx_rep2.execution_id
    [%{message: mr1}, %{message: mr2}] = of_type(rep_events, :tool_execution_end)
    assert mr1.execution_id == ctx_rep1.execution_id
    assert mr2.execution_id == ctx_rep2.execution_id

    # Delayed duplicate carrying Call 1's execution_id arriving WHILE Call 2 is still running.
    run_c1 = %Message.ToolCall{id: "in_flight_dup", name: "probe", arguments: %{"tag" => "first"}}

    run_c2 = %Message.ToolCall{
      id: "in_flight_dup",
      name: "probe",
      arguments: %{"tag" => "second", "block_until" => true}
    }

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[
           {:tool_call, run_c1},
           {:message_end, :tool_use, nil},
           {:tool_request, run_c1.id, run_c1.name, run_c1.arguments}
         ],
         fn :tool_result, _tid, "in_flight_dup", exec_id_1, r1 ->
           {[
              {:tool_result, "in_flight_dup", exec_id_1, r1},
              {:tool_call, run_c2},
              {:message_end, :tool_use, nil},
              {:tool_request, run_c2.id, run_c2.name, run_c2.arguments},
              # Stale duplicate of r1 with exec_id_1 delivered WHILE run_c2 is still running!
              {:tool_result, "in_flight_dup", exec_id_1, r1}
            ],
            fn :tool_result, _tid, "in_flight_dup", exec_id_2, r2 ->
              {[
                 {:tool_result, "in_flight_dup", exec_id_2, r2},
                 {:done, %{stop_reason: :end_turn, usage: nil}}
               ], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_r2, "in flight dup")
    assert_receive {:probe_blocked, "second", blocked_pid}
    send(blocked_pid, :release)
    inflight_events = collect_until(:turn_end)
    assert [%{message: m_if1}, %{message: m_if2}] = of_type(inflight_events, :tool_execution_end)
    assert Message.text(m_if1) == "ok:first"
    assert Message.text(m_if2) == "ok:second"

    # Second approval for same call_id reuses the exact same execution_id.
    register_pt(
      {AuditHook, core},
      {self(),
       fn input ->
         send(
           elem(:persistent_term.get({ProbeTool, core}), 0),
           {:dup_approval_exec, input.call_id, input.execution_id}
         )

         :allow
       end}
    )

    ap_call = %Message.ToolCall{id: "ap_twice", name: "Bash", arguments: %{}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[{:tool_call, ap_call}, {:approval, "a1", "ap_twice"}],
         fn :approval, _tid, "a1", :allow ->
           {[{:approval, "a2", "ap_twice"}],
            fn :approval, _tid, "a2", :allow ->
              {[
                 {:tool_result, "ap_twice", {:ok, "ok"}},
                 {:done, %{stop_reason: :end_turn, usage: nil}}
               ], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_r2, "two approvals")
    ap2_events = collect_until(:turn_end)
    assert_receive {:dup_approval_exec, "ap_twice", ap_exec_1}
    assert_receive {:dup_approval_exec, "ap_twice", ap_exec_2}
    assert ap_exec_1 == ap_exec_2
    assert [%{message: %{execution_id: ^ap_exec_1}}] = of_type(ap2_events, :tool_execution_end)

    # Unjoined :unjoined slot does NOT suppress a later joined/message-backed call to same tool,
    # AND lost provider echo preserves confirmed :completed status in Store.Fold.
    register_pt({AuditHook, core}, {self(), :allow})
    uj_call = %Message.ToolCall{id: "uj_1", name: "probe", arguments: %{"tag" => "uj"}}

    ok_call = %Message.ToolCall{
      id: "uj_2",
      name: "probe",
      arguments: %{"tag" => "joined_after_uj"}
    }

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[
           {:tool_call, uj_call},
           {:tool_call, ok_call},
           {:message_end, :tool_use, nil},
           {:tool_result, "uj_1", :unjoined, {:ok, "ok:uj"}},
           {:tool_request, ok_call.id, ok_call.name, ok_call.arguments}
         ],
         fn :tool_result, _tid, "uj_2", r2 ->
           {[{:tool_result, "uj_2", r2}, {:done, %{stop_reason: :end_turn, usage: nil}}], nil}
         end}
      end
    )

    :ok = Session.prompt(s_r2, "unjoined then joined")
    uj_events = collect_until(:turn_end)
    assert [%{message: m_uj}, %{message: m_joined}] = of_type(uj_events, :tool_execution_end)
    assert is_nil(m_uj.execution_id)
    assert is_binary(m_joined.execution_id) and String.ends_with?(m_joined.execution_id, ":1")

    # Lost echo after unmapped completion preserves :completed status in Store.Fold.
    lost_call = %Message.ToolCall{
      id: "lost_echo",
      name: "probe",
      arguments: %{"tag" => "lost_echo"}
    }

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[{:tool_request, lost_call.id, lost_call.name, lost_call.arguments}],
         fn :tool_result, _tid, "lost_echo", _r ->
           {[
              {:tool_call, lost_call},
              {:message_end, :tool_use, nil},
              {:error, "provider crashed"}
            ], nil}
         end}
      end
    )

    :ok = Session.prompt(s_r2, "lost echo")
    _ = collect_until(:turn_end)
    assert_receive {:probe_ctx, "lost_echo", ctx_lost}
    {:ok, loaded_r2} = Store.load_session(store, s_r2.id)

    assert Enum.any?(loaded_r2.tool_executions, fn e ->
             e.execution_id == ctx_lost.execution_id and e.status == :completed
           end)

    # Unjoined :mcp_call_open with an approval and provider error stays nil live,
    # on resume, AND on fork (unjoined_slots takes precedence over approval bindings).
    ap_uj_call = %Message.ToolCall{id: "ap_uj_err", name: "mcp__helyx__probe", arguments: %{}}

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[
           {:tool_call, ap_uj_call},
           {:mcp_call_open, "ap_uj_err"},
           {:message_end, :tool_use, nil},
           {:approval, "ap_uj_1", "ap_uj_err"}
         ],
         fn :approval, _tid, "ap_uj_1", :allow ->
           {[{:tool_request, "mcp_unjoined_1", "probe", %{"tag" => "uj_err"}}],
            fn :tool_result, _tid, "mcp_unjoined_1", _r ->
              # Provider exits with error before echoing tool_result -> consume_abort must emit nil!
              {[{:error, "subprocess exited"}], nil}
            end}
         end}
      end
    )

    :ok = Session.prompt(s_r2, "approved unjoined abort")
    ap_uj_events = collect_until(:turn_end)
    assert [%{message: m_ap_uj}] = of_type(ap_uj_events, :tool_execution_end)
    assert m_ap_uj.tool_call_id == "ap_uj_err"
    assert is_nil(m_ap_uj.execution_id)

    # Nested child completion does NOT overwrite parent recovery ID after parent crashes!
    # Also include an approved-before-message_end unjoined :mcp_call_open call in the same
    # crashed session to verify crash-before-echo recovery produces nil (not a fabricated :1 ID).
    nest_crash_call = %Message.ToolCall{
      id: "nest_parent_crash",
      name: "probe",
      arguments: %{"tag" => "parent_crash", "block_nested_parent" => true}
    }

    uj_crash_call = %Message.ToolCall{
      id: "uj_crash_open",
      name: "mcp__helyx__probe",
      arguments: %{}
    }

    register_pt(
      {ScriptProvider, core},
      fn :turn, _tid, _ctx, _st ->
        {[
           {:tool_call, nest_crash_call},
           {:tool_call, uj_crash_call},
           {:mcp_call_open, "uj_crash_open"},
           {:approval, "ap_pre_end", "uj_crash_open"}
         ],
         fn :approval, _tid, "ap_pre_end", :allow ->
           {[
              {:message_end, :tool_use, nil},
              {:tool_request, nest_crash_call.id, nest_crash_call.name, nest_crash_call.arguments}
            ], fn :tool_result, _tid, _id, _r -> {[], nil} end}
         end}
      end
    )

    :ok = Session.prompt(s_r2, "nested then parent crash")
    assert_receive {:parent_after_child, crashed_parent_exec_id}
    stop_session(s_r2, &Process.exit(&1, :kill))

    {:ok, s_r2_resumed, _} = Sessions.resume(core, id: s_r2.id)
    {:ok, snap_r2, _} = Session.subscribe(s_r2_resumed)

    parent_repaired =
      Enum.find(
        snap_r2.messages,
        &(&1.role == :tool_result and &1.tool_call_id == "nest_parent_crash")
      )

    assert parent_repaired.execution_id == crashed_parent_exec_id
    refute String.contains?(parent_repaired.execution_id, "/")

    # Confirm unjoined slots (echoed, aborted, and crashed) stayed nil on resume and fork,
    # while the joined slot kept its execution_id.
    resumed_uj =
      Enum.find(snap_r2.messages, &(&1.role == :tool_result and &1.tool_call_id == "uj_1"))

    resumed_joined =
      Enum.find(snap_r2.messages, &(&1.role == :tool_result and &1.tool_call_id == "uj_2"))

    resumed_ap_uj =
      Enum.find(snap_r2.messages, &(&1.role == :tool_result and &1.tool_call_id == "ap_uj_err"))

    resumed_uj_crash =
      Enum.find(
        snap_r2.messages,
        &(&1.role == :tool_result and &1.tool_call_id == "uj_crash_open")
      )

    assert is_nil(resumed_uj.execution_id)
    assert resumed_joined.execution_id == m_joined.execution_id
    assert is_nil(resumed_ap_uj.execution_id)
    assert is_nil(resumed_uj_crash.execution_id)

    {:ok, s_r2_forked} = Sessions.fork(core, s_r2.id)
    {:ok, snap_r2_fork, _} = Session.subscribe(s_r2_forked)

    forked_ap_uj =
      Enum.find(
        snap_r2_fork.messages,
        &(&1.role == :tool_result and &1.tool_call_id == "ap_uj_err")
      )

    forked_uj_crash =
      Enum.find(
        snap_r2_fork.messages,
        &(&1.role == :tool_result and &1.tool_call_id == "uj_crash_open")
      )

    assert is_nil(forked_ap_uj.execution_id)
    assert is_nil(forked_uj_crash.execution_id)
    stop_session(s_r2_forked, fn _ -> Sessions.stop(s_r2_forked) end)
    stop_session(s_r2_resumed, fn _ -> Sessions.stop(s_r2_resumed) end)

    # 7. Store.Codec & Store.Fold negative validation on malformed execution_ids/fields.
    for bad <- ["", String.duplicate("a", 65), "bad\0id", 123] do
      decoded =
        Helyx.Store.Codec.decode(%{
          "id" => "MSG000000001",
          "role" => "tool_result",
          "content" => [%{"type" => "text", "text" => "ok"}],
          "tool_call_id" => "c1",
          "tool_name" => "probe",
          "execution_id" => bad
        })

      assert is_nil(decoded.execution_id)
    end

    meta = %{id: "S1", model: "script/ok", parent: nil, tools: nil}

    for bad_payload <- [
          %{"execution_id" => "", "turn_id" => "t", "call_id" => "c", "tool" => "p"},
          %{
            "execution_id" => "m:0",
            "turn_id" => "t",
            "call_id" => "c",
            "tool" => "p",
            "parent_execution_id" => "bad\0id"
          },
          %{
            "execution_id" => "m:0",
            "turn_id" => "t",
            "call_id" => "c",
            "tool" => "p",
            "position" => -1
          },
          %{
            "execution_id" => "m:0",
            "turn_id" => "t",
            "call_id" => "c",
            "tool" => "p",
            "status" => "bogus"
          }
        ] do
      assert {:error, {:invalid_entry, _}} =
               Helyx.Store.Fold.rows([{"tool_execution", bad_payload}], meta, store, dir, nil)
    end
  end
end
