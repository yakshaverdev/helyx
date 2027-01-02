defmodule Helyx.CoreProductPluginsTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Core, Message, Session, Sessions}
  alias Helyx.Message.ToolCall

  defmodule ToolA do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "tool_a"
    @impl true
    def description, do: "product tool A"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}
    @impl true
    def run(_args, _cwd), do: {:ok, "from tool_a"}
  end

  defmodule ToolB do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "tool_b"
    @impl true
    def description, do: "product tool B"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}
    @impl true
    def run(_args, _cwd), do: {:ok, "from tool_b"}
  end

  defmodule DupNameTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "tool_a"
    @impl true
    def description, do: "collides with tool_a"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}
    @impl true
    def run(_args, _cwd), do: {:ok, "dup"}
  end

  defmodule ChildSpecTool do
    @behaviour Helyx.Tool
    def child_spec(opts), do: %{id: __MODULE__, start: {Agent, :start_link, [fn -> opts end]}}
    @impl true
    def name, do: "child_tool"
    @impl true
    def description, do: "needs restart"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}
    @impl true
    def run(_args, _cwd), do: {:ok, "ok"}
  end

  defmodule RaisingConcurrentTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "bad_concurrent"
    @impl true
    def description, do: "raises in concurrent?/0"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}
    @impl true
    def concurrent?, do: raise("boom concurrent")
    @impl true
    def run(_args, _cwd), do: {:ok, "never"}
  end

  defmodule SlowContext do
    @behaviour Helyx.ModelContext

    @impl true
    def build(context, opts) do
      if pid = Helyx.Core.plugin_config(opts[:core], :slow_context_notify) do
        send(pid, {:preparing_context, self()})

        receive do
          :continue_prepare -> :ok
        after
          2_000 -> :ok
        end
      end

      context
    end
  end

  defmodule ProductProvider do
    @behaviour Helyx.Provider
    @behaviour Helyx.Provider.Loop
    @impl Helyx.Provider
    def id, do: "prod_prov"
    @impl Helyx.Provider
    def native_tools?, do: false

    @impl Helyx.Provider
    def init(model, _tools, opts) do
      if pid = Helyx.Core.plugin_config(opts[:core], :provider_pid_notify),
        do: send(pid, {:provider_pid, self()})

      {:ok, Helyx.Provider.Loop.new(__MODULE__, model, opts)}
    end

    @impl Helyx.Provider
    defdelegate request(request, from, state), to: Helyx.Provider.Loop

    @impl Helyx.Provider
    defdelegate info(message, state), to: Helyx.Provider.Loop

    @impl Helyx.Provider.Loop
    def stream(_ref, _ctx, _opts) do
      {:ok,
       [{:text_delta, "from product provider"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
    end
  end

  defmodule ReplacementProductProvider do
    use Helyx.Provider.Loop
    @impl true
    def id, do: "prod_prov"
    @impl true
    def native_tools?, do: false

    @impl true
    def stream(_ref, _ctx, _opts),
      do:
        {:ok,
         [
           {:text_delta, "from replacement provider"},
           {:done, %{stop_reason: :end_turn, usage: nil}}
         ]}
  end

  defmodule NativeToolsProductProvider do
    use Helyx.Provider.Loop
    @impl true
    def id, do: "prod_prov"
    @impl true
    def native_tools?, do: true

    @impl true
    def stream(_ref, _ctx, _opts),
      do: {:ok, [{:text_delta, "native"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
  end

  defmodule PausingBareSettleHook do
    @behaviour Helyx.Hook
    @impl true
    def limit(:before_settle), do: 2_000

    @impl true
    def before_settle(_input) do
      pid = Helyx.Core.plugin_config(Helyx.Tool.context().core, :settle_notify)
      send(pid, {:bare_settle_paused, self()})

      receive do
        :resume_settle -> :settle
      after
        2_000 -> :settle
      end
    end
  end

  defmodule ProductSettleHoldHook do
    @behaviour Helyx.Hook
    @impl true
    def limit(:before_settle), do: 2_000

    @impl true
    def before_settle(_input) do
      :ok = Helyx.Tool.hold(:stale_settle_handle)

      if pid = Helyx.Core.plugin_config(Helyx.Tool.context().core, :settle_notify),
        do: send(pid, :stale_settle_hook_ran)

      :settle
    end

    @impl true
    def release(_handles, _mode, _deadline), do: []
  end

  defmodule PausingBareTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "pause_bare"
    @impl true
    def description, do: "pauses during run so product hooks can be disabled"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}

    @impl true
    def run(_args, _cwd) do
      pid = Helyx.Core.plugin_config(Helyx.Tool.context().core, :bare_tool_notify)
      send(pid, {:bare_tool_running, self()})

      receive do
        :resume_bare -> {:ok, "bare ok"}
      after
        2_000 -> {:ok, "bare timeout"}
      end
    end
  end

  defmodule AfterToolHoldProductHook do
    @behaviour Helyx.Hook
    @impl true
    def limit(:after_tool), do: 2_000

    @impl true
    def after_tool(_input) do
      :ok = Helyx.Tool.hold(:stale_hook_handle)

      if pid = Helyx.Core.plugin_config(Helyx.Tool.context().core, :bare_tool_notify),
        do: send(pid, :stale_after_hook_ran)

      :keep
    end

    @impl true
    def release(_handles, _mode, _deadline), do: []
  end

  defmodule PauseAllowHook do
    @behaviour Helyx.Hook
    @impl true
    def limit(:before_tool), do: 2_000

    @impl true
    def before_tool(%{tool: "tool_a"}) do
      if pid = Helyx.Core.plugin_config(Helyx.Tool.context().core, :hook_pause_notify) do
        send(pid, {:hook_paused, self()})

        receive do
          :release_hook -> :allow
        after
          2_000 -> :allow
        end
      else
        :allow
      end
    end

    def before_tool(_call), do: :allow
  end

  defmodule SlowBrokenProductContext do
    @behaviour Helyx.ModelContext

    @impl true
    def build(_context, opts) do
      if pid = Helyx.Core.plugin_config(opts[:core], :broken_ctx_notify) do
        send(pid, {:broken_ctx_waiting, self()})

        receive do
          :crash_now -> :ok
        after
          2_000 -> :ok
        end
      end

      raise RuntimeError, "context boom api_key=sk-ctxleak987654321"
    end
  end

  defmodule HealthyProductContext do
    @behaviour Helyx.ModelContext
    @impl true
    def build(context, _opts), do: %{context | system: ["healthy product context"]}
  end

  defmodule PrefixUserTextProductContext do
    @behaviour Helyx.ModelContext
    @impl true
    def build(context, _opts) do
      injected = %{Message.user("ephemeral injected") | id: "ephemeral_msg_1"}
      %{context | messages: context.messages ++ [injected]}
    end

    @impl true
    def user_text(text, _opts), do: "prefix: " <> text
  end

  defmodule EphemeralIdCompaction do
    @behaviour Helyx.Compaction

    @impl true
    def compact(%Helyx.Context{messages: messages} = context, _opts) do
      ephemeral = List.last(messages)

      {:summarize,
       %Helyx.Summary.Plan{
         first_kept_id: ephemeral.id,
         tokens_before: 10,
         context: context
       }}
    end
  end

  defmodule RaisingUserTextProductContext do
    @behaviour Helyx.ModelContext
    @impl true
    def build(context, _opts), do: context
    @impl true
    def user_text(_text, _opts), do: raise("user_text boom api_key=sk-utleak123456")
  end

  defmodule SlowBareCompaction do
    @behaviour Helyx.Compaction

    @impl true
    def compact(_context, _opts) do
      # Triggers the exact :DOWN :killed -> :context_timeout path immediately.
      Process.exit(self(), :kill)
    end
  end

  defmodule ExitingProductContext do
    @behaviour Helyx.ModelContext

    @impl true
    def build(_context, _opts) do
      GenServer.call(:helyx_missing_worker_xyz, {:secret, "sk-exitleak987654321"})
    end
  end

  defmodule CrashingHelper do
    def boom, do: raise("bare compaction helper boom")
  end

  defmodule DelegatingCrashingCompaction do
    @behaviour Helyx.Compaction
    @impl true
    def compact(_context, _opts), do: CrashingHelper.boom()
  end

  defmodule ErrorCompaction do
    @behaviour Helyx.Compaction
    @impl true
    def compact(_context, _opts), do: {:error, "nothing to compact"}
  end

  defmodule DenyToolBHook do
    @behaviour Helyx.Hook
    @impl true
    def limit(:before_tool), do: 1_000
    @impl true
    def before_tool(%{tool: "tool_b"}), do: {:deny, "blocked by product hook"}
    def before_tool(_call), do: :allow
  end

  defmodule CallToolProvider do
    use Helyx.Provider.Loop
    @impl true
    def id, do: "dyn"

    @impl true
    def stream(_ref, %Helyx.Context{messages: messages}, _opts) do
      case List.last(messages) do
        %Message{role: :tool_result} ->
          {:ok, [{:text_delta, "Done."}, {:done, %{stop_reason: :end_turn, usage: nil}}]}

        msg ->
          tool = Message.text(msg)

          {:ok,
           [
             {:tool_call, %ToolCall{id: "c_1", name: tool, arguments: %{}}},
             {:done, %{stop_reason: :tool_use, usage: nil}}
           ]}
      end
    end
  end

  defp prompt_tool(session, tool_name) do
    :ok = Session.prompt(session, tool_name)
    events = collect_until(:turn_end)
    [%{message: msg}] = of_type(events, :tool_execution_end)
    {msg.is_error, Message.text(msg)}
  end

  test "dynamically registers, replaces, disables, and re-enables product plugins for live sessions" do
    core = :"dyn_core_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core, plugins: [CallToolProvider]})

    {:ok, session} = Session.start(core, model: "dyn/m")
    {:ok, _snap, ref} = Session.subscribe(session)

    # Initially bare: tool_a is unknown.
    assert {true, text} = prompt_tool(session, "tool_a")
    assert text =~ "unknown tool"

    # Dynamically add ToolA: live session sees and executes it without restarting.
    assert :ok = Core.set_product_plugins(core, [ToolA])
    assert Core.product_plugins(core) == %{plugins: [ToolA], enabled: true}
    assert {false, "from tool_a"} = prompt_tool(session, "tool_a")

    # Replace ToolA with ToolB + DenyToolBHook: ToolA disappears, ToolB hits product hook.
    assert :ok = Core.set_product_plugins(core, [ToolB, DenyToolBHook])
    assert {true, text_a} = prompt_tool(session, "tool_a")
    assert text_a =~ "unknown tool"
    assert {true, text_b} = prompt_tool(session, "tool_b")
    assert text_b =~ "blocked by product hook"

    # Disable product plugins: ToolB disappears and bare plugins remain untouched.
    assert :ok = Core.disable_product_plugins(core)
    assert Core.product_plugins(core) == %{plugins: [ToolB, DenyToolBHook], enabled: false}
    assert {true, text_disabled} = prompt_tool(session, "tool_b")
    assert text_disabled =~ "unknown tool"

    # Re-enable restores product plugins; swap to [ToolB] lets ToolB succeed.
    assert :ok = Core.enable_product_plugins(core)
    assert Core.product_plugins(core).enabled == true
    assert :ok = Core.set_product_plugins(core, [ToolB])
    assert {false, "from tool_b"} = prompt_tool(session, "tool_b")

    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)

    # Dynamic product plugins survive Sessions Registry restart.
    registry = Core.sessions_registry(core)
    :ok = Supervisor.terminate_child(core, registry)
    assert Core.product_plugins(core) == %{plugins: [ToolB], enabled: true}
    {:ok, _} = Supervisor.restart_child(core, registry)
  end

  test "rejects invalid, overlapping, duplicate-named, and child_spec product plugins without mutating state" do
    core = :"dyn_err_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core, plugins: [CallToolProvider]})
    assert :ok = Core.set_product_plugins(core, [ToolA])

    for {label, bad} <- [
          {"not a list", :bad},
          {"duplicate module", [ToolA, ToolA]},
          {"overlaps bare plugin", [CallToolProvider]},
          {"not a plugin", [Enum]},
          {"duplicate tool name", [ToolA, DupNameTool]},
          {"child_spec requires restart", [ChildSpecTool]},
          {"raising concurrent?/0", [RaisingConcurrentTool]}
        ] do
      assert {:error, _} = Core.set_product_plugins(core, bad), label
    end

    # Previous valid product plugin set stays intact after all rejections.
    assert Core.product_plugins(core) == %{plugins: [ToolA], enabled: true}
    assert Core.plugins(core, Helyx.Tool) == [ToolA]
  end

  test "reconciles disabled product providers, attach allowlists, and ToolQueue concurrency swap" do
    core = :"dyn_sec_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core, plugins: [CallToolProvider]})
    assert :ok = Core.set_product_plugins(core, [ToolA, ProductProvider])

    # 1. Session using a product provider fails cleanly after the product provider is disabled.
    {:ok, s_prov} = Session.start(core, model: "prod_prov/m")
    {:ok, _snap, ref_p} = Session.subscribe(s_prov)
    :ok = Session.prompt(s_prov, "hi")
    events_ok = collect_until(:turn_end)
    assert Enum.any?(events_ok, &(&1.type == :turn_end and &1.data.outcome == :done))

    assert :ok = Core.disable_product_plugins(core)
    :ok = Session.prompt(s_prov, "hi again")
    events_err = collect_until(:turn_end)

    assert Enum.any?(
             events_err,
             &(&1.type == :turn_end and &1.data.outcome == :error and
                 &1.data.error =~ "unknown_provider")
           )

    Process.demonitor(ref_p, [:flush])
    :ok = Sessions.stop(s_prov)

    # 1b. Provider dying during Preparing while now disabled fails turn cleanly without hanging session.
    core_prep = :"dyn_prep_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Core,
       name: core_prep,
       plugins: [CallToolProvider, SlowContext],
       plugin_config: %{slow_context_notify: self(), provider_pid_notify: self()}}
    )

    assert :ok = Core.set_product_plugins(core_prep, [ProductProvider])
    {:ok, s_prep} = Session.start(core_prep, model: "prod_prov/m")
    {:ok, _snap, ref_prep} = Session.subscribe(s_prep)

    # First turn starts the provider process (unblock SlowContext immediately).
    :ok = Session.prompt(s_prep, "turn 1")
    assert_receive {:preparing_context, prep_pid1}, 1_000
    send(prep_pid1, :continue_prepare)
    assert_receive {:provider_pid, prov_pid}, 1_000
    _ = collect_until(:turn_end)

    # Second turn enters Preparing while old provider is still alive; disable provider and kill it.
    :ok = Session.prompt(s_prep, "turn 2")
    assert_receive {:preparing_context, prep_pid2}, 1_000
    assert :ok = Core.disable_product_plugins(core_prep)
    assert Process.alive?(prov_pid)
    prov_mon = Process.monitor(prov_pid)
    Process.exit(prov_pid, :kill)
    assert_receive {:DOWN, ^prov_mon, :process, ^prov_pid, :killed}, 1_000
    send(prep_pid2, :continue_prepare)

    events_prep_err = collect_until(:turn_end)

    assert Enum.any?(
             events_prep_err,
             &(&1.type == :turn_end and &1.data.outcome == :error and
                 &1.data.error =~ "unknown_provider")
           )

    # Session must NOT stay wedged: re-enabling provider lets the next prompt succeed!
    assert :ok = Core.enable_product_plugins(core_prep)
    :ok = Session.prompt(s_prep, "turn 3")
    assert_receive {:preparing_context, prep_pid3}, 1_000
    send(prep_pid3, :continue_prepare)
    assert_receive {:provider_pid, _prov_pid3}, 1_000
    events_prep_ok = collect_until(:turn_end)
    assert Enum.any?(events_prep_ok, &(&1.type == :turn_end and &1.data.outcome == :done))

    # 1c. Provider replacement settles old provider and ignores stale :provider_down without crashing.
    core_swap = :"dyn_swap_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Core,
       name: core_swap, plugins: [CallToolProvider], plugin_config: %{provider_pid_notify: self()}}
    )

    assert :ok = Core.set_product_plugins(core_swap, [ProductProvider])
    {:ok, s_swap} = Session.start(core_swap, model: "prod_prov/m")
    {:ok, _snap, ref_swap} = Session.subscribe(s_swap)
    :ok = Session.prompt(s_swap, "warmup")
    assert_receive {:provider_pid, old_prov_pid}, 1_000
    _ = collect_until(:turn_end)
    assert Process.alive?(old_prov_pid)

    assert :ok = Core.set_product_plugins(core_swap, [ReplacementProductProvider])
    :ok = Session.prompt(s_swap, "after swap")
    events_swap = collect_until(:turn_end)
    assert Enum.any?(events_swap, &(&1.type == :turn_end and &1.data.outcome == :done))

    assert Enum.any?(
             events_swap,
             &(&1.type == :message_update and Map.get(&1.data, :text_delta, "") =~ "replacement")
           )

    # Direct stale :provider_down message for an already-replaced pid is a safe no-op.
    swap_pid = GenServer.whereis(Helyx.Session.Server.via(core_swap, s_swap.id))
    send(swap_pid, {:provider_down, old_prov_pid, :killed})
    assert Process.alive?(swap_pid)
    Process.demonitor(ref_swap, [:flush])
    :ok = Sessions.stop(s_swap)

    # 1e. Two sessions failing simultaneously in a product ModelContext do NOT deadlock Core,
    # sanitize credentials from turn_end events, and disable product plugins cleanly.
    core_par = :"dyn_par_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Core,
       name: core_par, plugins: [CallToolProvider], plugin_config: %{broken_ctx_notify: self()}}
    )

    assert :ok = Core.set_product_plugins(core_par, [SlowBrokenProductContext])
    {:ok, s_p1} = Session.start(core_par, model: "dyn/m")
    {:ok, s_p2} = Session.start(core_par, model: "dyn/m")
    {:ok, _snap, ref_p1} = Session.subscribe(s_p1)
    {:ok, _snap, ref_p2} = Session.subscribe(s_p2)

    :ok = Session.prompt(s_p1, "p1")
    :ok = Session.prompt(s_p2, "p2")
    assert_receive {:broken_ctx_waiting, w1}, 1_000
    assert_receive {:broken_ctx_waiting, w2}, 1_000
    send(w1, :crash_now)
    send(w2, :crash_now)

    ev_p1 = collect_until(:turn_end)
    ev_p2 = collect_until(:turn_end)

    for evs <- [ev_p1, ev_p2] do
      turn_end = Enum.find(evs, &(&1.type == :turn_end))
      assert turn_end.data.outcome == :error
      refute turn_end.data.error =~ "sk-ctxleak987654321"
    end

    assert Core.product_plugins(core_par).enabled == false
    Process.demonitor(ref_p1, [:flush])
    Process.demonitor(ref_p2, [:flush])
    :ok = Sessions.stop(s_p1)
    :ok = Sessions.stop(s_p2)

    # 1f. Late failure from a replaced product context does NOT disable its healthy replacement,
    # and a normal bare Compaction error does NOT disable a healthy product context.
    assert :ok = Core.set_product_plugins(core_par, [SlowBrokenProductContext])
    {:ok, s_late} = Session.start(core_par, model: "dyn/m")
    {:ok, _snap, ref_late} = Session.subscribe(s_late)
    :ok = Session.prompt(s_late, "late")
    assert_receive {:broken_ctx_waiting, w_late}, 1_000
    assert :ok = Core.set_product_plugins(core_par, [HealthyProductContext])
    send(w_late, :crash_now)
    ev_late = collect_until(:turn_end)
    refute Enum.find(ev_late, &(&1.type == :turn_end)).data.error =~ "sk-ctxleak987654321"
    assert Core.product_plugins(core_par).enabled == true
    Process.demonitor(ref_late, [:flush])
    :ok = Sessions.stop(s_late)

    core_comp = :"dyn_comp_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core_comp, plugins: [CallToolProvider, ErrorCompaction]})
    assert :ok = Core.set_product_plugins(core_comp, [HealthyProductContext])
    {:ok, s_comp} = Session.start(core_comp, model: "dyn/m")
    {:ok, _snap, ref_comp} = Session.subscribe(s_comp)
    :ok = Session.compact(s_comp)
    _ = collect_until(:turn_end)
    assert Core.product_plugins(core_comp).enabled == true
    Process.demonitor(ref_comp, [:flush])
    :ok = Sessions.stop(s_comp)

    # A bare Compaction delegating to a crashing helper does NOT disable healthy product context.
    core_bcomp = :"dyn_bcomp_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Core, name: core_bcomp, plugins: [CallToolProvider, DelegatingCrashingCompaction]}
    )

    assert :ok = Core.set_product_plugins(core_bcomp, [HealthyProductContext])
    {:ok, s_bcomp} = Session.start(core_bcomp, model: "dyn/m")
    {:ok, _snap, ref_bcomp} = Session.subscribe(s_bcomp)
    :ok = Session.compact(s_bcomp)
    _ = collect_until(:turn_end)
    assert Core.product_plugins(core_bcomp).enabled == true
    Process.demonitor(ref_bcomp, [:flush])
    :ok = Sessions.stop(s_bcomp)

    # A GenServer.call :noproc exit in a product ModelContext disables product plugins,
    # redacts raw call arguments from turn_end, and lets the next turn recover.
    assert :ok = Core.set_product_plugins(core_par, [ExitingProductContext])
    {:ok, s_exit} = Session.start(core_par, model: "dyn/m")
    {:ok, _snap, ref_exit} = Session.subscribe(s_exit)
    :ok = Session.prompt(s_exit, "trigger noproc")
    ev_exit = collect_until(:turn_end)
    exit_end = Enum.find(ev_exit, &(&1.type == :turn_end))
    assert exit_end.data.outcome == :error
    refute exit_end.data.error =~ "sk-exitleak987654321"
    assert Core.product_plugins(core_par).enabled == false
    :ok = Session.prompt(s_exit, "tool_a")
    ev_rec = collect_until(:turn_end)
    assert Enum.any?(ev_rec, &(&1.type == :turn_end and &1.data.outcome == :done))
    Process.demonitor(ref_exit, [:flush])
    :ok = Sessions.stop(s_exit)

    # Raising product user_text/2 disables product plugins cleanly and lets the next prompt recover.
    assert :ok = Core.set_product_plugins(core_par, [RaisingUserTextProductContext])
    {:ok, s_ut} = Session.start(core_par, model: "dyn/m")
    {:ok, _snap, ref_ut} = Session.subscribe(s_ut)
    assert {:error, :product_context_failed} = Session.prompt(s_ut, "hi")
    assert Core.product_plugins(core_par).enabled == false
    assert :ok = Session.prompt(s_ut, "tool_a")
    ev_ut = collect_until(:turn_end)
    assert Enum.any?(ev_ut, &(&1.type == :turn_end and &1.data.outcome == :done))
    Process.demonitor(ref_ut, [:flush])
    :ok = Sessions.stop(s_ut)

    # Oversized expansion from a healthy product user_text/2 preserves :text_too_large without disabling.
    assert :ok = Core.set_product_plugins(core_par, [PrefixUserTextProductContext])
    {:ok, s_big} = Session.start(core_par, model: "dyn/m")
    near_limit = String.duplicate("a", Session.max_text_bytes() - 2)
    assert {:error, :text_too_large} = Session.prompt(s_big, near_limit)
    assert Core.product_plugins(core_par).enabled == true
    :ok = Sessions.stop(s_big)

    # Compaction validates first_kept_id against the original transcript, NOT context-injected messages.
    core_sum = :"dyn_sum_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core_sum, plugins: [CallToolProvider, EphemeralIdCompaction]})
    assert :ok = Core.set_product_plugins(core_sum, [PrefixUserTextProductContext])
    {:ok, s_sum} = Session.start(core_sum, model: "dyn/m")
    {:ok, _snap, ref_sum} = Session.subscribe(s_sum)
    :ok = Session.prompt(s_sum, "tool_a")
    ev_sum = collect_until(:turn_end)

    assert Enum.any?(
             ev_sum,
             &(&1.type == :turn_end and &1.data.outcome == :error and
                 &1.data.error =~ "bad_context")
           )

    Process.demonitor(ref_sum, [:flush])
    :ok = Sessions.stop(s_sum)

    # Unloaded provider during Prepare.start/2 (e.g. post-summary recovery after reload removed
    # the provider module) fails the turn cleanly instead of crashing the session with :undef.
    removed_mod = :"Elixir.HelyxTestRemovedProvider#{System.unique_integer([:positive])}"
    refute Helyx.Provider.Loop.loop?(removed_mod)

    turn_unloaded = %Helyx.Session.Turn{
      id: "t_unloaded",
      model: %Helyx.ModelRef{provider: "gone", model: "m"},
      provider: removed_mod
    }

    state_unloaded = %Helyx.Session.Server.State{
      id: "s_unloaded",
      core: core_sum,
      model: turn_unloaded.model,
      provider: removed_mod,
      cwd: File.cwd!(),
      runs: %Helyx.Session.Runs{},
      phase: %Helyx.Session.Server.Flow.Preparing{turn: turn_unloaded, provider: :none}
    }

    next_unloaded = Helyx.Session.Server.Prepare.start(state_unloaded, :auto)
    assert %Helyx.Session.Server.Flow.Idle{} = next_unloaded.phase

    # A bare Compaction timeout does NOT disable a healthy product ModelContext.
    core_to = :"dyn_to_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core_to, plugins: [CallToolProvider, SlowBareCompaction]})
    assert :ok = Core.set_product_plugins(core_to, [HealthyProductContext])
    {:ok, s_to} = Session.start(core_to, model: "dyn/m")
    {:ok, _snap, ref_to} = Session.subscribe(s_to)
    :ok = Session.prompt(s_to, "timeout in bare compaction")
    ev_to = collect_until(:turn_end)
    assert Enum.any?(ev_to, &(&1.type == :turn_end and &1.data.outcome == :error))
    assert Core.product_plugins(core_to).enabled == true

    # Repeated disable_product_plugins is idempotent (no extra generation bump).
    assert :ok = Core.disable_product_plugins(core_to)
    gen_disabled = Helyx.Core.PluginState.snapshot!(core_to).generation
    assert :ok = Core.disable_product_plugins(core_to)
    assert Helyx.Core.PluginState.snapshot!(core_to).generation == gen_disabled
    Process.demonitor(ref_to, [:flush])
    :ok = Sessions.stop(s_to)

    # 1g. An in-flight tool paused in before_tool aborts instead of executing if plugins reload.
    core_hook = :"dyn_hook_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Core,
       name: core_hook, plugins: [CallToolProvider], plugin_config: %{hook_pause_notify: self()}}
    )

    assert :ok = Core.set_product_plugins(core_hook, [ToolA, PauseAllowHook])
    {:ok, s_hook} = Session.start(core_hook, model: "dyn/m")
    {:ok, _snap, ref_hook} = Session.subscribe(s_hook)
    :ok = Session.prompt(s_hook, "tool_a")
    assert_receive {:hook_paused, hook_pid}, 1_000
    assert :ok = Core.set_product_plugins(core_hook, [ToolA, DenyToolBHook])
    send(hook_pid, :release_hook)
    events_hook = collect_until(:turn_end)
    [%{message: hook_msg}] = of_type(events_hook, :tool_execution_end)
    assert hook_msg.is_error == true
    assert Message.text(hook_msg) =~ "plugins reloaded"
    Process.demonitor(ref_hook, [:flush])
    :ok = Sessions.stop(s_hook)

    # 1h. A pending product after_tool hook whose plugin generation became stale while a bare
    # tool ran is rejected before it can start or acquire handles.
    core_after = :"dyn_after_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Core,
       name: core_after,
       plugins: [CallToolProvider, PausingBareTool],
       plugin_config: %{bare_tool_notify: self()}}
    )

    assert :ok = Core.set_product_plugins(core_after, [AfterToolHoldProductHook])
    {:ok, s_after} = Session.start(core_after, model: "dyn/m")
    {:ok, _snap, ref_after} = Session.subscribe(s_after)
    :ok = Session.prompt(s_after, "pause_bare")
    assert_receive {:bare_tool_running, bare_pid}, 1_000
    assert :ok = Core.disable_product_plugins(core_after)
    send(bare_pid, :resume_bare)
    _ = collect_until(:turn_end)
    refute_receive :stale_after_hook_ran, 50
    Process.demonitor(ref_after, [:flush])
    assert :ok = Sessions.stop(s_after)

    # Stale product before_settle hook is likewise rejected before running or acquiring handles.
    core_settle = :"dyn_settle_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Core,
       name: core_settle,
       plugins: [CallToolProvider, PausingBareSettleHook],
       plugin_config: %{settle_notify: self()}}
    )

    assert :ok = Core.set_product_plugins(core_settle, [ProductSettleHoldHook])
    {:ok, s_settle} = Session.start(core_settle, model: "dyn/m")
    {:ok, _snap, ref_settle} = Session.subscribe(s_settle)
    :ok = Session.prompt(s_settle, "tool_a")
    assert_receive {:bare_settle_paused, settle_pid}, 1_000
    assert :ok = Core.disable_product_plugins(core_settle)
    send(settle_pid, :resume_settle)
    _ = collect_until(:turn_end)
    refute_receive :stale_settle_hook_ran, 50
    Process.demonitor(ref_settle, [:flush])
    assert :ok = Sessions.stop(s_settle)

    Process.demonitor(ref_prep, [:flush])
    :ok = Sessions.stop(s_prep)

    # 1d. Runs.run_tool resolves tools and hooks from the same plugin generation even on a stale session state.
    assert :ok = Core.set_product_plugins(core, [ToolB, DenyToolBHook])
    stale_snap = Helyx.Core.PluginState.snapshot!(core)

    stale_registry =
      Helyx.Session.ToolRegistry.refresh_fixed(
        %Helyx.Session.ToolRegistry{},
        stale_snap.fixed_tools,
        stale_snap.fixed_concurrent
      )

    stale_state = %Helyx.Session.Server.State{
      id: "stale_gen_check",
      core: core,
      model: %Helyx.ModelRef{provider: "dyn", model: "m"},
      provider: CallToolProvider,
      cwd: File.cwd!(),
      runs: %Helyx.Session.Runs{},
      plugin_generation: stale_snap.generation,
      registry: stale_registry
    }

    assert :ok = Core.disable_product_plugins(core)

    next_state =
      Helyx.Session.Runs.run_tool(
        stale_state,
        "t1",
        %ToolCall{id: "c_stale", name: "tool_b", arguments: %{}},
        %{}
      )

    assert next_state.plugin_generation > stale_snap.generation
    assert map_size(next_state.runs.tasks) == 0

    # 2. Replacing a provider with a native-tool provider on a tools-restricted session fails cleanly.
    assert :ok = Core.set_product_plugins(core, [ToolA, ProductProvider])
    {:ok, s_restr} = Session.start(core, model: "prod_prov/m", tools: [])
    {:ok, _snap, ref_r} = Session.subscribe(s_restr)
    assert :ok = Core.set_product_plugins(core, [ToolA, NativeToolsProductProvider])
    :ok = Session.prompt(s_restr, "hi")
    events_r = collect_until(:turn_end)

    assert Enum.any?(
             events_r,
             &(&1.type == :turn_end and &1.data.outcome == :error and
                 &1.data.error =~ "tools_limit_unsupported")
           )

    Process.demonitor(ref_r, [:flush])
    :ok = Sessions.stop(s_restr)

    # 3. Restricted session with only: ["tool_a"] refuses attach with tools: [] even while tool_a is disabled.
    assert :ok = Core.set_product_plugins(core, [ToolA])
    {:ok, s_only} = Session.start(core, model: "dyn/m", tools: ["tool_a"])
    assert :ok = Core.disable_product_plugins(core)

    assert {:error, :tools_exceeded} =
             GenServer.call(Helyx.Session.Server.via(core, s_only.id), {:attach, [], []})

    :ok = Sessions.stop(s_only)

    # 4. ToolQueue re-evaluates concurrency on BOTH request/5 and result/4 when a tool flips concurrent -> serial.
    q =
      Enum.reduce(1..9, %Helyx.Session.ToolQueue{}, fn i, acc ->
        call = %ToolCall{id: "#{i}", name: "swap", arguments: %{}}
        {:ok, {next, _}} = Helyx.Session.ToolQueue.request(acc, call, 10, true)
        next
      end)

    assert map_size(q.running) == 8 and length(q.waiting) == 1
    # Complete call 1 while tool is now serial: call 9 must stay waiting (7 still running).
    {q, effects_res} = Helyx.Session.ToolQueue.result(q, "1", {:ok, "done"}, fn _ -> false end)
    assert [{:result, "1", {:ok, "done"}}] = effects_res
    assert map_size(q.running) == 7 and length(q.waiting) == 1
    # Adding a 10th request must NOT start call 9 alongside the 7 running calls.
    c10 = %ToolCall{id: "10", name: "swap", arguments: %{}}

    {:ok, {q, effects_req}} =
      Helyx.Session.ToolQueue.request(q, c10, 10, false, fn _ -> false end)

    assert effects_req == []
    assert map_size(q.running) == 7 and length(q.waiting) == 2

    # 5. ToolRegistry source updates do not bump fixed_version (preventing idle provider restarts/leaks).
    reg = Helyx.Session.ToolRegistry.new([], MapSet.new(), [__MODULE__])
    {:ok, reg2, _, _} = Helyx.Session.ToolRegistry.announce(reg, __MODULE__, ["g"])
    assert reg2.version > reg.version
    assert reg2.fixed_version == reg.fixed_version
  end
end
