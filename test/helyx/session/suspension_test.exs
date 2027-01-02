defmodule Helyx.Session.SuspensionTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]
  import Helyx.Test.SessionCase, only: [start_core: 2]

  alias Helyx.{Message, Session, Sessions}

  # Stateless Provider.Loop provider driven by a per-core script agent.
  defmodule LoopScriptProvider do
    use Helyx.Provider.Loop

    @impl Helyx.Provider
    def id, do: "loop_script"

    @impl Helyx.Provider.Loop
    def stream(_model, context, opts) do
      core = Keyword.fetch!(opts, :core)
      {test, turns_agent} = :persistent_term.get({__MODULE__, core})
      send(test, {:loop_stream, context.messages})

      events =
        Agent.get_and_update(turns_agent, fn
          [head | tail] -> {head, tail}
          [] -> {[{:text_delta, "done"}, {:done, %{stop_reason: :end_turn, usage: nil}}], []}
        end)

      {:ok, events}
    end
  end

  # Non-suspendable provider (simulates a stateful harness subprocess like ClaudeCode/Codex).
  defmodule HarnessStubProvider do
    @behaviour Helyx.Provider

    @impl true
    def id, do: "harness_stub"

    @impl true
    def init(_model, _tools, opts), do: {:ok, %{core: Keyword.get(opts, :core)}}

    @impl true
    def info(_msg, state), do: {:ok, [], state}

    @impl true
    def request({:turn, turn_id, _ctx}, from, state) do
      call = %Message.ToolCall{
        id: "hc1",
        name: "park_tool",
        arguments: %{"token" => "tok_harness"}
      }

      {:ok,
       [
         {:reply, from, :ok},
         {:event, turn_id, {:tool_call, call}},
         {:event, turn_id, {:message_end, :tool_use, nil}},
         {:event, turn_id, {:tool_request, call.id, call.name, call.arguments}}
       ], state}
    end

    def request({:tool_result, turn_id, call_id, exec_id, result}, from, state) do
      {:ok,
       [
         {:reply, from, :ok},
         {:event, turn_id, {:tool_result, call_id, exec_id, result}},
         {:event, turn_id, {:text_delta, "handled"}},
         {:event, turn_id, {:done, %{stop_reason: :end_turn, usage: nil}}}
       ], state}
    end

    def request(_req, from, state), do: {:ok, [{:reply, from, :ok}], state}
  end

  # Tool that can park (plain token, durable ask, TTL, multi-step resume/3, or nested child call).
  defmodule ParkTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "park_tool"

    @impl true
    def description, do: "suspends durably or runs sibling/nested calls"

    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def concurrent?, do: true

    @impl true
    def run(args, _cwd) do
      ctx = Helyx.Tool.context()

      if test = :persistent_term.get({__MODULE__, ctx.core}, nil) do
        send(test, {:park_tool_run, args, ctx})
      end

      cond do
        args["nest_park"] ->
          ref = Helyx.Tool.start_call("park_tool", %{"token" => "tok_nested"})

          receive do
            {^ref, {:ok, text}} -> {:ok, "nested:" <> text}
            {^ref, {:error, err}} -> {:error, err}
          end

        args["sibling"] ->
          {:ok, "sibling-ok", [%{"kind" => "note", "text" => "sib-ui"}]}

        args["plain_ok"] ->
          {:ok, "ran:" <> to_string(ctx.permission_mode) <> ":" <> ctx.execution_id}

        true ->
          opts =
            []
            |> then(&if(args["ttl_ms"], do: [{:ttl_ms, args["ttl_ms"]} | &1], else: &1))
            |> then(&if(args["ask"], do: [{:ask, args["ask"]} | &1], else: &1))

          meta = Map.get(args, "meta", %{"step" => 1})
          {:suspend, args["token"], meta, opts}
      end
    end

    @impl true
    def resume(token, delivery, _cwd) do
      ctx = Helyx.Tool.context()

      if test = :persistent_term.get({__MODULE__, ctx.core}, nil) do
        send(test, {:park_tool_resume, token, delivery, ctx})
      end

      case {token, delivery} do
        {"tok_two_step", {:answer, %{"step" => 1}}} ->
          {:suspend, "tok_step_2", %{"step" => 2}, ask: %{"prompt" => "Confirm step 2?"}}

        {"tok_step_2", {:answer, %{"step" => 2}}} ->
          {:ok, "completed-two-step:" <> ctx.execution_id}

        {_token, {:result, {:ok, text}}} ->
          {:ok, "resumed:" <> text}

        {_token, {:result, {:error, err}}} ->
          {:error, "resumed-err:" <> err}

        {_token, {:answer, answer}} ->
          {:ok, "answered:" <> JSON.encode!(answer)}
      end
    end
  end

  # Non-concurrent parent tool that spawns a nested child call to test nested suspension refusal.
  defmodule SerialNestParent do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "serial_nest_parent"

    @impl true
    def description, do: "spawns a nested park_tool call"

    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(_args, _cwd) do
      ref = Helyx.Tool.start_call("park_tool", %{"token" => "tok_nested"})

      receive do
        {^ref, {:ok, text}} -> {:ok, "nested:" <> text}
        {^ref, {:error, err}} -> {:error, err}
      end
    end
  end

  # Tool WITHOUT resume/3 callback to verify default direct delivery + after_tool execution.
  defmodule DirectParkTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "direct_park"

    @impl true
    def description, do: "suspends without resume/3"

    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def concurrent?, do: true

    @impl true
    def run(args, _cwd) do
      {:suspend, args["token"], %{"job" => args["job"] || "j1"}}
    end
  end

  # Durable before_tool approval hook + after_tool observer/replacer.
  defmodule DurableApprovalHook do
    @behaviour Helyx.Hook

    @impl true
    def limit(_point), do: 5_000

    @impl true
    def before_tool(input) do
      core = Helyx.Tool.context().core
      {test, mode} = :persistent_term.get({__MODULE__, core}, {nil, :pass})
      if test, do: send(test, {:hook_before, input})

      case mode do
        :suspend ->
          {:suspend, %{"prompt" => "Approve #{input.tool}?"}}

        {:suspend_ttl, ttl_ms} ->
          {:suspend, %{"prompt" => "Approve #{input.tool}?"}, ttl_ms: ttl_ms}

        :pass ->
          :pass
      end
    end

    @impl true
    def resume_before_tool(input, answer) do
      core = Helyx.Tool.context().core
      {test, _mode} = :persistent_term.get({__MODULE__, core}, {nil, :pass})
      if test, do: send(test, {:hook_resume_before, input, answer})

      case answer do
        %{"decision" => "allow"} -> :allow
        %{"decision" => "deny", "reason" => reason} -> {:deny, reason}
        _other -> {:deny, "rejected"}
      end
    end

    @impl true
    def after_tool(input) do
      core = Helyx.Tool.context().core
      {test, _mode} = :persistent_term.get({__MODULE__, core}, {nil, :pass})
      if test, do: send(test, {:hook_after, input})

      case input.result do
        {:ok, "ci-green"} -> {:replace, {:ok, "ci-green:audited"}}
        _other -> :keep
      end
    end
  end

  # Second hook that runs AFTER DurableApprovalHook to prove remaining hooks still run on resume.
  defmodule SecondaryPolicyHook do
    @behaviour Helyx.Hook

    @impl true
    def limit(_point), do: 5_000

    @impl true
    def before_tool(input) do
      core = Helyx.Tool.context().core
      {test, decision} = :persistent_term.get({__MODULE__, core}, {nil, :pass})
      if test, do: send(test, {:secondary_before, input})
      decision
    end
  end

  defp register_pt(key, value) do
    :persistent_term.put(key, value)
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  defp wait_until_gone(session, tries \\ 40) do
    if Session.pid(session) == nil do
      :ok
    else
      assert tries > 0, "session did not unload via IdleStop"
      Process.sleep(25)
      wait_until_gone(session, tries - 1)
    end
  end

  @tag :tmp_dir
  test "parked tool + sibling flush survives IdleStop unload, runs after_tool hooks, and completes original turn",
       %{tmp_dir: dir} do
    core =
      start_core(
        [LoopScriptProvider, DirectParkTool, ParkTool, DurableApprovalHook],
        sessions_dir: dir,
        idle_stop_ms: 40
      )

    c1 = %Message.ToolCall{
      id: "call_park",
      name: "direct_park",
      arguments: %{"token" => "secret_ci_tok_1", "job" => "build-42"}
    }

    c2 = %Message.ToolCall{
      id: "call_sib",
      name: "park_tool",
      arguments: %{"sibling" => true}
    }

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call, c1},
               {:tool_call, c2},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [
               {:text_delta, "All done after CI"},
               {:done, %{stop_reason: :end_turn, usage: nil}}
             ]
           ]
         end},
        id: :t1_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})
    register_pt({DurableApprovalHook, core}, {self(), :pass})

    {:ok, session} = Sessions.start(core, model: "loop_script/ok")

    # Subscribe from a dedicated helper process so stopping it cleanly unsubscribes and triggers IdleStop.
    test_pid = self()

    sub_pid =
      spawn_link(fn ->
        {:ok, _snap, _ref} = Session.subscribe(session)
        send(test_pid, {:sub_ready, self()})

        Stream.repeatedly(fn ->
          receive do
            {:helyx_event, _} = msg -> send(test_pid, msg)
            :leave -> :stop
          end
        end)
        |> Enum.take_while(&(&1 != :stop))
      end)

    assert_receive {:sub_ready, ^sub_pid}
    :ok = Session.prompt(session, "run build and check")
    events = collect_until(:turn_suspended)
    turn_id = hd(events).turn_id

    # Sibling tool completed and persisted with UI blocks BEFORE turn_suspended.
    assert [%{message: sib_msg}] = of_type(events, :tool_execution_end)
    assert sib_msg.tool_call_id == "call_sib"
    assert Message.text(sib_msg) == "sibling-ok"
    assert sib_msg.ui_blocks == [%{"kind" => "note", "text" => "sib-ui"}]

    # :turn_suspended event carries non-secret metadata only (never leaks delivery token).
    assert [%{reason: :tool, count: 1, calls: [susp_call]}] = of_type(events, :turn_suspended)
    assert susp_call.call_id == "call_park"
    assert susp_call.tool == "direct_park"
    assert is_binary(susp_call.execution_id)
    refute inspect(susp_call) =~ "secret_ci_tok_1"

    # Snapshot shows suspended turn; prompt/steer/follow_up/compact fail explicitly.
    snap =
      Task.async(fn ->
        {:ok, s, _r} = Session.subscribe(session)
        s
      end)
      |> Task.await()

    assert %{id: ^turn_id, suspended: true} = snap.turn
    assert {:error, :turn_suspended} = Session.prompt(session, "blocked")
    assert {:error, :turn_suspended} = Session.steer(session, "blocked")
    assert {:error, :turn_suspended} = Session.follow_up(session, "blocked")
    assert {:error, :turn_suspended} = Session.compact(session)

    # Detach subscriber so IdleStop cleanly unloads the suspended session from RAM!
    sub_ref = Process.monitor(sub_pid)
    send(sub_pid, :leave)
    assert_receive {:DOWN, ^sub_ref, :process, ^sub_pid, :normal}
    :ok = wait_until_gone(session)

    # Deliver result via Sessions.deliver_result -> auto-reloads session, runs after_tool hook,
    # sends rebuilt transcript with BOTH tool results to Loop provider, and finishes original turn!
    assert_receive {:loop_stream, _first_msgs}

    {:ok, reloaded, :started} = Sessions.resume(core, id: session.id)
    {:ok, reloaded_snap, _ref2} = Session.subscribe(reloaded)
    assert %{id: ^turn_id, suspended: true} = reloaded_snap.turn
    # Sibling result is present; parked call was NOT repaired as interrupted!
    assert [%{tool_call_id: "call_sib"}] =
             Enum.filter(reloaded_snap.messages, &(&1.role == :tool_result))

    assert {:error, :unknown_token} =
             Session.deliver_result(reloaded, "wrong_token", {:ok, "nope"})

    assert {:error, :invalid_result} = Session.deliver_result(reloaded, "secret_ci_tok_1", :bad)

    :ok = Sessions.deliver_result(core, session.id, "secret_ci_tok_1", {:ok, "ci-green"})

    resumed_events = collect_until(:turn_end)
    assert List.last(resumed_events).turn_id == turn_id
    assert [%{outcome: :done}] = of_type(resumed_events, :turn_end)

    # after_tool hook ran and replaced the delivered result while preserving execution_id.
    assert_receive {:hook_after, %{call_id: "call_park", execution_id: hook_exec_id}}
    assert hook_exec_id == susp_call.execution_id

    assert [%{message: park_msg}] = of_type(resumed_events, :tool_execution_end)
    assert park_msg.tool_call_id == "call_park"
    assert park_msg.execution_id == susp_call.execution_id
    assert Message.text(park_msg) == "ci-green:audited"

    # Model received complete, causal transcript with assistant(c1, c2) + both tool results.
    assert_receive {:loop_stream, second_msgs}

    assert [:user, :assistant, :tool_result, :tool_result] =
             Enum.map(second_msgs, & &1.role)

    # Stale late delivery after turn resumed is rejected cleanly.
    assert {:error, :not_suspended} =
             Session.deliver_result(reloaded, "secret_ci_tok_1", {:ok, "late"})
  end

  @tag :tmp_dir
  test "durable tool ask with multi-step resume/3 survives simulated server restart (Sessions.stop)",
       %{tmp_dir: dir} do
    core = start_core([LoopScriptProvider, ParkTool], sessions_dir: dir)

    c1 = %Message.ToolCall{
      id: "call_ask",
      name: "park_tool",
      arguments: %{"token" => "tok_two_step", "ask" => %{"prompt" => "Confirm step 1?"}}
    }

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [{:tool_call, c1}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "Step 2 finished"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t2_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})
    register_pt({ParkTool, core}, self())

    {:ok, session} = Sessions.start(core, model: "loop_script/ok")
    {:ok, _snap, _ref} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "do two step ask")

    events = collect_until(:turn_suspended)
    turn_id = hd(events).turn_id
    assert [%{ask_id: ask1_id, execution_id: exec1_id}] = of_type(events, :ask)

    # Simulate server restart via Sessions.stop (must NOT cancel durable suspension!).
    :ok = Sessions.stop(session)
    assert Session.pid(session) == nil

    # Answer step 1 via Sessions.answer -> auto-reloads session, calls ParkTool.resume/3,
    # which re-suspends with step 2 ask!
    :ok = Sessions.answer(core, session.id, ask1_id, %{"step" => 1})
    assert_receive {:park_tool_resume, "tok_two_step", {:answer, %{"step" => 1}}, r1_ctx}
    assert r1_ctx.execution_id == exec1_id
    assert r1_ctx.turn_id == turn_id

    # Subscribe to reloaded session and verify step 2 ask is open.
    {:ok, resumed_session, :attached} = Sessions.resume(core, id: session.id)
    {:ok, snap2, _ref2} = Session.subscribe(resumed_session, answers: true)

    assert [
             %{
               ask_id: ask2_id,
               execution_id: ^exec1_id,
               request: %{"prompt" => "Confirm step 2?"}
             }
           ] =
             snap2.asks

    # Second simulated restart before answering step 2!
    :ok = Sessions.stop(resumed_session)
    {:ok, resumed2, :started} = Sessions.resume(core, id: session.id)
    {:ok, _snap3, _ref3} = Session.subscribe(resumed2, answers: true)

    :ok = Session.answer(resumed2, ask2_id, %{"step" => 2})
    end_events = collect_until(:turn_end)
    assert List.last(end_events).turn_id == turn_id
    assert [%{outcome: :done}] = of_type(end_events, :turn_end)
    assert [%{message: res_msg}] = of_type(end_events, :tool_execution_end)
    assert res_msg.execution_id == exec1_id
    assert Message.text(res_msg) == "completed-two-step:" <> exec1_id
  end

  @tag :tmp_dir
  test "durable before_tool approval ask survives restart, enforces narrowed modes and secondary hooks, and strips suspension on fork",
       %{tmp_dir: dir} do
    core =
      start_core(
        [LoopScriptProvider, ParkTool, DurableApprovalHook, SecondaryPolicyHook],
        sessions_dir: dir
      )

    c_allow = %Message.ToolCall{
      id: "call_ap1",
      name: "park_tool",
      arguments: %{"plain_ok" => true}
    }

    c_deny = %Message.ToolCall{
      id: "call_ap2",
      name: "park_tool",
      arguments: %{"plain_ok" => true}
    }

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [{:tool_call, c_allow}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "Approved"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:tool_call, c_deny}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "Denied"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t3_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})
    register_pt({ParkTool, core}, self())
    register_pt({DurableApprovalHook, core}, {self(), :suspend})
    register_pt({SecondaryPolicyHook, core}, {self(), :pass})

    {:ok, session} =
      Sessions.start(core, model: "loop_script/ok", permission_mode: :full_access)

    {:ok, _snap, _ref} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "deploy")
    events = collect_until(:turn_suspended)
    assert [%{ask_id: ask_id, execution_id: exec_id}] = of_type(events, :ask)

    # Forking a suspended session strips the suspension so the fork never shares asks/tokens.
    {:ok, forked} = Sessions.fork(core, session.id)
    {:ok, fork_snap, _fref} = Session.subscribe(forked)
    assert fork_snap.turn == nil
    assert fork_snap.asks == []
    assert {:error, :not_waiting} = Session.answer(forked, ask_id, %{"decision" => "allow"})
    :ok = Sessions.stop(forked)

    # Unload, resume with narrower permission_mode (:supervised), and approve.
    :ok = Sessions.stop(session)

    {:ok, reloaded, :started} =
      Sessions.resume(core, id: session.id, permission_mode: :supervised)

    {:ok, _snap, _ref2} = Session.subscribe(reloaded, answers: true)
    :ok = Session.answer(reloaded, ask_id, %{"decision" => "allow"})

    done_events = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(done_events, :turn_end)
    assert_receive {:hook_resume_before, %{execution_id: ^exec_id}, %{"decision" => "allow"}}
    assert_receive {:secondary_before, %{execution_id: ^exec_id}}
    assert [%{message: ok_msg}] = of_type(done_events, :tool_execution_end)
    assert Message.text(ok_msg) == "ran:supervised:" <> exec_id

    # Turn 2: secondary hook revokes permission after restart even when primary hook allows!
    :persistent_term.put({SecondaryPolicyHook, core}, {self(), {:deny, "policy revoked"}})
    :ok = Session.prompt(reloaded, "deploy again")
    events2 = collect_until(:turn_suspended)
    assert [%{ask_id: ask_id2}] = of_type(events2, :ask)

    :ok = Session.answer(reloaded, ask_id2, %{"decision" => "allow"})
    deny_events = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(deny_events, :turn_end)
    assert [%{message: denied_msg}] = of_type(deny_events, :tool_execution_end)
    assert denied_msg.is_error == true
    assert Message.text(denied_msg) =~ "policy revoked"
  end

  @tag :tmp_dir
  test "abort, live and offline TTL expiry, non-suspendable harness refusal, nested refusal, in-memory refusal, and fold bounds",
       %{tmp_dir: dir} do
    core =
      start_core(
        [LoopScriptProvider, HarnessStubProvider, ParkTool, DirectParkTool, SerialNestParent],
        sessions_dir: dir
      )

    # 1. Non-suspendable harness provider fails deterministically (never hangs).
    {:ok, hs} = Sessions.start(core, model: "harness_stub/ok")
    {:ok, _snap, _href} = Session.subscribe(hs)
    :ok = Session.prompt(hs, "try park on harness")
    h_events = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(h_events, :turn_end)
    assert [%{message: h_res}] = of_type(h_events, :tool_execution_end)
    assert h_res.is_error == true
    assert Message.text(h_res) =~ "durable suspension is not supported by provider harness_stub"
    :ok = Sessions.stop(hs)

    # 2. Abort, live TTL expiry, offline TTL expiry, and nested tool refusal on Loop provider.
    c_abort = %Message.ToolCall{
      id: "c_ab",
      name: "park_tool",
      arguments: %{"token" => "tok_ab", "ask" => %{"prompt" => "Wait?"}}
    }

    c_ttl = %Message.ToolCall{
      id: "c_ttl",
      name: "park_tool",
      arguments: %{"token" => "tok_ttl", "ttl_ms" => 40, "ask" => %{"prompt" => "Fast TTL?"}}
    }

    c_offline_ttl = %Message.ToolCall{
      id: "c_off",
      name: "park_tool",
      arguments: %{"token" => "tok_off", "ttl_ms" => 50}
    }

    c_nested = %Message.ToolCall{
      id: "c_nest",
      name: "serial_nest_parent",
      arguments: %{}
    }

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [{:tool_call, c_abort}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:tool_call, c_ttl}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:tool_call, c_offline_ttl}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:tool_call, c_nested}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "nested handled"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t4_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})

    {:ok, s} = Sessions.start(core, model: "loop_script/ok")
    {:ok, _snap, _ref} = Session.subscribe(s, answers: true)

    # 2a. Abort suspended turn resolves parked call + ask cleanly and rejects late delivery.
    :ok = Session.prompt(s, "will abort")
    ab_susp = collect_until(:turn_suspended)
    assert [%{ask_id: ab_ask_id, execution_id: ab_exec_id}] = of_type(ab_susp, :ask)
    :ok = Session.abort(s)
    ab_end = collect_until(:turn_end)
    assert [%{ask_id: ^ab_ask_id, outcome: :ended}] = of_type(ab_end, :ask_end)
    assert [%{message: ab_msg}] = of_type(ab_end, :tool_execution_end)
    assert ab_msg.execution_id == ab_exec_id and ab_msg.is_error == true
    assert [%{outcome: :aborted}] = of_type(ab_end, :turn_end)
    assert {:error, :not_suspended} = Session.deliver_result(s, "tok_ab", {:ok, "late"})
    assert {:error, :not_waiting} = Session.answer(s, ab_ask_id, %{"ok" => true})

    # 2b. Live TTL expiry resolves cleanly without hanging.
    :ok = Session.prompt(s, "will expire live")
    ttl_susp = collect_until(:turn_suspended)
    assert [%{ask_id: ttl_ask_id}] = of_type(ttl_susp, :ask)
    ttl_end = collect_until(:turn_end)
    assert [%{ask_id: ^ttl_ask_id, outcome: :ended}] = of_type(ttl_end, :ask_end)
    assert [%{message: ttl_msg}] = of_type(ttl_end, :tool_execution_end)
    assert Message.text(ttl_msg) =~ "expired"
    assert [%{outcome: :error, error: "suspended turn expired"}] = of_type(ttl_end, :turn_end)

    # 2c. Offline TTL expiry resolves cleanly on reload without invoking the LLM.
    :ok = Session.prompt(s, "will expire offline")
    _ = collect_until(:turn_suspended)
    :ok = Sessions.stop(s)
    Process.sleep(80)
    {:ok, s_reloaded, :started} = Sessions.resume(core, id: s.id)
    {:ok, snap_off, _ref_off} = Session.subscribe(s_reloaded)
    assert snap_off.turn == nil
    assert Enum.any?(snap_off.messages, &(&1.tool_call_id == "c_off" and &1.is_error == true))

    # 2d. Nested tool suspension fails deterministically.
    :ok = Session.prompt(s_reloaded, "nested park")
    nest_events = collect_until(:turn_end)
    assert [%{message: nest_msg}] = of_type(nest_events, :tool_execution_end)
    assert nest_msg.is_error == true
    assert Message.text(nest_msg) =~ "nested tool calls"
    :ok = Sessions.stop(s_reloaded)

    # 3. In-memory session refuses durable suspension fail-closed.
    mem_core = start_core([LoopScriptProvider, DirectParkTool], [])

    mem_turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{id: "m1", name: "direct_park", arguments: %{"token" => "t"}}},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "ok"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t4_mem_turns
      )

    register_pt({LoopScriptProvider, mem_core}, {self(), mem_turns})
    {:ok, mem_s} = Session.start(mem_core, model: "loop_script/ok")
    {:ok, _snap, _mref} = Session.subscribe(mem_s)
    :ok = Session.prompt(mem_s, "in memory park")
    mem_events = collect_until(:turn_end)
    assert [%{message: mem_msg}] = of_type(mem_events, :tool_execution_end)
    assert mem_msg.is_error == true
    assert Message.text(mem_msg) =~ "persisted session store"

    # 4. Store.Fold fails closed on malformed suspension entries.
    store = Helyx.Core.store(core)
    meta = %{id: "S1", model: "loop_script/ok", parent: nil, tools: nil}

    for bad <- [
          %{"status" => "suspended", "turn_id" => "", "items" => []},
          %{"status" => "bogus", "turn_id" => "t1"},
          %{
            "status" => "suspended",
            "turn_id" => "t1",
            "message_id" => "BAD",
            "model" => "loop_script/ok",
            "modes" => %{"permission_mode" => "supervised", "interaction_mode" => "default"},
            "start" => 0,
            "items" => [%{"kind" => "tool"}]
          }
        ] do
      assert {:error, {:invalid_entry, _}} =
               Helyx.Store.Fold.rows([{"suspension", bad}], meta, store, dir, nil)
    end
  end
end
