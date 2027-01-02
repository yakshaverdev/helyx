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

      dispatch_run(args, ctx)
    end

    defp dispatch_run(%{"nest_park" => true}, _ctx) do
      ref = Helyx.Tool.start_call("park_tool", %{"token" => "tok_nested"})

      receive do
        {^ref, {:ok, text}} -> {:ok, "nested:" <> text}
        {^ref, {:error, err}} -> {:error, err}
      end
    end

    defp dispatch_run(%{"sibling" => true}, _ctx),
      do: {:ok, "sibling-ok", [%{"kind" => "note", "text" => "sib-ui"}]}

    defp dispatch_run(%{"block_sibling" => true}, ctx),
      do: block_for(ctx, {:sibling_started, self()}, :release_sibling, "sibling-released")

    defp dispatch_run(%{"block_exec" => true}, ctx),
      do: block_for(ctx, {:exec_started, self(), ctx.execution_id}, :finish_exec, "exec-done")

    defp dispatch_run(%{"bg_suspend" => true}, _ctx) do
      {:ok, _bg} = Helyx.Tool.background()
      :ok = Helyx.Tool.started("bg-will-suspend")
      {:suspend, "tok_bg_illegal", %{}}
    end

    defp dispatch_run(%{"bg_hold" => true}, ctx) do
      {:ok, _bg} = Helyx.Tool.background()
      :ok = Helyx.Tool.started("bg-holding")

      if test = :persistent_term.get({__MODULE__, ctx.core}, nil) do
        send(test, {:bg_hold_pid, self()})
      end

      Process.sleep(:infinity)
    end

    defp dispatch_run(%{"slow_release" => true}, ctx) do
      {:ok, _bg} = Helyx.Tool.background()
      :ok = Helyx.Tool.hold({:slow_rel, ctx.core})
      :ok = Helyx.Tool.started("held-bg")
      Process.sleep(:infinity)
    end

    defp dispatch_run(%{"bad_meta" => "struct"}, _ctx),
      do: {:suspend, "tok_bad_struct", ~D[2027-01-01]}

    defp dispatch_run(%{"bad_meta" => "bigint"}, _ctx),
      do: {:suspend, "tok_bad_bigint", %{"n" => String.to_integer(String.duplicate("9", 120))}}

    defp dispatch_run(%{"plain_ok" => true}, ctx),
      do: {:ok, "ran:" <> to_string(ctx.permission_mode) <> ":" <> ctx.execution_id}

    defp dispatch_run(args, _ctx) do
      opts =
        []
        |> then(&if(args["ttl_ms"], do: [{:ttl_ms, args["ttl_ms"]} | &1], else: &1))
        |> then(&if(args["ask"], do: [{:ask, args["ask"]} | &1], else: &1))

      {:suspend, args["token"], Map.get(args, "meta", %{"step" => 1}), opts}
    end

    @impl true
    def release(handles, _mode, _deadline) do
      for {:slow_rel, core} <- handles do
        case :persistent_term.get({__MODULE__, :release_gate, core}, nil) do
          test when is_pid(test) ->
            send(test, {:release_started, self()})

            receive do
              :finish_release -> :ok
            after
              5_000 -> :ok
            end

          _ ->
            :ok
        end
      end

      []
    end

    defp block_for(ctx, notice, release, ok_text) do
      case :persistent_term.get({__MODULE__, ctx.core}, nil) do
        nil ->
          {:ok, ok_text}

        test ->
          send(test, notice)

          receive do
            ^release -> {:ok, ok_text}
          after
            5_000 -> {:error, "timed out"}
          end
      end
    end

    @impl true
    def resume(token, delivery, _cwd) do
      ctx = Helyx.Tool.context()

      if test = :persistent_term.get({__MODULE__, ctx.core}, nil) do
        send(test, {:park_tool_resume, token, delivery, ctx})
      end

      dispatch_resume(token, delivery, ctx)
    end

    defp dispatch_resume("tok_block_resume", {:result, {:ok, text}}, ctx) do
      case :persistent_term.get({__MODULE__, :resume_gate, ctx.core}, :pass) do
        :block -> block_for(ctx, {:resume_blocked, self()}, :unblock, "unblocked:" <> text)
        :pass -> {:ok, "replayed:" <> text}
      end
    end

    defp dispatch_resume("tok_two_step", {:answer, %{"step" => 1}}, _ctx),
      do: {:suspend, "tok_step_2", %{"step" => 2}, ask: %{"prompt" => "Confirm step 2?"}}

    defp dispatch_resume("tok_step_2", {:answer, %{"step" => 2}}, ctx),
      do: {:ok, "completed-two-step:" <> ctx.execution_id}

    defp dispatch_resume(_token, {:result, {:ok, text}}, _ctx), do: {:ok, "resumed:" <> text}

    defp dispatch_resume(_token, {:result, {:error, err}}, _ctx),
      do: {:error, "resumed-err:" <> err}

    defp dispatch_resume(_token, {:answer, answer}, _ctx),
      do: {:ok, "answered:" <> JSON.encode!(answer)}
  end

  # Non-concurrent tool used to verify ToolQueue enforces serial execution after approval.
  defmodule SerialProbeTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "serial_probe"

    @impl true
    def description, do: "serial tool that records concurrent overlap"

    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def concurrent?, do: false

    @impl true
    def run(args, _cwd) do
      ctx = Helyx.Tool.context()

      cond do
        args["rich_api"] ->
          {:ok, ans} = Helyx.Tool.ask(%{"prompt" => "Nested tool ask?"})
          ref = Helyx.Tool.start_call("park_tool", %{"plain_ok" => true})

          nested_text =
            receive do
              {^ref, {:ok, text}} -> text
              {^ref, {:error, err}} -> "err:" <> err
            end

          {:ok, %{id: bg_id}} = Helyx.Tool.background()
          :ok = Helyx.Tool.started("bg-started:" <> ans["v"] <> ":" <> nested_text)
          {:ok, "bg-finished:" <> bg_id}

        args["park_token"] ->
          {:suspend, args["park_token"], %{}}

        true ->
          counter = :persistent_term.get({__MODULE__, ctx.core})
          active = :atomics.add_get(counter, 1, 1)
          max_prev = :atomics.get(counter, 2)
          if active > max_prev, do: :atomics.put(counter, 2, active)
          Process.sleep(40)
          :atomics.sub_get(counter, 1, 1)
          {:ok, "serial:" <> to_string(args["n"]) <> ":" <> ctx.model}
      end
    end

    @impl true
    def resume(_token, {:result, {:ok, text}}, _cwd) do
      ctx = Helyx.Tool.context()

      case :persistent_term.get({__MODULE__, :resume_gate, ctx.core}, :pass) do
        {:block, test} ->
          send(test, {:serial_resume_blocked, self()})

          receive do
            :unblock -> {:ok, "serial-unblocked:" <> text}
          after
            5_000 -> {:error, "timed out"}
          end

        :pass ->
          {:ok, "serial-resumed:" <> text}
      end
    end
  end

  # Long-lived tool source to prove IdleStop unloads suspended sessions with active sources.
  defmodule IdleSourceTool do
    @behaviour Helyx.Tool

    @impl true
    def source(_info), do: Process.sleep(:infinity)

    @impl true
    def run(_args, _cwd), do: {:ok, "ok"}
  end

  # Hook registered BEFORE DurableApprovalHook to prove earlier policy changes deny on resume.
  defmodule PrePolicyHook do
    @behaviour Helyx.Hook

    @impl true
    def limit(_point), do: 5_000

    @impl true
    def before_tool(input) do
      core = Helyx.Tool.context().core
      {test, decision} = :persistent_term.get({__MODULE__, core}, {nil, :pass})
      if test, do: send(test, {:pre_before, input})

      case decision do
        {:suspend, _req} = susp ->
          case Map.get(input, :answer) do
            nil -> susp
            %{"decision" => "allow"} -> :allow
            %{"decision" => "deny", "reason" => reason} -> {:deny, reason}
            _other -> {:deny, "pre rejected"}
          end

        other ->
          other
      end
    end
  end

  # Dynamic tool source whose tool registers asynchronously on open and can suspend/resume.
  defmodule DynamicParkSource do
    @behaviour Helyx.Tool

    @impl true
    def source(info) do
      if delay = :persistent_term.get({__MODULE__, :delay_ms, info.core}, nil) do
        Process.sleep(delay)
      end

      {:ok, ["dyn"]} = Helyx.Tool.announce(["dyn"])

      :ok =
        Helyx.Tool.put_tools(
          "dyn",
          {:ok,
           [
             %{
               name: "dyn_park",
               description: "dynamic tool that parks and resumes",
               parameters: %{"type" => "object"},
               exposure: :direct
             }
           ]}
        )

      if test = :persistent_term.get({__MODULE__, info.core}, nil) do
        send(test, {:dyn_source_ready, info.core, self()})
      end

      source_loop(info)
    end

    defp source_loop(info) do
      receive do
        {:restart_source, delay_ms} ->
          :ok = Helyx.Tool.put_tools("dyn", :starting)

          if test = :persistent_term.get({__MODULE__, info.core}, nil) do
            send(test, {:dyn_source_restarting, info.core, self()})
          end

          Process.sleep(delay_ms)

          :ok =
            Helyx.Tool.put_tools(
              "dyn",
              {:ok,
               [
                 %{
                   name: "dyn_park",
                   description: "dynamic tool that parks and resumes",
                   parameters: %{"type" => "object"},
                   exposure: :direct
                 }
               ]}
            )

          if test = :persistent_term.get({__MODULE__, info.core}, nil) do
            send(test, {:dyn_source_ready, info.core, self()})
          end

          source_loop(info)
      end
    end

    @impl true
    def run(args, _cwd) do
      if args["token"],
        do: {:suspend, args["token"], %{}},
        else: {:ok, "dyn-ok"}
    end

    @impl true
    def resume(_token, {:result, {:ok, text}}, _cwd) do
      ctx = Helyx.Tool.context()

      case :persistent_term.get({__MODULE__, :gate, ctx.core}, :pass) do
        :block ->
          if test = :persistent_term.get({__MODULE__, ctx.core}, nil) do
            send(test, {:dyn_resume_blocked, self()})
          end

          Process.sleep(:infinity)

        :pass ->
          {:ok, "dyn-resumed:" <> text}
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
          decide_or_suspend(input, {:suspend, %{"prompt" => "Approve #{input.tool}?"}})

        {:suspend_ttl, ttl_ms} ->
          decide_or_suspend(
            input,
            {:suspend, %{"prompt" => "Approve #{input.tool}?"}, ttl_ms: ttl_ms}
          )

        :pass ->
          :pass
      end
    end

    defp decide_or_suspend(input, suspend_return) do
      case Map.get(input, :answer) do
        nil -> suspend_return
        %{"decision" => "allow"} -> :allow
        %{"decision" => "pass"} -> :pass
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
    assert_receive {:hook_before, %{execution_id: ^exec_id, answer: %{"decision" => "allow"}}}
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

    # 4. Suspension.decode_row fails closed on malformed SQLite rows.
    valid_modes =
      JSON.encode!(%{"permission_mode" => "supervised", "interaction_mode" => "default"})

    for {susp_row, call_rows} <- [
          {["", "M1", "loop_script/ok", valid_modes, 0, 0], []},
          {["t1", "M1", "loop_script/ok", "not-json", 0, 0], []},
          {["t1", "M1", "loop_script/ok", valid_modes, 0, 0],
           [
             [
               "c1",
               "bogus",
               "park_tool",
               "M1:0",
               "M1",
               0,
               "tok",
               "{}",
               nil,
               nil,
               nil,
               "{}",
               "waiting",
               nil,
               nil
             ]
           ]},
          {["t1", "M1", "loop_script/ok", valid_modes, 0, 0],
           [
             [
               "c1",
               "tool",
               "park_tool",
               "M1:0",
               "M1",
               0,
               "tok",
               "{}",
               nil,
               nil,
               nil,
               "{}",
               "accepted",
               nil,
               nil
             ]
           ]}
        ] do
      assert {:error, {:invalid_entry, _}} =
               Helyx.Session.Suspension.decode_row(susp_row, call_rows)
    end
  end

  @tag :tmp_dir
  test "durable delivery acceptance replays on restart, crashed executing approval interrupts once, compact storage omits arguments, and tokens are session-unique",
       %{tmp_dir: dir} do
    core = start_core([LoopScriptProvider, ParkTool, DurableApprovalHook], sessions_dir: dir)
    big_blob = String.duplicate("x", 32_768)

    c_delivery = %Message.ToolCall{
      id: "c_del",
      name: "park_tool",
      arguments: %{"token" => "tok_block_resume", "payload" => big_blob}
    }

    c_exec = %Message.ToolCall{
      id: "c_exec",
      name: "park_tool",
      arguments: %{"block_exec" => true}
    }

    c_reuse1 = %Message.ToolCall{
      id: "c_r1",
      name: "park_tool",
      arguments: %{"token" => "tok_reused"}
    }

    c_reuse2 = %Message.ToolCall{
      id: "c_r2",
      name: "park_tool",
      arguments: %{"token" => "tok_reused"}
    }

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [{:tool_call, c_delivery}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "delivery-replayed"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:tool_call, c_exec}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "exec-interrupted"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:tool_call, c_reuse1}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:tool_call, c_reuse2}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "reuse-rejected"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t5_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})
    register_pt({ParkTool, core}, self())
    register_pt({ParkTool, :resume_gate, core}, :block)
    register_pt({DurableApprovalHook, core}, {self(), :pass})

    {:ok, s} = Sessions.start(core, model: "loop_script/ok", provider_opts: [tag: :custom])
    {:ok, _snap, _ref} = Session.subscribe(s, answers: true)

    # 1. deliver_result persists acceptance before :ok; Sessions.stop mid-resume replays on reload
    #    and rejects duplicate delivery; suspension entries do NOT duplicate 32 KiB arguments.
    :ok = Session.prompt(s, "run durable delivery")
    _ = collect_until(:turn_suspended)

    {:ok, call_rows} =
      Helyx.DB.read(Helyx.Core.store(core), fn conn ->
        Helyx.DB.all(
          conn,
          "SELECT metadata, request, hook_answers, accepted FROM suspended_calls WHERE session_id = ?1",
          [s.id]
        )
      end)

    assert length(call_rows) == 1

    assert Enum.all?(call_rows, fn cols ->
             cols |> Enum.reject(&is_nil/1) |> Enum.sum_by(&byte_size/1) < 4_096
           end)

    # Sessions.deliver_result works directly on an already-loaded session with custom provider_opts.
    :ok = Sessions.deliver_result(core, s.id, "tok_block_resume", {:ok, "webhook-42"})
    assert_receive {:resume_blocked, _pid}
    assert {:error, :unknown_token} = Session.deliver_result(s, "tok_block_resume", {:ok, "dup"})

    # Kill session while resume/3 is blocked; unblock gate and reload -> replays accepted delivery!
    :ok = Sessions.stop(s)
    :persistent_term.put({ParkTool, :resume_gate, core}, :pass)
    {:ok, s2, :started} = Sessions.resume(core, id: s.id, provider_opts: [tag: :custom])
    {:ok, snap2, _ref2} = Session.subscribe(s2, answers: true)

    if snap2.turn != nil do
      _ = collect_until(:turn_end)
    end

    assert_receive {:loop_stream, _first}
    assert_receive {:loop_stream, replayed_msgs}

    assert Enum.any?(replayed_msgs, fn m ->
             m.role == :tool_result and m.tool_call_id == "c_del" and
               Message.text(m) == "replayed:webhook-42"
           end)

    assert {:error, :not_suspended} = Session.deliver_result(s2, "tok_block_resume", {:ok, "dup"})

    # 2. Approved tool killed mid-execution (:executing) recovers as interrupted; never re-asks or re-runs.
    :persistent_term.put({DurableApprovalHook, core}, {self(), :suspend})
    :ok = Session.prompt(s2, "run executing tool")
    ap_events = collect_until(:turn_suspended)
    assert [%{ask_id: ap_ask_id, execution_id: ap_exec_id}] = of_type(ap_events, :ask)

    :ok = Sessions.answer(core, s2.id, ap_ask_id, %{"decision" => "allow"})
    assert_receive {:exec_started, _tool_pid, ^ap_exec_id}

    :ok = Sessions.stop(s2)
    {:ok, s3, :started} = Sessions.resume(core, id: s.id, provider_opts: [tag: :custom])
    {:ok, snap3, _ref3} = Session.subscribe(s3, answers: true)

    if snap3.turn != nil do
      _ = collect_until(:turn_end)
    end

    refute_receive {:exec_started, _, _}, 50
    assert {:error, :not_waiting} = Session.answer(s3, ap_ask_id, %{"decision" => "allow"})

    {:ok, final_snap3, _} = Session.subscribe(s3)

    assert Enum.any?(final_snap3.messages, fn m ->
             m.role == :tool_result and m.tool_call_id == "c_exec" and m.is_error == true and
               Message.text(m) =~ "session stopped while this tool call ran"
           end)

    # 3. Reusing a token from an earlier aborted turn is rejected durably across the session.
    :persistent_term.put({DurableApprovalHook, core}, {self(), :pass})
    :ok = Session.prompt(s3, "first token")
    _ = collect_until(:turn_suspended)
    :ok = Session.abort(s3)
    _ = collect_until(:turn_end)

    :ok = Session.prompt(s3, "reuse token")
    reuse_events = collect_until(:turn_end)
    assert [%{message: reuse_msg}] = of_type(reuse_events, :tool_execution_end)
    assert reuse_msg.is_error == true
    assert Message.text(reuse_msg) =~ "duplicate suspension token"

    # 4. Defense-in-depth: an already-recorded tool_result deduplicates its suspension item on reload.
    {:ok, s4} = Sessions.start(core, model: "loop_script/ok")
    {:ok, _snap4, _ref4} = Session.subscribe(s4)

    turns4 =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "c_dedup",
                  name: "park_tool",
                  arguments: %{"token" => "tok_dedup"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "dedup-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t5_dedup_turns
      )

    :persistent_term.put({LoopScriptProvider, core}, {self(), turns4})
    :ok = Session.prompt(s4, "dedup check")
    dedup_susp = collect_until(:turn_suspended)
    assert [%{calls: [%{execution_id: dedup_exec}]}] = of_type(dedup_susp, :turn_suspended)
    :ok = Sessions.stop(s4)

    # Simulate a crash between writing tool_result and clearing suspension by inserting tool_result directly.
    manual_msg = %{
      Message.tool_result(
        %Message.ToolCall{id: "c_dedup", name: "park_tool", arguments: %{}},
        {:ok, "already-saved"}
      )
      | id: Helyx.Session.Id.new(),
        execution_id: dedup_exec
    }

    :ok =
      Helyx.Store.append_entry(
        Helyx.Core.store(core),
        s4.id,
        "message",
        Helyx.Store.Codec.encode(manual_msg)
      )

    {:ok, s4_reloaded, :started} = Sessions.resume(core, id: s4.id)
    {:ok, snap4_r, _} = Session.subscribe(s4_reloaded)
    if snap4_r.turn != nil, do: _ = collect_until(:turn_end)

    assert {:error, :not_suspended} =
             Session.deliver_result(s4_reloaded, "tok_dedup", {:ok, "dup"})
  end

  @tag :tmp_dir
  test "early answer/delivery while sibling runs, immediate sibling flush, full tool API after approval, ToolQueue serial order, and background suspend refusal",
       %{tmp_dir: dir} do
    core =
      start_core(
        [LoopScriptProvider, ParkTool, SerialProbeTool, DurableApprovalHook],
        sessions_dir: dir
      )

    counter = :atomics.new(2, [])
    register_pt({SerialProbeTool, core}, counter)
    register_pt({ParkTool, core}, self())
    register_pt({DurableApprovalHook, core}, {self(), :pass})

    c_early = %Message.ToolCall{
      id: "c_early",
      name: "park_tool",
      arguments: %{"token" => "tok_early", "ask" => %{"prompt" => "Early ask?"}}
    }

    c_fast_sib = %Message.ToolCall{
      id: "c_fast_sib",
      name: "park_tool",
      arguments: %{"sibling" => true}
    }

    c_slow_sib = %Message.ToolCall{
      id: "c_slow_sib",
      name: "park_tool",
      arguments: %{"block_sibling" => true}
    }

    c_rich = %Message.ToolCall{
      id: "c_rich",
      name: "serial_probe",
      arguments: %{"rich_api" => true}
    }

    c_ser1 = %Message.ToolCall{id: "c_ser1", name: "serial_probe", arguments: %{"n" => 1}}
    c_ser2 = %Message.ToolCall{id: "c_ser2", name: "serial_probe", arguments: %{"n" => 2}}

    c_bg_susp = %Message.ToolCall{
      id: "c_bgs",
      name: "park_tool",
      arguments: %{"bg_suspend" => true}
    }

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call, c_early},
               {:tool_call, c_fast_sib},
               {:tool_call, c_slow_sib},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "early-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:tool_call, c_rich}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "rich-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:text_delta, "bg-wake-ok"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t6_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})

    {:ok, s} = Sessions.start(core, model: "loop_script/ok")
    {:ok, _snap, _ref} = Session.subscribe(s, answers: true)

    # 1. Early answer while slow sibling is STILL running + immediate fast sibling flush!
    :ok = Session.prompt(s, "early answer test")
    assert_receive {:sibling_started, sib_pid}

    # Wait for c_early :ask and c_fast_sib :tool_execution_end BEFORE slow sibling is released!
    early_ask_id =
      receive do
        {:helyx_event, %{type: :ask, data: %{call_id: "c_early", ask_id: id}}} -> id
      after
        2_000 -> flunk("did not receive early ask")
      end

    # Fast sibling result is flushed immediately while slow sibling is still blocked!
    assert_receive {:helyx_event,
                    %{type: :tool_execution_end, data: %{message: %{tool_call_id: "c_fast_sib"}}}},
                   2_000

    # Answering the advertised ask succeeds immediately while slow sibling is still running!
    :ok = Session.answer(s, early_ask_id, %{"ok" => true})
    send(sib_pid, :release_sibling)

    early_end = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(early_end, :turn_end)

    # 2. Full tool API (Tool.ask, Tool.start_call, Tool.background) inside a durably approved tool!
    :persistent_term.put({DurableApprovalHook, core}, {self(), :suspend})
    :ok = Session.prompt(s, "rich api test")
    rich_susp = collect_until(:turn_suspended)
    assert [%{ask_id: rich_ap_ask}] = of_type(rich_susp, :ask)
    :ok = Session.answer(s, rich_ap_ask, %{"decision" => "allow"})

    # Tool itself issues a live Tool.ask while running inside %Flow.Suspended{}!
    inner_ask_id =
      receive do
        {:helyx_event,
         %{type: :ask, data: %{request: %{"prompt" => "Nested tool ask?"}, ask_id: id}}} ->
          id
      after
        2_000 -> flunk("approved tool could not issue live Tool.ask")
      end

    # Disable hook suspension for the nested start_call child.
    :persistent_term.put({DurableApprovalHook, core}, {self(), :pass})
    :ok = Session.answer(s, inner_ask_id, %{"v" => "yes"})
    rich_end = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(rich_end, :turn_end)
    assert [%{message: rich_msg}] = of_type(rich_end, :tool_execution_end)
    assert Message.text(rich_msg) =~ "bg-started:yes:ran:"

    # Wait for background run and any wake turn to finish, then set the exact script for step 3+4!
    Helyx.Test.Events.wait_until(fn ->
      snap = Helyx.Test.Events.snapshot(s)

      snap.turn == nil and snap.queue.running == 0 and
        Enum.any?(
          snap.messages,
          &(&1.role == :user and Message.render_text(&1) =~ "bg-finished:")
        )
    end)

    Agent.update(turns, fn _ ->
      [
        [
          {:tool_call, c_ser1},
          {:tool_call, c_ser2},
          {:done, %{stop_reason: :tool_use, usage: nil}}
        ],
        [{:text_delta, "serial-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
        [{:tool_call, c_bg_susp}, {:done, %{stop_reason: :tool_use, usage: nil}}],
        [{:text_delta, "bg-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
      ]
    end)

    # Flush any residual events from the background wake turn before starting step 3.
    Stream.repeatedly(fn ->
      receive do
        {:helyx_event, _} -> :more
      after
        0 -> :done
      end
    end)
    |> Enum.take_while(&(&1 == :more))

    # 3. Two non-concurrent approved tools execute strictly serially via ToolQueue (never concurrently!).
    :persistent_term.put({DurableApprovalHook, core}, {self(), :suspend})
    :ok = Session.prompt(s, "two serial tools")
    ser_susp = collect_until(:turn_suspended)
    ser_asks = of_type(ser_susp, :ask)
    assert length(ser_asks) == 2

    # Switch model to non-suspendable harness while suspended: original turn MUST keep loop_script/ok!
    :ok = Session.set_model(s, "loop_script/ok")

    for %{ask_id: aid} <- ser_asks do
      :ok = Session.answer(s, aid, %{"decision" => "allow"})
    end

    ser_end = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(ser_end, :turn_end)
    assert :atomics.get(counter, 2) == 1

    # 4. Background run returning {:suspend, ...} fails cleanly without crashing the session!
    :persistent_term.put({DurableApprovalHook, core}, {self(), :pass})
    :ok = Session.prompt(s, "bg suspend")
    _ = collect_until(:turn_end)

    Helyx.Test.Events.wait_until(fn ->
      snap = Helyx.Test.Events.snapshot(s)

      snap.turn == nil and
        Enum.any?(snap.messages, fn m ->
          m.role == :user and
            Message.render_text(m) =~
              "durable suspension is not supported in background tool runs"
        end)
    end)

    assert Process.alive?(Session.pid(s))
  end

  @tag :tmp_dir
  test "security hooks (pre-hook & before tool.resume), removed tool refusal, persisted mode narrowing, set_model preservation, IdleStop with source, queue/timer hygiene, order-independent expiry, and store failure seq monotonicity",
       %{tmp_dir: dir} do
    core =
      start_core(
        [
          LoopScriptProvider,
          HarnessStubProvider,
          ParkTool,
          SerialProbeTool,
          IdleSourceTool,
          PrePolicyHook,
          DurableApprovalHook
        ],
        sessions_dir: dir,
        idle_stop_ms: 40
      )

    counter = :atomics.new(2, [])
    register_pt({SerialProbeTool, core}, counter)
    register_pt({ParkTool, core}, self())
    register_pt({PrePolicyHook, core}, {self(), :pass})
    register_pt({DurableApprovalHook, core}, {self(), :suspend})

    c_pre = %Message.ToolCall{id: "c_pre", name: "park_tool", arguments: %{"plain_ok" => true}}

    c_res_hook = %Message.ToolCall{
      id: "c_rh",
      name: "park_tool",
      arguments: %{"token" => "tok_rh"}
    }

    c_mode = %Message.ToolCall{id: "c_mode", name: "park_tool", arguments: %{"plain_ok" => true}}

    c_model = %Message.ToolCall{id: "c_mod", name: "serial_probe", arguments: %{"n" => 9}}

    c_ord_a = %Message.ToolCall{
      id: "c_oa",
      name: "park_tool",
      arguments: %{"token" => "tok_oa"}
    }

    c_ord_b = %Message.ToolCall{
      id: "c_ob",
      name: "park_tool",
      arguments: %{"token" => "tok_ob", "ttl_ms" => 50}
    }

    c_ab_q = %Message.ToolCall{
      id: "c_abq",
      name: "park_tool",
      arguments: %{"token" => "tok_abq"}
    }

    c_ab_sib = %Message.ToolCall{
      id: "c_absib",
      name: "park_tool",
      arguments: %{"block_sibling" => true}
    }

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [{:tool_call, c_pre}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "pre-denied"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:tool_call, c_res_hook}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "rh-denied"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:tool_call, c_mode}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "mode-kept"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:tool_call, c_model}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "model-kept"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [
               {:tool_call, c_ord_a},
               {:tool_call, c_ord_b},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "order-resumed"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [
               {:tool_call, c_ab_q},
               {:tool_call, c_ab_sib},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ]
           ]
         end},
        id: :t7_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})

    {:ok, s} = Sessions.start(core, model: "loop_script/ok", permission_mode: :full_access)
    {:ok, _snap, _ref} = Session.subscribe(s, answers: true)

    # 1. Hook BEFORE the suspending hook changes from :pass to {:deny, "pre-revoked"} -> tool denied!
    :ok = Session.prompt(s, "pre hook check")
    pre_susp = collect_until(:turn_suspended)
    assert [%{ask_id: pre_ask}] = of_type(pre_susp, :ask)
    :persistent_term.put({PrePolicyHook, core}, {self(), {:deny, "pre-revoked"}})
    :ok = Session.answer(s, pre_ask, %{"decision" => "allow"})
    pre_end = collect_until(:turn_end)
    assert [%{message: pre_msg}] = of_type(pre_end, :tool_execution_end)
    assert pre_msg.is_error == true and Message.text(pre_msg) =~ "pre-revoked"

    # 2. Policy before_tool hook denies tool.resume/3 when policy revokes permission!
    :persistent_term.put({PrePolicyHook, core}, {self(), :pass})
    :persistent_term.put({DurableApprovalHook, core}, {self(), :pass})
    :ok = Session.prompt(s, "resume hook check")
    _ = collect_until(:turn_suspended)
    :persistent_term.put({PrePolicyHook, core}, {self(), {:deny, "resume-revoked"}})
    :ok = Session.deliver_result(s, "tok_rh", {:ok, "payload"})
    rh_end = collect_until(:turn_end)
    assert [%{message: rh_msg}] = of_type(rh_end, :tool_execution_end)
    assert rh_msg.is_error == true and Message.text(rh_msg) =~ "resume-revoked"

    # 3. Mode narrowing while suspended (full_access -> supervised -> full_access) persists :supervised!
    :persistent_term.put({PrePolicyHook, core}, {self(), :pass})
    :persistent_term.put({DurableApprovalHook, core}, {self(), :suspend})
    :ok = Session.prompt(s, "mode narrowing check")
    mode_susp = collect_until(:turn_suspended)
    assert [%{ask_id: mode_ask}] = of_type(mode_susp, :ask)
    :ok = Session.set_mode(s, permission_mode: :supervised)
    :ok = Session.set_mode(s, permission_mode: :full_access)
    :ok = Session.answer(s, mode_ask, %{"decision" => "allow"})
    mode_end = collect_until(:turn_end)
    assert [%{message: mode_msg}] = of_type(mode_end, :tool_execution_end)
    assert Message.text(mode_msg) =~ "ran:supervised:"

    # 4. set_model to non-suspendable harness while suspended preserves susp.model for original turn!
    :ok = Session.prompt(s, "model preservation check")
    mod_susp = collect_until(:turn_suspended)
    assert [%{ask_id: mod_ask}] = of_type(mod_susp, :ask)
    :ok = Session.set_model(s, "harness_stub/ok")
    :ok = Session.answer(s, mod_ask, %{"decision" => "allow"})
    mod_end = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(mod_end, :turn_end)
    assert [%{message: mod_msg}] = of_type(mod_end, :tool_execution_end)
    assert Message.text(mod_msg) == "serial:9:loop_script/ok"
    :ok = Session.set_model(s, "loop_script/ok")

    # 5. Order-independent expiry: A delivered then B expires -> turn RESUMES so model sees A + B!
    :persistent_term.put({DurableApprovalHook, core}, {self(), :pass})
    :ok = Session.prompt(s, "order independent expiry")
    _ = collect_until(:turn_suspended)
    :ok = Session.deliver_result(s, "tok_oa", {:ok, "A-delivered"})
    ord_end = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(ord_end, :turn_end)

    assert Enum.any?(
             of_type(ord_end, :tool_execution_end),
             &(Message.text(&1.message) =~ "A-delivered")
           )

    assert Enum.any?(
             of_type(ord_end, :tool_execution_end),
             &(Message.text(&1.message) =~ "expired")
           )

    # 6. Queued follow-up & steer before suspension: dropped on abort with :queue_dropped
    #    (never starts a new turn) + stale expiry timer ignored in Idle!
    :ok = Session.prompt(s, "abort queue check")
    assert_receive {:sibling_started, ab_sib_pid}
    :ok = Session.follow_up(s, "queued before suspend")
    :ok = Session.steer(s, "steer before suspend")
    send(ab_sib_pid, :release_sibling)
    ab_susp = collect_until(:turn_suspended)
    assert of_type(ab_susp, :steer_unconfirmed) == []

    :ok = Session.abort(s)
    ab_end = collect_until(:turn_end)
    assert [%{messages: dropped_msgs}] = of_type(ab_end, :queue_dropped)
    assert length(dropped_msgs) == 2
    refute_receive {:helyx_event, %{type: :turn_start}}, 60
    send(Session.pid(s), {:timeout, make_ref(), :suspension_expiry})
    assert Process.alive?(Session.pid(s))
    :ok = Sessions.stop(s)

    # 7. Removed tool (tools: []) on reload fails closed (never returns raw JSON) + IdleStop unloads
    #    even with long-lived IdleSourceTool running!
    turns_rm =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "c_rm",
                  name: "park_tool",
                  arguments: %{"token" => "tok_rm", "ask" => %{"prompt" => "Answer?"}}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "removed-handled"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t7_rm_turns
      )

    :persistent_term.put({LoopScriptProvider, core}, {self(), turns_rm})
    {:ok, s_rm} = Sessions.start(core, model: "loop_script/ok")

    test_pid = self()

    sub_pid =
      spawn_link(fn ->
        {:ok, _snap, _r} = Session.subscribe(s_rm, answers: true)
        send(test_pid, {:sub_rm_ready, self()})

        Stream.repeatedly(fn ->
          receive do
            {:helyx_event, _} = msg -> send(test_pid, msg)
            :leave -> :stop
          end
        end)
        |> Enum.take_while(&(&1 != :stop))
      end)

    assert_receive {:sub_rm_ready, ^sub_pid}
    :ok = Session.prompt(s_rm, "park with source")
    rm_susp = collect_until(:turn_suspended)
    assert [%{ask_id: rm_ask}] = of_type(rm_susp, :ask)

    # Detach subscriber -> IdleStop unloads cleanly despite IdleSourceTool running!
    sub_ref = Process.monitor(sub_pid)
    send(sub_pid, :leave)
    assert_receive {:DOWN, ^sub_ref, :process, ^sub_pid, :normal}
    :ok = wait_until_gone(s_rm)

    # Reload with tools: [] -> answering must reject unavailable tool (never return raw JSON)!
    {:ok, s_rm2, :started} = Sessions.resume(core, id: s_rm.id, tools: [])
    {:ok, _snap, _r2} = Session.subscribe(s_rm2, answers: true)
    :ok = Session.answer(s_rm2, rm_ask, %{"ok" => true})
    rm_end = collect_until(:turn_end)
    assert [%{message: rm_msg}] = of_type(rm_end, :tool_execution_end)
    assert rm_msg.is_error == true and Message.text(rm_msg) =~ "is no longer available"
    :ok = Sessions.stop(s_rm2)

    # 8. Store write failure at park_call flips persisting: false and preserves monotonic event seq!
    ro_dir = Path.join(dir, "ro")
    File.mkdir_p!(ro_dir)
    ro_core = start_core([LoopScriptProvider, ParkTool], sessions_dir: ro_dir)

    ro_turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "c_ro",
                  name: "park_tool",
                  arguments: %{"token" => "tok_ro"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "ro-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t7_ro_turns
      )

    register_pt({LoopScriptProvider, ro_core}, {self(), ro_turns})
    {:ok, s_ro} = Sessions.start(ro_core, model: "loop_script/ok")
    {:ok, _snap, _r_ro} = Session.subscribe(s_ro)

    # Switch SQLite connection to read-only right after session creation so park write fails.
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core), "PRAGMA query_only = ON")

    :ok = Session.prompt(s_ro, "read only park")
    ro_events = collect_until(:turn_end)
    seqs = Enum.map(ro_events, & &1.seq)
    assert seqs == Enum.uniq(seqs)
    assert seqs == Enum.sort(seqs)
    {:ok, ro_snap, _} = Session.subscribe(s_ro)
    assert ro_snap.persisting == false
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core), "PRAGMA query_only = OFF")
  end

  @tag :tmp_dir
  test "two suspending hooks + tool resume/3 complete without looping, live Sessions.answer enforces tools opts, and mode narrowing persists across Live enter and supervised resume",
       %{tmp_dir: dir} do
    core =
      start_core(
        [LoopScriptProvider, ParkTool, PrePolicyHook, DurableApprovalHook],
        sessions_dir: dir
      )

    register_pt({ParkTool, core}, self())
    register_pt({PrePolicyHook, core}, {self(), {:suspend, %{"prompt" => "Pre approve?"}}})
    register_pt({DurableApprovalHook, core}, {self(), :suspend})

    c_chain = %Message.ToolCall{
      id: "c_chain",
      name: "park_tool",
      arguments: %{"token" => "tok_two_hooks"}
    }

    c_live_narrow = %Message.ToolCall{
      id: "c_ln",
      name: "park_tool",
      arguments: %{"token" => "tok_live_narrow"}
    }

    c_live_sib = %Message.ToolCall{
      id: "c_ls",
      name: "park_tool",
      arguments: %{"block_sibling" => true}
    }

    c_res_narrow = %Message.ToolCall{
      id: "c_rn",
      name: "park_tool",
      arguments: %{"plain_ok" => true}
    }

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [{:tool_call, c_chain}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "chain-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [
               {:tool_call, c_live_narrow},
               {:tool_call, c_live_sib},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "ln-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [{:tool_call, c_res_narrow}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "rn-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t8_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})

    {:ok, s} = Sessions.start(core, model: "loop_script/ok", permission_mode: :full_access)
    {:ok, _snap, _ref} = Session.subscribe(s, answers: true)

    # 1. Two suspending hooks (H1, H2) + tool with resume/3: H1 -> H2 -> tool parks -> deliver_result!
    :ok = Session.prompt(s, "two hooks then park")
    susp1 = collect_until(:turn_suspended)
    assert [%{ask_id: ask_h1, request: %{"prompt" => "Pre approve?"}}] = of_type(susp1, :ask)

    # Live Sessions.answer with explicit tools: [] must be rejected (never bypasses restrictions).
    assert {:error, :tools_exceeded} =
             Sessions.answer(core, s.id, ask_h1, %{"decision" => "allow"}, tools: [])

    :ok = Session.answer(s, ask_h1, %{"decision" => "allow"})

    ask_h2 =
      receive do
        {:helyx_event,
         %{type: :ask, data: %{ask_id: id, request: %{"prompt" => "Approve park_tool?"}}}} ->
          id
      after
        2_000 -> flunk("did not receive second hook ask")
      end

    :ok = Session.answer(s, ask_h2, %{"decision" => "allow"})

    # Tool runs and parks with tok_two_hooks; deliver_result succeeds even with H1 & H2 in :suspend!
    assert_receive {:park_tool_run, %{"token" => "tok_two_hooks"}, _ctx}, 2_000

    Helyx.Test.Events.wait_until(fn ->
      :ok == Session.deliver_result(s, "tok_two_hooks", {:ok, "job-ok"})
    end)

    chain_end = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(chain_end, :turn_end)
    assert [%{message: chain_msg}] = of_type(chain_end, :tool_execution_end)
    assert Message.text(chain_msg) == "resumed:job-ok"

    # 2. Mode narrowing while sibling runs in Live persists across stop + full_access reload!
    :persistent_term.put({PrePolicyHook, core}, {self(), :pass})
    :persistent_term.put({DurableApprovalHook, core}, {self(), :pass})
    :ok = Session.prompt(s, "narrow before enter")
    assert_receive {:sibling_started, sib_pid}

    Helyx.Test.Events.wait_until(fn ->
      {:ok, rows} =
        Helyx.DB.read(Helyx.Core.store(core), fn conn ->
          Helyx.DB.all(
            conn,
            "SELECT call_id FROM suspended_calls WHERE session_id = ?1 AND call_id = 'c_ln'",
            [s.id]
          )
        end)

      rows != []
    end)

    :ok = Session.set_mode(s, permission_mode: :supervised)

    {:ok, [[modes_json]]} =
      Helyx.DB.read(Helyx.Core.store(core), fn conn ->
        Helyx.DB.all(conn, "SELECT modes FROM suspensions WHERE session_id = ?1", [s.id])
      end)

    assert JSON.decode!(modes_json)["permission_mode"] == "supervised"

    send(sib_pid, :release_sibling)
    _ = collect_until(:turn_suspended)
    :ok = Sessions.stop(s)

    {:ok, s_re, :started} = Sessions.resume(core, id: s.id, permission_mode: :full_access)
    {:ok, _snap_re, _ref_re} = Session.subscribe(s_re, answers: true)
    :ok = Session.deliver_result(s_re, "tok_live_narrow", {:ok, "after-narrow"})
    assert_receive {:park_tool_resume, "tok_live_narrow", _, res_ctx}, 2_000
    assert res_ctx.permission_mode == :supervised
    _ = collect_until(:turn_end)

    # 3. Resuming under :supervised then widening to :full_access keeps :supervised for the turn!
    :persistent_term.put({DurableApprovalHook, core}, {self(), :suspend})
    :ok = Session.set_mode(s_re, permission_mode: :full_access)
    :ok = Session.prompt(s_re, "narrow on resume")
    rn_susp = collect_until(:turn_suspended)
    assert [%{ask_id: rn_ask}] = of_type(rn_susp, :ask)
    :ok = Sessions.stop(s_re)

    {:ok, s_sup, :started} = Sessions.resume(core, id: s.id, permission_mode: :supervised)
    {:ok, _snap_sup, _ref_sup} = Session.subscribe(s_sup, answers: true)
    :ok = Session.set_mode(s_sup, permission_mode: :full_access)
    :ok = Session.answer(s_sup, rn_ask, %{"decision" => "allow"})
    rn_end = collect_until(:turn_end)
    assert [%{message: rn_msg}] = of_type(rn_end, :tool_execution_end)
    assert Message.text(rn_msg) =~ "ran:supervised:"
  end

  @tag :tmp_dir
  test "queue overflow past 16 accepted items drains cleanly with O(N) accepted storage, dynamic source recovery waits for registration, abort/expiry clean background runs, and read-only store fails closed",
       %{tmp_dir: dir} do
    # 1. Queue overflow (1 serial + 18 concurrent = 19 accepted deliveries) + O(N) accepted storage!
    core = start_core([LoopScriptProvider, ParkTool, SerialProbeTool], sessions_dir: dir)
    register_pt({ParkTool, core}, self())
    register_pt({SerialProbeTool, :resume_gate, core}, {:block, self()})

    serial_call = %Message.ToolCall{
      id: "c_ser_hold",
      name: "serial_probe",
      arguments: %{"park_token" => "tok_ser_hold"}
    }

    many_calls =
      for i <- 1..18 do
        %Message.ToolCall{
          id: "c_many_#{i}",
          name: "park_tool",
          arguments: %{"token" => "tok_many_#{i}"}
        }
      end

    turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             Enum.map(many_calls, &{:tool_call, &1}) ++
               [{:tool_call, serial_call}, {:done, %{stop_reason: :tool_use, usage: nil}}],
             [{:text_delta, "all-19-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t9_turns
      )

    register_pt({LoopScriptProvider, core}, {self(), turns})
    {:ok, s} = Sessions.start(core, model: "loop_script/ok")
    {:ok, _snap, _ref} = Session.subscribe(s)
    :ok = Session.prompt(s, "19 parked calls")
    _ = collect_until(:turn_suspended)

    # Block the serial call, then deliver all 18 concurrent calls (payloads 16 KiB each = 288 KiB).
    :ok = Session.deliver_result(s, "tok_ser_hold", {:ok, "ser"})
    assert_receive {:serial_resume_blocked, ser_pid}, 2_000

    chunk = String.duplicate("z", 16_384)

    for i <- 1..18 do
      assert :ok == Session.deliver_result(s, "tok_many_#{i}", {:ok, chunk})
    end

    # O(N) accepted storage: one mutable row per call in suspended_calls (never quadratic!).
    {:ok, [[total_accepted_bytes]]} =
      Helyx.DB.read(Helyx.Core.store(core), fn conn ->
        Helyx.DB.all(
          conn,
          "SELECT COALESCE(SUM(LENGTH(accepted)), 0) FROM suspended_calls WHERE session_id = ?1",
          [s.id]
        )
      end)

    assert total_accepted_bytes < 450_000

    # Release serial call -> all 18 overflowed items pump cleanly and turn finishes!
    send(ser_pid, :unblock)
    done_19 = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(done_19, :turn_end)
    assert length(of_type(done_19, :tool_execution_end)) == 19
    :ok = Sessions.stop(s)

    # 2. Dynamic source recovery: accepted delivery replays AFTER DynamicParkSource registers!
    dyn_dir = Path.join(dir, "dyn")
    File.mkdir_p!(dyn_dir)
    dyn_core = start_core([LoopScriptProvider, DynamicParkSource], sessions_dir: dyn_dir)
    register_pt({DynamicParkSource, dyn_core}, self())
    register_pt({DynamicParkSource, :gate, dyn_core}, :block)

    dyn_turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "c_dyn",
                  name: "dyn_park",
                  arguments: %{"token" => "tok_dyn_1"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "dyn-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t9_dyn_turns
      )

    register_pt({LoopScriptProvider, dyn_core}, {self(), dyn_turns})
    {:ok, sd} = Sessions.start(dyn_core, model: "loop_script/ok")
    assert_receive {:dyn_source_ready, ^dyn_core, _}, 2_000
    {:ok, _snap_d, _ref_d} = Session.subscribe(sd)
    :ok = Session.prompt(sd, "run dynamic park")
    _ = collect_until(:turn_suspended)
    :ok = Session.deliver_result(sd, "tok_dyn_1", {:ok, "from-webhook"})
    assert_receive {:dyn_resume_blocked, _}, 2_000
    :ok = Sessions.stop(sd)

    :persistent_term.put({DynamicParkSource, :gate, dyn_core}, :pass)
    {:ok, sd2, :started} = Sessions.resume(dyn_core, id: sd.id)
    {:ok, snap_d2, _ref_d2} = Session.subscribe(sd2)
    if snap_d2.turn != nil, do: _ = collect_until(:turn_end)

    Helyx.Test.Events.wait_until(fn ->
      snap = Helyx.Test.Events.snapshot(sd2)

      snap.turn == nil and
        Enum.any?(snap.messages, fn m ->
          m.role == :tool_result and Message.text(m) == "dyn-resumed:from-webhook"
        end)
    end)

    :ok = Sessions.stop(sd2)

    # 3. Abort & live expiry clean up background runs (process killed AND queue.running == 0)!
    bg_dir = Path.join(dir, "bg")
    File.mkdir_p!(bg_dir)
    bg_core = start_core([LoopScriptProvider, ParkTool], sessions_dir: bg_dir)
    register_pt({ParkTool, bg_core}, self())

    bg_turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{id: "bg1", name: "park_tool", arguments: %{"bg_hold" => true}}},
               {:tool_call,
                %Message.ToolCall{
                  id: "pk1",
                  name: "park_tool",
                  arguments: %{"token" => "tok_bg_ab"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [
               {:tool_call,
                %Message.ToolCall{id: "bg2", name: "park_tool", arguments: %{"bg_hold" => true}}},
               {:tool_call,
                %Message.ToolCall{
                  id: "pk2",
                  name: "park_tool",
                  arguments: %{"token" => "tok_bg_exp", "ttl_ms" => 40}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ]
           ]
         end},
        id: :t9_bg_turns
      )

    register_pt({LoopScriptProvider, bg_core}, {self(), bg_turns})
    {:ok, sb} = Sessions.start(bg_core, model: "loop_script/ok")
    {:ok, _snap_b, _ref_b} = Session.subscribe(sb)

    # 3a. Abort revokes background run and resets queue.running to 0!
    :ok = Session.prompt(sb, "bg + park abort")
    assert_receive {:bg_hold_pid, bg_pid1}, 2_000
    bg_ref1 = Process.monitor(bg_pid1)
    _ = collect_until(:turn_suspended)
    :ok = Session.abort(sb)
    _ = collect_until(:turn_end)
    assert_receive {:DOWN, ^bg_ref1, :process, ^bg_pid1, _}, 2_000
    assert Helyx.Test.Events.snapshot(sb).queue.running == 0

    # 3b. Live expiry revokes background run and resets queue.running to 0!
    :ok = Session.prompt(sb, "bg + park expire")
    assert_receive {:bg_hold_pid, bg_pid2}, 2_000
    bg_ref2 = Process.monitor(bg_pid2)
    _ = collect_until(:turn_suspended)
    _ = collect_until(:turn_end)
    assert_receive {:DOWN, ^bg_ref2, :process, ^bg_pid2, _}, 2_000
    assert Helyx.Test.Events.snapshot(sb).queue.running == 0
    :ok = Sessions.stop(sb)

    # 4. Read-only SQLite fails closed on abort (emits ask_end + turn_end, returns :persistence_failed),
    #    on accept (ends live suspension cleanly so session is not wedged), and on completion!
    ro_dir2 = Path.join(dir, "ro2")
    File.mkdir_p!(ro_dir2)
    ro_core2 = start_core([LoopScriptProvider, ParkTool], sessions_dir: ro_dir2)
    register_pt({ParkTool, ro_core2}, self())
    register_pt({ParkTool, :resume_gate, ro_core2}, :block)

    ro_turns2 =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "ro_ab",
                  name: "park_tool",
                  arguments: %{"token" => "tok_ro_ab", "ask" => %{"prompt" => "Ro abort ask?"}}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "ro_acc",
                  name: "park_tool",
                  arguments: %{"token" => "tok_ro_acc", "ask" => %{"prompt" => "Ro accept ask?"}}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "after-ro-acc"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "ro_cmp",
                  name: "park_tool",
                  arguments: %{"token" => "tok_block_resume"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ]
           ]
         end},
        id: :t9_ro_turns
      )

    register_pt({LoopScriptProvider, ro_core2}, {self(), ro_turns2})
    {:ok, s_ro_ab} = Sessions.start(ro_core2, model: "loop_script/ok")
    {:ok, _snap_ra, _} = Session.subscribe(s_ro_ab, answers: true)
    :ok = Session.prompt(s_ro_ab, "abort fails closed")
    ra_susp = collect_until(:turn_suspended)
    assert [%{ask_id: ra_ask_id}] = of_type(ra_susp, :ask)
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core2), "PRAGMA query_only = ON")
    assert {:error, :persistence_failed} = Session.abort(s_ro_ab)
    ra_end = collect_until(:turn_end)
    assert [%{ask_id: ^ra_ask_id, outcome: :ended}] = of_type(ra_end, :ask_end)
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core2), "PRAGMA query_only = OFF")

    # Failed accept while suspended ends the live turn cleanly (not stuck :turn_suspended!).
    {:ok, s_ro_acc} = Sessions.start(ro_core2, model: "loop_script/ok")
    {:ok, _snap_racc, _} = Session.subscribe(s_ro_acc, answers: true)
    :ok = Session.prompt(s_ro_acc, "accept fails closed")
    racc_susp = collect_until(:turn_suspended)
    assert [%{ask_id: racc_ask_id}] = of_type(racc_susp, :ask)
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core2), "PRAGMA query_only = ON")

    assert {:error, :persistence_failed} =
             Session.deliver_result(s_ro_acc, "tok_ro_acc", {:ok, "v"})

    racc_end = collect_until(:turn_end)
    assert [%{ask_id: ^racc_ask_id, outcome: :ended}] = of_type(racc_end, :ask_end)
    assert [%{outcome: :error}] = of_type(racc_end, :turn_end)
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core2), "PRAGMA query_only = OFF")
    assert :ok == Session.prompt(s_ro_acc, "not stuck")
    _ = collect_until(:turn_end)
    :ok = Sessions.stop(s_ro_acc)

    {:ok, s_ro_cmp} = Sessions.start(ro_core2, model: "loop_script/ok")
    {:ok, _snap_rc, _} = Session.subscribe(s_ro_cmp)
    :ok = Session.prompt(s_ro_cmp, "completion fails closed")
    _ = collect_until(:turn_suspended)
    :ok = Session.deliver_result(s_ro_cmp, "tok_block_resume", {:ok, "val"})
    assert_receive {:resume_blocked, block_pid}, 2_000
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core2), "PRAGMA query_only = ON")
    send(block_pid, :unblock)
    cmp_end = collect_until(:turn_end)
    assert [%{outcome: :error}] = of_type(cmp_end, :turn_end)
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core2), "PRAGMA query_only = OFF")
  end

  @tag :tmp_dir
  test "earlier suspending hook preserves H2 deny, delayed dynamic source, per-item source timeout, and read-only abort/open",
       %{tmp_dir: dir} do
    # 1. Newly suspending earlier hook must preserve H2's recorded deny answer (never bypass H2)!
    core1 =
      start_core(
        [LoopScriptProvider, ParkTool, PrePolicyHook, DurableApprovalHook],
        sessions_dir: Path.join(dir, "c1")
      )

    register_pt({ParkTool, core1}, self())
    register_pt({PrePolicyHook, core1}, {self(), :pass})
    register_pt({DurableApprovalHook, core1}, {self(), :suspend})

    turns1 =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "c_newpre",
                  name: "park_tool",
                  arguments: %{"plain_ok" => true}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "denied-clean"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t10_turns1
      )

    register_pt({LoopScriptProvider, core1}, {self(), turns1})
    {:ok, s1} = Sessions.start(core1, model: "loop_script/ok", permission_mode: :full_access)
    {:ok, _snap, _} = Session.subscribe(s1, answers: true)
    :ok = Session.prompt(s1, "trigger H2 first")
    s1_susp = collect_until(:turn_suspended)
    assert [%{ask_id: h2_ask1}] = of_type(s1_susp, :ask)

    # Now H1 starts suspending; deny H2 -> H1 runs first and suspends, preserving H2's deny answer!
    :persistent_term.put({PrePolicyHook, core1}, {self(), {:suspend, %{"prompt" => "New H1?"}}})
    :ok = Session.answer(s1, h2_ask1, %{"decision" => "deny", "reason" => "nope"})

    h1_ask =
      receive do
        {:helyx_event, %{type: :ask, data: %{ask_id: id, request: %{"prompt" => "New H1?"}}}} ->
          id
      after
        2_000 -> flunk("expected newly suspending H1 ask")
      end

    :ok = Session.answer(s1, h1_ask, %{"decision" => "allow"})

    # After H1 allows, H2 re-runs with its persisted deny answer and immediately denies the tool!
    s1_end = collect_until(:turn_end)
    refute_receive {:park_tool_run, _, _}, 50
    assert [%{message: s1_msg}] = of_type(s1_end, :tool_execution_end)
    assert s1_msg.is_error == true and Message.text(s1_msg) =~ "nope"
    :ok = Sessions.stop(s1)

    # 2. Delayed dynamic source (200ms): first delivery after unload, mixed static+dynamic replay,
    #    and approval after unload all wait for registration and succeed!
    dyn_dir2 = Path.join(dir, "dyn2")
    File.mkdir_p!(dyn_dir2)

    dyn_core2 =
      start_core(
        [LoopScriptProvider, ParkTool, DynamicParkSource, DurableApprovalHook],
        sessions_dir: dyn_dir2
      )

    register_pt({DynamicParkSource, dyn_core2}, self())
    register_pt({DynamicParkSource, :gate, dyn_core2}, :pass)
    register_pt({DurableApprovalHook, dyn_core2}, {self(), :pass})

    dyn_turns2 =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "d_first",
                  name: "dyn_park",
                  arguments: %{"token" => "tok_df"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "df-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "s_sib",
                  name: "park_tool",
                  arguments: %{"token" => "tok_ss"}
                }},
               {:tool_call,
                %Message.ToolCall{
                  id: "d_sib",
                  name: "dyn_park",
                  arguments: %{"token" => "tok_ds"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "mixed-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             [
               {:tool_call, %Message.ToolCall{id: "d_ap", name: "dyn_park", arguments: %{}}},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "dap-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t10_dyn_turns2
      )

    register_pt({LoopScriptProvider, dyn_core2}, {self(), dyn_turns2})
    {:ok, sd} = Sessions.start(dyn_core2, model: "loop_script/ok")
    assert_receive {:dyn_source_ready, ^dyn_core2, _}, 2_000
    {:ok, _snap, _} = Session.subscribe(sd, answers: true)

    # 2a. First delivery after unload with 200ms source startup delay.
    :ok = Session.prompt(sd, "park dyn first")
    _ = collect_until(:turn_suspended)
    :ok = Sessions.stop(sd)
    :persistent_term.put({DynamicParkSource, :delay_ms, dyn_core2}, 200)
    :ok = Sessions.deliver_result(dyn_core2, sd.id, "tok_df", {:ok, "late-src"})

    Helyx.Test.Events.wait_until(fn ->
      snap = Helyx.Test.Events.snapshot(sd)

      snap.turn == nil and
        Enum.any?(
          snap.messages,
          &(&1.tool_call_id == "d_first" and Message.text(&1) == "dyn-resumed:late-src")
        )
    end)

    # 2b. Mixed static + dynamic siblings: static completes first while delayed source is still starting!
    {:ok, _snap_m, _} = Session.subscribe(sd, answers: true)
    :ok = Session.prompt(sd, "mixed static and dyn")
    _ = collect_until(:turn_suspended)
    :ok = Sessions.stop(sd)
    :ok = Sessions.deliver_result(dyn_core2, sd.id, "tok_ss", {:ok, "stat"})
    :ok = Sessions.deliver_result(dyn_core2, sd.id, "tok_ds", {:ok, "dyn"})

    Helyx.Test.Events.wait_until(fn ->
      snap = Helyx.Test.Events.snapshot(sd)

      snap.turn == nil and
        Enum.any?(
          snap.messages,
          &(&1.tool_call_id == "d_sib" and Message.text(&1) == "dyn-resumed:dyn")
        )
    end)

    # 2c. Approval ask on delayed dynamic tool after unload.
    :persistent_term.put({DurableApprovalHook, dyn_core2}, {self(), :suspend})
    {:ok, _snap_a, _} = Session.subscribe(sd, answers: true)
    :ok = Session.prompt(sd, "approve dyn after unload")
    ap_susp = collect_until(:turn_suspended)
    assert [%{ask_id: dyn_ap_ask}] = of_type(ap_susp, :ask)
    :ok = Sessions.stop(sd)
    :ok = Sessions.answer(dyn_core2, sd.id, dyn_ap_ask, %{"decision" => "allow"})

    Helyx.Test.Events.wait_until(fn ->
      snap = Helyx.Test.Events.snapshot(sd)

      snap.turn == nil and
        Enum.any?(snap.messages, &(&1.tool_call_id == "d_ap" and Message.text(&1) == "dyn-ok"))
    end)

    :ok = Sessions.stop(sd)

    # 3. Read-only SQLite: live abort with parked call returns :persistence_failed, live transcript
    #    stays valid (no open calls), mode narrowing failure on open stops replay, and concurrent stop
    #    never crashes with MatchError!
    ro_dir3 = Path.join(dir, "ro3")
    File.mkdir_p!(ro_dir3)
    ro_core3 = start_core([LoopScriptProvider, ParkTool], sessions_dir: ro_dir3)
    register_pt({ParkTool, ro_core3}, self())
    register_pt({ParkTool, :resume_gate, ro_core3}, :block)

    ro_turns3 =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "lp1",
                  name: "park_tool",
                  arguments: %{"token" => "tok_lp1"}
                }},
               {:tool_call,
                %Message.ToolCall{
                  id: "ls1",
                  name: "park_tool",
                  arguments: %{"block_sibling" => true}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "ro_m",
                  name: "park_tool",
                  arguments: %{"token" => "tok_block_resume"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ]
           ]
         end},
        id: :t10_ro_turns3
      )

    register_pt({LoopScriptProvider, ro_core3}, {self(), ro_turns3})
    {:ok, s_live_ab} = Sessions.start(ro_core3, model: "loop_script/ok")
    {:ok, _snap_la, _} = Session.subscribe(s_live_ab)
    :ok = Session.prompt(s_live_ab, "live park abort ro")
    assert_receive {:sibling_started, _}, 2_000

    Helyx.Test.Events.wait_until(fn ->
      {:ok, rows} =
        Helyx.DB.read(Helyx.Core.store(ro_core3), fn conn ->
          Helyx.DB.all(conn, "SELECT 1 FROM suspensions WHERE session_id = ?1", [s_live_ab.id])
        end)

      rows != []
    end)

    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core3), "PRAGMA query_only = ON")

    # Even when an earlier write (deliver_result) already stopped saving, live abort MUST still fail closed!
    assert {:error, :persistence_failed} =
             Session.deliver_result(s_live_ab, "tok_lp1", {:ok, "x"})

    assert {:error, :persistence_failed} = Session.abort(s_live_ab)
    # In-memory transcript has NO unmatched open tool calls after failed abort!
    assert Helyx.Session.Transcript.open_calls(Helyx.Test.Events.snapshot(s_live_ab).messages) ==
             []

    # Concurrent/subsequent Sessions.stop succeeds with :ok (never MatchError!).
    assert :ok == Sessions.stop(s_live_ab)
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core3), "PRAGMA query_only = OFF")

    # Failed mode narrowing on open stops replay of accepted item!
    {:ok, s_mod_ro} =
      Sessions.start(ro_core3, model: "loop_script/ok", permission_mode: :full_access)

    {:ok, _snap_mr, _} = Session.subscribe(s_mod_ro)
    :ok = Session.prompt(s_mod_ro, "mode ro open")
    _ = collect_until(:turn_suspended)
    :ok = Session.deliver_result(s_mod_ro, "tok_block_resume", {:ok, "v"})

    assert_receive {:park_tool_resume, "tok_block_resume", _, %{permission_mode: :full_access}},
                   2_000

    assert_receive {:resume_blocked, _}, 2_000
    :ok = Sessions.stop(s_mod_ro)

    :persistent_term.put({ParkTool, :resume_gate, ro_core3}, :pass)
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core3), "PRAGMA query_only = ON")

    {:ok, s_mod_ro2, :started} =
      Sessions.resume(ro_core3, id: s_mod_ro.id, permission_mode: :supervised)

    refute_receive {:park_tool_resume, "tok_block_resume", _, _}, 100
    assert Helyx.Test.Events.snapshot(s_mod_ro2).turn == nil
    :ok = Sessions.stop(s_mod_ro2)
    :ok = Helyx.Store.execute(Helyx.Core.store(ro_core3), "PRAGMA query_only = OFF")

    # 4. Deleted session fails closed on deliver_result & answer (UPDATE 0 rows -> :not_found),
    #    removed hook with persisted answer fails closed, prepare_stop during release blocks
    #    prompt/abort, and non-map/un-decodable metadata fails at park time!
    edge_dir = Path.join(dir, "edges")
    File.mkdir_p!(edge_dir)

    edge_core =
      start_core(
        [LoopScriptProvider, ParkTool, PrePolicyHook, DurableApprovalHook],
        sessions_dir: edge_dir
      )

    register_pt({ParkTool, edge_core}, self())
    register_pt({PrePolicyHook, edge_core}, {self(), :pass})
    register_pt({DurableApprovalHook, edge_core}, {self(), :pass})

    edge_turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             # 4a: deliver_result after DELETE FROM sessions
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "del_t",
                  name: "park_tool",
                  arguments: %{"token" => "tok_del_t"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             # 4b: answer (:pass hook) after DELETE FROM sessions
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "del_a",
                  name: "park_tool",
                  arguments: %{"plain_ok" => true}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             # 4c: removed hook with persisted answer
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "rm_h",
                  name: "park_tool",
                  arguments: %{"plain_ok" => true}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             # 4d: prepare_stop during async resource release
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "rel_sib",
                  name: "park_tool",
                  arguments: %{"slow_release" => true}
                }},
               {:tool_call,
                %Message.ToolCall{
                  id: "rel_pk",
                  name: "park_tool",
                  arguments: %{"token" => "tok_rel_pk", "ask" => %{"prompt" => "Release ask?"}}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "rel-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}],
             # 4e: bad metadata (struct + huge integer) rejected at park time
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "bm_1",
                  name: "park_tool",
                  arguments: %{"bad_meta" => "struct"}
                }},
               {:tool_call,
                %Message.ToolCall{
                  id: "bm_2",
                  name: "park_tool",
                  arguments: %{"bad_meta" => "bigint"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "bm-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :t10_edge_turns
      )

    register_pt({LoopScriptProvider, edge_core}, {self(), edge_turns})

    # 4a. Deleted session -> deliver_result returns :persistence_failed and never runs resume/3.
    {:ok, s_dt} = Sessions.start(edge_core, model: "loop_script/ok")
    {:ok, _snap, _} = Session.subscribe(s_dt)
    :ok = Session.prompt(s_dt, "del tool")
    _ = collect_until(:turn_suspended)

    :ok =
      Helyx.Store.execute(Helyx.Core.store(edge_core), "DELETE FROM sessions WHERE id = ?1", [
        s_dt.id
      ])

    assert {:error, :persistence_failed} = Session.deliver_result(s_dt, "tok_del_t", {:ok, "x"})
    refute_receive {:park_tool_resume, "tok_del_t", _, _}, 80
    :ok = Sessions.stop(s_dt)

    # 4b. Deleted session -> answer (hook returns :pass) returns :persistence_failed and never runs tool!
    :persistent_term.put({DurableApprovalHook, edge_core}, {self(), :suspend})
    {:ok, s_da} = Sessions.start(edge_core, model: "loop_script/ok")
    {:ok, _snap, _} = Session.subscribe(s_da, answers: true)
    :ok = Session.prompt(s_da, "del ask")
    da_susp = collect_until(:turn_suspended)
    assert [%{ask_id: da_ask}] = of_type(da_susp, :ask)

    :ok =
      Helyx.Store.execute(Helyx.Core.store(edge_core), "DELETE FROM sessions WHERE id = ?1", [
        s_da.id
      ])

    assert {:error, :persistence_failed} = Session.answer(s_da, da_ask, %{"decision" => "pass"})
    refute_receive {:park_tool_run, %{"plain_ok" => true}, _}, 80
    :ok = Sessions.stop(s_da)

    # 4c. H2 denies -> H1 suspends -> reload WITHOUT H2 -> approve H1 -> tool fails closed!
    {:ok, s_rmh} = Sessions.start(edge_core, model: "loop_script/ok")
    {:ok, _snap, _} = Session.subscribe(s_rmh, answers: true)
    :ok = Session.prompt(s_rmh, "rm hook with answer")
    rmh_susp = collect_until(:turn_suspended)
    assert [%{ask_id: rmh_h2}] = of_type(rmh_susp, :ask)

    :persistent_term.put(
      {PrePolicyHook, edge_core},
      {self(), {:suspend, %{"prompt" => "H1 gate?"}}}
    )

    :ok = Session.answer(s_rmh, rmh_h2, %{"decision" => "deny", "reason" => "blocked"})

    rmh_h1 =
      receive do
        {:helyx_event, %{type: :ask, data: %{ask_id: id, request: %{"prompt" => "H1 gate?"}}}} ->
          id
      after
        2_000 -> flunk("expected H1 gate ask")
      end

    :ok = Sessions.stop(s_rmh)

    edge_core_no_h2 =
      start_core([LoopScriptProvider, ParkTool, PrePolicyHook], sessions_dir: edge_dir)

    register_pt({ParkTool, edge_core_no_h2}, self())
    register_pt({PrePolicyHook, edge_core_no_h2}, {self(), {:suspend, %{"prompt" => "H1 gate?"}}})

    no_h2_turns =
      start_supervised!(
        {Agent,
         fn -> [[{:text_delta, "no-h2-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]] end},
        id: :t10_no_h2_turns
      )

    register_pt({LoopScriptProvider, edge_core_no_h2}, {self(), no_h2_turns})
    {:ok, s_rmh2, :started} = Sessions.resume(edge_core_no_h2, id: s_rmh.id)
    {:ok, _snap, _} = Session.subscribe(s_rmh2, answers: true)
    :ok = Session.answer(s_rmh2, rmh_h1, %{"decision" => "allow"})
    rmh_end = collect_until(:turn_end)
    refute_receive {:park_tool_run, %{"plain_ok" => true}, _}, 80
    assert [%{message: rmh_msg}] = of_type(rmh_end, :tool_execution_end)
    assert rmh_msg.is_error == true and Message.text(rmh_msg) =~ "is no longer available"
    :ok = Sessions.stop(s_rmh2)

    # 4d. prepare_stop during async resource release preserves snapshot asks, persists mode
    #     narrowing, and rejects prompt/abort/deliver_result/answer cleanly!
    :persistent_term.put({PrePolicyHook, edge_core}, {self(), :pass})
    :persistent_term.put({DurableApprovalHook, edge_core}, {self(), :pass})
    register_pt({ParkTool, :release_gate, edge_core}, self())

    {:ok, s_rel} =
      Sessions.start(edge_core, model: "loop_script/ok", permission_mode: :full_access)

    {:ok, _snap, _} = Session.subscribe(s_rel, answers: true)
    :ok = Session.prompt(s_rel, "slow release")
    rel_susp = collect_until(:turn_suspended)
    assert [%{ask_id: rel_ask_id}] = of_type(rel_susp, :ask)

    stop_task = Task.async(fn -> Sessions.stop(s_rel) end)
    assert_receive {:release_started, rel_pid}, 2_000
    assert {:error, :turn_suspended} = Session.prompt(s_rel, "concurrent prompt")
    assert {:error, :stopping} = Session.abort(s_rel)
    assert {:error, :stopping} = Session.deliver_result(s_rel, "tok_rel_pk", {:ok, "late"})
    assert {:error, :stopping} = Session.answer(s_rel, rel_ask_id, %{"ok" => true})

    # Snapshot during release keeps suspended: true AND open asks; set_mode narrowing persists!
    rel_snap = Helyx.Test.Events.snapshot(s_rel)
    assert %{suspended: true} = rel_snap.turn
    assert [%{ask_id: ^rel_ask_id}] = rel_snap.asks
    assert :ok == Session.set_mode(s_rel, permission_mode: :supervised)

    send(rel_pid, :finish_release)
    assert :ok == Task.await(stop_task)

    # Reload confirms durable suspension, open ask, and narrowed :supervised mode persisted!
    {:ok, s_rel2, :started} =
      Sessions.resume(edge_core, id: s_rel.id, permission_mode: :full_access)

    {:ok, snap_rel2, _} = Session.subscribe(s_rel2, answers: true)
    assert %{suspended: true} = snap_rel2.turn
    assert [%{ask_id: ^rel_ask_id}] = snap_rel2.asks
    :ok = Session.deliver_result(s_rel2, "tok_rel_pk", {:ok, "after-stop"})
    assert_receive {:park_tool_resume, "tok_rel_pk", _, rel_ctx}, 2_000
    assert rel_ctx.permission_mode == :supervised
    _ = collect_until(:turn_end)
    :ok = Sessions.stop(s_rel2)

    # 4e. Non-map struct and un-decodable huge-integer metadata fail at park time (session reopenable).
    {:ok, s_bm} = Sessions.start(edge_core, model: "loop_script/ok")
    {:ok, _snap, _} = Session.subscribe(s_bm)
    :ok = Session.prompt(s_bm, "bad meta")
    bm_end = collect_until(:turn_end)
    assert [%{outcome: :done}] = of_type(bm_end, :turn_end)
    bm_msgs = of_type(bm_end, :tool_execution_end)
    assert length(bm_msgs) == 2
    assert Enum.all?(bm_msgs, &(&1.message.is_error == true))
    :ok = Sessions.stop(s_bm)
    assert {:ok, s_bm2, :started} = Sessions.resume(edge_core, id: s_bm.id)
    :ok = Sessions.stop(s_bm2)
  end
end

defmodule Helyx.Session.SuspensionSourceTimeoutTest do
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1]
  import Helyx.Test.SessionCase, only: [start_core: 2]

  alias Helyx.{Message, Session, Sessions}
  alias Helyx.Session.SuspensionTest.{DynamicParkSource, LoopScriptProvider}

  @tag :tmp_dir
  test "per-item source timeout does not disable deferral for a later delivery after source recovery",
       %{tmp_dir: dir} do
    to_core = start_core([LoopScriptProvider, DynamicParkSource], sessions_dir: dir)
    :persistent_term.put({DynamicParkSource, to_core}, self())
    :persistent_term.put({DynamicParkSource, :gate, to_core}, :pass)

    on_exit(fn ->
      :persistent_term.erase({DynamicParkSource, to_core})
      :persistent_term.erase({DynamicParkSource, :gate, to_core})
      :persistent_term.erase({DynamicParkSource, :delay_ms, to_core})
      :persistent_term.erase({LoopScriptProvider, to_core})
      Application.delete_env(:helyx, :suspension_sources_wait_ms)
    end)

    to_turns =
      start_supervised!(
        {Agent,
         fn ->
           [
             [
               {:tool_call,
                %Message.ToolCall{
                  id: "d_to1",
                  name: "dyn_park",
                  arguments: %{"token" => "tok_to1"}
                }},
               {:tool_call,
                %Message.ToolCall{
                  id: "d_to2",
                  name: "dyn_park",
                  arguments: %{"token" => "tok_to2"}
                }},
               {:done, %{stop_reason: :tool_use, usage: nil}}
             ],
             [{:text_delta, "to-done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]
           ]
         end},
        id: :src_to_turns
      )

    :persistent_term.put({LoopScriptProvider, to_core}, {self(), to_turns})
    {:ok, s_to} = Sessions.start(to_core, model: "loop_script/ok")
    assert_receive {:dyn_source_ready, ^to_core, _}, 2_000
    {:ok, _snap_to, _} = Session.subscribe(s_to)
    :ok = Session.prompt(s_to, "two dyn calls")
    _ = collect_until(:turn_suspended)
    :ok = Sessions.stop(s_to)

    Application.put_env(:helyx, :suspension_sources_wait_ms, 80)

    # First delivery hits the 80ms source wait timeout while source startup takes 250ms.
    :persistent_term.put({DynamicParkSource, :delay_ms, to_core}, 250)
    :ok = Sessions.deliver_result(to_core, s_to.id, "tok_to1", {:ok, "too-early"})

    Helyx.Test.Events.wait_until(fn ->
      snap = Helyx.Test.Events.snapshot(s_to)

      Enum.any?(
        snap.messages,
        &(&1.tool_call_id == "d_to1" and &1.is_error == true and
            Message.text(&1) =~ "is no longer available")
      )
    end)

    # Wait for source to finish starting, then transition it back to :starting inside the SAME
    # live session (no unload!): second delivery MUST still defer and succeed!
    assert_receive {:dyn_source_ready, ^to_core, src_pid}, 2_000
    Application.put_env(:helyx, :suspension_sources_wait_ms, 2_000)
    send(src_pid, {:restart_source, 150})
    assert_receive {:dyn_source_restarting, ^to_core, ^src_pid}, 2_000

    :ok = Sessions.deliver_result(to_core, s_to.id, "tok_to2", {:ok, "after-restart"})

    Helyx.Test.Events.wait_until(fn ->
      snap = Helyx.Test.Events.snapshot(s_to)

      snap.turn == nil and
        Enum.any?(
          snap.messages,
          &(&1.tool_call_id == "d_to2" and Message.text(&1) == "dyn-resumed:after-restart")
        )
    end)

    :ok = Sessions.stop(s_to)
  end
end
