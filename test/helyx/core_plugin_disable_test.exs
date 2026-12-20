defmodule Helyx.CorePluginDisableTest do
  use ExUnit.Case, async: true

  alias Helyx.Message
  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Test

  defmodule ProductTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "product_greet"

    @impl true
    def description, do: "Greets from product code."

    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}

    @impl true
    def run(%{"notify" => pid_str}, _cwd) do
      send(:erlang.list_to_pid(String.to_charlist(pid_str)), :product_tool_ran)
      {:ok, "ran"}
    end

    def run(_args, _cwd), do: {:ok, "hello from product"}
  end

  defmodule DynamicCollideSource do
    @behaviour Helyx.Tool

    @impl true
    def source(%{core: core}) do
      {:ok, ["dyn"]} = Helyx.Tool.announce(["dyn"])

      :ok =
        Helyx.Tool.put_tools(
          "dyn",
          {:ok,
           [
             %{
               name: "product_greet",
               description: "Dynamic colliding tool.",
               parameters: %{"type" => "object", "properties" => %{}},
               exposure: :direct
             }
           ]}
        )

      if pid = Process.whereis(:"dyn_src_#{core}"), do: send(pid, :dyn_ready)

      receive do
        {:EXIT, _pid, _reason} -> :ok
      end
    end

    @impl true
    def run(_args, _cwd), do: {:ok, "hello from dynamic source"}
  end

  defmodule ReplacementProductTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "product_greet"

    @impl true
    def description, do: "Greets from replacement code."

    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}

    @impl true
    def run(_args, _cwd), do: {:ok, "hello from replacement"}
  end

  defmodule SecondTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "second_tool"

    @impl true
    def description, do: "Second tool."

    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}

    @impl true
    def run(_args, _cwd), do: {:ok, "second"}
  end

  defmodule BackgroundTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "bg_sleep"

    @impl true
    def description, do: "Starts a background run."

    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}

    @impl true
    def run(%{"notify" => pid_str}, _cwd) do
      parent = :erlang.list_to_pid(String.to_charlist(pid_str))

      with {:ok, _place} <- Helyx.Tool.background() do
        :ok = Helyx.Tool.started("started")
        send(parent, :bg_started)
        Process.sleep(:infinity)
      end
    end
  end

  defmodule SettleHook do
    @behaviour Helyx.Hook

    @impl true
    def limit(:before_settle), do: 5_000

    @impl true
    def before_settle(_settle), do: :settle
  end

  defmodule DenyToolHook do
    @behaviour Helyx.Hook

    @impl true
    def limit(:before_tool), do: 5_000

    @impl true
    def before_tool(%{tool: "second_tool"}), do: {:deny, "denied by hook"}
    def before_tool(_call), do: :allow
  end

  defmodule RaisingProvider do
    @behaviour Helyx.Provider

    @impl true
    def id, do: raise("boom in id/0")

    @impl true
    def init(_model, _opts, _context), do: {:ok, :ready}

    @impl true
    def request(_req, from, state), do: {:ok, [{:reply, from, :ok}], state}

    @impl true
    def info(_model, state), do: {:ok, [], state}
  end

  defmodule ProbeMemory do
    @behaviour Helyx.Memory

    @impl true
    def recall(_query, _opts), do: {:ok, []}

    @impl true
    def sync(entries, opts) do
      if pid = Process.whereis(:"probe_mem_#{opts[:core]}") do
        send(pid, {:memory_synced, length(entries)})
      end

      :ok
    end
  end

  defmodule HangingProvider do
    @behaviour Helyx.Provider

    @impl true
    def id, do: "hanging"

    @impl true
    def init(_model, _opts, _context), do: {:ok, :ready}

    @impl true
    def request({:turn, _id, _req}, from, state) do
      {:ok, [{:reply, from, :ok}], state}
    end

    def request(_req, from, state), do: {:ok, [{:reply, from, :ok}], state}

    @impl true
    def info(_model, state), do: {:ok, [], state}
  end

  defmodule AskBeforeHook do
    @behaviour Helyx.Hook

    @impl true
    def limit(:before_tool), do: 5_000

    @impl true
    def before_tool(%{tool: "product_greet"}) do
      case Helyx.Hook.ask(%{"question" => "allow product_greet?"}) do
        {:ok, %{"decision" => "allow"}} -> :allow
        _other -> {:deny, "denied"}
      end
    end

    def before_tool(_call), do: :allow
  end

  defmodule ScriptProvider do
    use Helyx.Provider.Loop

    @impl true
    def id, do: "script_safe"

    @impl true
    def stream(model, _context, _opts) do
      agent = String.to_existing_atom(model)

      items =
        Agent.get_and_update(agent, fn
          [head | tail] -> {head, tail}
          [] -> {["done"], []}
        end)

      events =
        Enum.map(items, fn
          %ToolCall{} = call -> {:tool_call, call}
          text when is_binary(text) -> {:text_delta, text}
        end)

      stop_reason = if Enum.any?(items, &match?(%ToolCall{}, &1)), do: :tool_use, else: :end_turn
      {:ok, events ++ [{:done, %{stop_reason: stop_reason, usage: nil}}]}
    end
  end

  defp start_core(plugins) do
    name = :"safe_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: name, plugins: plugins})
    name
  end

  defp scripted_model(list) do
    name = :"script_turns_#{System.unique_integer([:positive])}"
    start_supervised!(%{id: name, start: {Agent, :start_link, [fn -> list end, [name: name]]}})
    "script_safe/#{name}"
  end

  test "disable_plugins/2 removes plugins from Core and from already-open sessions" do
    core = start_core([ScriptProvider, ProductTool])
    assert ProductTool in Helyx.Core.plugins(core, Helyx.Tool)

    call = %ToolCall{
      id: "c1",
      name: "product_greet",
      arguments: %{"notify" => :erlang.pid_to_list(self()) |> to_string()}
    }

    {:ok, session} =
      Session.start(core, model: scripted_model([[call], ["done"]]))

    {:ok, _snap, _ref} = Session.subscribe(session)

    # Disable ProductTool AFTER the session has already cached its ToolRegistry and Hands.
    assert :ok = Helyx.Core.disable_plugins(core, [ProductTool])
    refute ProductTool in Helyx.Core.plugins(core, Helyx.Tool)
    assert Helyx.Core.plugin_disabled?(core, ProductTool)

    assert :ok = Session.prompt(session, "call it")

    assert_receive {:helyx_event, %{type: :tool_execution_end, data: %{message: msg}}}, 5_000
    assert msg.is_error
    assert Message.text(msg) =~ "unknown tool"
    refute_received :product_tool_ran
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
  end

  test "disable_plugins/2 cancels an in-flight call waiting on approval and never runs the tool" do
    core = start_core([ScriptProvider, ProductTool, AskBeforeHook])

    call = %ToolCall{
      id: "c1",
      name: "product_greet",
      arguments: %{"notify" => :erlang.pid_to_list(self()) |> to_string()}
    }

    {:ok, session} =
      Session.start(core, model: scripted_model([[call], ["done"]]))

    {:ok, _snap, _ref} = Session.subscribe(session, answers: true)
    assert :ok = Session.prompt(session, "run greet")

    assert_receive {:helyx_event, %{type: :ask, data: %{ask_id: ask_id}}}, 5_000

    # Enter safe mode while the tool call is blocked on approval.
    assert :ok = Helyx.Core.disable_plugins(core, [ProductTool])

    assert_receive {:helyx_event, %{type: :ask_end, data: %{ask_id: ^ask_id, outcome: :ended}}},
                   5_000

    assert {:error, :not_waiting} = Session.answer(session, ask_id, %{"decision" => "allow"})

    assert_receive {:helyx_event, %{type: :tool_execution_end, data: %{message: msg}}}, 5_000
    assert msg.is_error
    assert Message.text(msg) =~ "plugin is disabled"
    refute_received :product_tool_ran
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
  end

  test "enable_plugins/2 re-enables disabled plugins and registers plugins omitted at bare start" do
    core = start_core([ScriptProvider])
    refute ProductTool in Helyx.Core.plugins(core, Helyx.Tool)

    # Register a plugin that was omitted during a bare start.
    assert :ok = Helyx.Core.enable_plugins(core, [ProductTool])
    assert ProductTool in Helyx.Core.plugins(core, Helyx.Tool)

    # Reject invalid plugins or plugins requiring Core child_spec without mutating Core.
    assert {:error, {:not_a_plugin, Test.NoInterface}} =
             Helyx.Core.enable_plugins(core, [Test.NoInterface])

    assert {:error, {:requires_restart, Test.MultiChild}} =
             Helyx.Core.enable_plugins(core, [Test.MultiChild])

    assert Helyx.Core.plugins(core, Helyx.Tool) == [ProductTool]
  end

  test "disabling plugins in one Core does not affect an independent Core" do
    domain_core = start_core([ScriptProvider, ProductTool])
    repair_core = start_core([ScriptProvider, ProductTool])

    assert :ok = Helyx.Core.disable_plugins(domain_core, [ProductTool])
    refute ProductTool in Helyx.Core.plugins(domain_core, Helyx.Tool)
    assert ProductTool in Helyx.Core.plugins(repair_core, Helyx.Tool)
  end

  test "enable_plugins/2 refreshes live session hooks for approval and before_settle" do
    core = start_core([ScriptProvider, SecondTool, DenyToolHook, SettleHook])
    call = %ToolCall{id: "c1", name: "second_tool", arguments: %{}}

    {:ok, session} =
      Session.start(core, model: scripted_model([[call], ["done"]]))

    {:ok, _snap, _ref} = Session.subscribe(session)

    # Disable both hooks, then re-enable them while the session stays open.
    assert :ok = Helyx.Core.disable_plugins(core, [DenyToolHook, SettleHook])
    assert :ok = Helyx.Core.enable_plugins(core, [DenyToolHook, SettleHook])

    assert :ok = Session.prompt(session, "try denied tool")

    # Re-enabled DenyToolHook must still deny the call (not fail-open) and SettleHook must not crash Hands.
    assert_receive {:helyx_event, %{type: :tool_execution_end, data: %{message: msg}}}, 5_000
    assert msg.is_error
    assert Message.text(msg) =~ "denied by hook"
    assert_receive {:helyx_event, %{type: :turn_end, data: %{outcome: :done}}}, 5_000
  end

  test "disabling a running provider delivers provider_down and rejects subsequent starts" do
    core = start_core([HangingProvider])
    {:ok, session} = Session.start(core, model: "hanging/m1")
    {:ok, _snap, _ref} = Session.subscribe(session)

    assert :ok = Session.prompt(session, "start hanging turn")
    assert_receive {:helyx_event, %{type: :turn_start}}, 5_000

    assert :ok = Helyx.Core.disable_plugins(core, [HangingProvider])
    assert_receive {:helyx_event, %{type: :turn_end, data: %{error: error}}}, 5_000
    assert is_binary(error)
    assert error =~ "provider plugin is disabled"

    # Subsequent prompt on the same session fails promptly instead of restarting the disabled provider.
    assert :ok = Session.prompt(session, "second attempt")
    assert_receive {:helyx_event, %{type: :turn_end, data: %{error: second_error}}}, 5_000
    assert is_binary(second_error)
  end

  test "concurrent disable_plugins/2 calls do not overwrite each other and survive Registry restart" do
    core = start_core([ScriptProvider, ProductTool, SecondTool])

    [t1, t2] = [
      Task.async(fn -> Helyx.Core.disable_plugins(core, [ProductTool]) end),
      Task.async(fn -> Helyx.Core.disable_plugins(core, [SecondTool]) end)
    ]

    assert :ok = Task.await(t1)
    assert :ok = Task.await(t2)
    assert Helyx.Core.plugin_disabled?(core, ProductTool)
    assert Helyx.Core.plugin_disabled?(core, SecondTool)

    # Restart the Sessions Registry: PluginState preserves disabled plugins across Registry restarts.
    reg_name = Helyx.Core.sessions_registry(core)
    reg_pid = Process.whereis(reg_name)
    :ok = Supervisor.terminate_child(core, reg_name)
    {:ok, new_reg_pid} = Supervisor.restart_child(core, reg_name)
    assert new_reg_pid != reg_pid

    assert Helyx.Core.plugin_disabled?(core, ProductTool)
    assert Helyx.Core.plugin_disabled?(core, SecondTool)
    assert Helyx.Core.plugins(core, Helyx.Tool) == []
  end

  test "disabling a tool with an active background run emits background_end and frees the slot" do
    core = start_core([ScriptProvider, BackgroundTool])

    call = %ToolCall{
      id: "bg1",
      name: "bg_sleep",
      arguments: %{"notify" => :erlang.pid_to_list(self()) |> to_string()}
    }

    {:ok, session} = Session.start(core, model: scripted_model([[call], ["started"], ["after"]]))
    {:ok, _snap, _ref} = Session.subscribe(session)

    assert :ok = Session.prompt(session, "start background")
    assert_receive :bg_started, 5_000
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    assert :ok = Helyx.Core.disable_plugins(core, [BackgroundTool])

    # Background run completion reaches the session as a background user message
    # and frees the slot once delivered.
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    snap = Helyx.Test.Events.snapshot(session)

    assert Enum.any?(
             snap.messages,
             &(&1.role == :user and Message.text(&1) =~ "plugin is disabled")
           )

    assert snap.queue.running == 0
    assert snap.queue.waiting == 0
  end

  test "enable_plugins/2 rescues raising plugin callbacks without resetting disabled_plugins" do
    core = start_core([ScriptProvider, ProductTool])
    ps_before = Process.whereis(Helyx.Core.PluginState.server_name(core))

    assert :ok = Helyx.Core.disable_plugins(core, [ProductTool])
    assert Helyx.Core.plugin_disabled?(core, ProductTool)

    assert {:error, {:plugin_callback_failed, %RuntimeError{message: "boom in id/0"}}} =
             Helyx.Core.enable_plugins(core, [RaisingProvider])

    assert Process.whereis(Helyx.Core.PluginState.server_name(core)) == ps_before
    assert Helyx.Core.plugin_disabled?(core, ProductTool)
    refute ProductTool in Helyx.Core.plugins(core, Helyx.Tool)
  end

  test "enable_plugins/2 restores disabled fixed tools into an already-open session" do
    core = start_core([ScriptProvider, ProductTool])
    call = %ToolCall{id: "c1", name: "product_greet", arguments: %{}}

    {:ok, session} = Session.start(core, model: scripted_model([[call], ["done"]]))
    {:ok, _snap, _ref} = Session.subscribe(session)

    assert :ok = Helyx.Core.disable_plugins(core, [ProductTool])
    assert :ok = Helyx.Core.enable_plugins(core, [ProductTool])

    assert :ok = Session.prompt(session, "call restored tool")
    assert_receive {:helyx_event, %{type: :tool_execution_end, data: %{message: msg}}}, 5_000
    refute msg.is_error
    assert Message.text(msg) == "hello from product"
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
  end

  test "disabling a memory plugin stops the live sync worker so subsequent turns do not sync" do
    core = start_core([ScriptProvider, ProbeMemory])
    Process.register(self(), :"probe_mem_#{core}")

    {:ok, session} = Session.start(core, model: scripted_model([["first"], ["second"]]))
    {:ok, _snap, _ref} = Session.subscribe(session)

    assert :ok = Session.prompt(session, "one")
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
    assert_receive {:memory_synced, _count}, 5_000

    assert :ok = Helyx.Core.disable_plugins(core, [ProbeMemory])

    assert :ok = Session.prompt(session, "two")
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
    refute_receive {:memory_synced, _count}, 100
  end

  test "swap_plugins/3 atomically swaps hooks in Core and live sessions and leaves Core untouched on validation failure" do
    core = start_core([ScriptProvider, SecondTool, SettleHook])
    assert Helyx.Core.plugins(core, Helyx.Hook) == [SettleHook]

    call = %ToolCall{id: "swap_c1", name: "second_tool", arguments: %{}}
    {:ok, session} = Session.start(core, model: scripted_model([[call], ["done"]]))
    {:ok, _snap, _ref} = Session.subscribe(session)

    assert :ok = Helyx.Core.swap_plugins(core, [SettleHook], [DenyToolHook])
    assert Helyx.Core.plugins(core, Helyx.Hook) == [DenyToolHook]

    # Live session immediately enforces the replacement hook without an empty-hook window.
    assert :ok = Session.prompt(session, "call tool after swap")
    assert_receive {:helyx_event, %{type: :tool_execution_end, data: %{message: msg}}}, 5_000
    assert msg.is_error
    assert Message.text(msg) =~ "denied by hook"
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    assert {:error, {:plugin_callback_failed, %RuntimeError{message: "boom in id/0"}}} =
             Helyx.Core.swap_plugins(core, [DenyToolHook], [RaisingProvider])

    assert Helyx.Core.plugins(core, Helyx.Hook) == [DenyToolHook]

    assert :ok = Helyx.Core.swap_plugins(core, [DenyToolHook], [SettleHook])
    assert Helyx.Core.plugins(core, Helyx.Hook) == [SettleHook]
  end

  test "swap_plugins/3 replaces fixed tools in both directions for live sessions while preserving tool restrictions" do
    core = start_core([ScriptProvider, ProductTool, SecondTool])

    call_greet_1 = %ToolCall{id: "swap_t1", name: "product_greet", arguments: %{}}
    call_second = %ToolCall{id: "swap_t2", name: "second_tool", arguments: %{}}
    call_greet_2 = %ToolCall{id: "swap_t3", name: "product_greet", arguments: %{}}

    {:ok, session} =
      Session.start(core,
        model:
          scripted_model([
            [call_greet_1],
            ["ok1"],
            [call_second],
            ["ok2"],
            [call_greet_2],
            ["ok3"]
          ]),
        tools: ["product_greet"]
      )

    {:ok, _snap, _ref} = Session.subscribe(session)

    # Swap ProductTool -> ReplacementProductTool (same tool name, not in original all_fixed).
    assert :ok = Helyx.Core.swap_plugins(core, [ProductTool], [ReplacementProductTool])

    assert :ok = Session.prompt(session, "call replacement")

    assert_receive {:helyx_event,
                    %{
                      type: :tool_execution_end,
                      data: %{message: %{tool_call_id: "swap_t1"} = msg1}
                    }},
                   5_000

    refute msg1.is_error
    assert Message.text(msg1) == "hello from replacement"
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    # Session's tools: ["product_greet"] restriction must still block SecondTool.
    assert :ok = Session.prompt(session, "try restricted tool")

    assert_receive {:helyx_event,
                    %{
                      type: :tool_execution_end,
                      data: %{message: %{tool_call_id: "swap_t2"} = msg2}
                    }},
                   5_000

    assert msg2.is_error
    assert Message.text(msg2) =~ "unknown tool: second_tool"
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    # Swap back ReplacementProductTool -> ProductTool.
    assert :ok = Helyx.Core.swap_plugins(core, [ReplacementProductTool], [ProductTool])

    assert :ok = Session.prompt(session, "call original")

    assert_receive {:helyx_event,
                    %{
                      type: :tool_execution_end,
                      data: %{message: %{tool_call_id: "swap_t3"} = msg3}
                    }},
                   5_000

    refute msg3.is_error
    assert Message.text(msg3) == "hello from product"
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
  end

  test "enabling a fixed tool overrides any colliding dynamic source tool of the same name" do
    core = start_core([ScriptProvider, DynamicCollideSource])
    Process.register(self(), :"dyn_src_#{core}")

    call = %ToolCall{id: "dyn_c1", name: "product_greet", arguments: %{}}
    {:ok, session} = Session.start(core, model: scripted_model([[call], ["done"]]))
    {:ok, _snap, _ref} = Session.subscribe(session)
    assert_receive :dyn_ready, 5_000

    # Enable fixed ProductTool after the dynamic source already registered "product_greet".
    assert :ok = Helyx.Core.enable_plugins(core, [ProductTool])

    # Dispatch must route to fixed ProductTool, not DynamicCollideSource, with no duplicate spec.
    assert :ok = Session.prompt(session, "call product_greet")

    assert_receive {:helyx_event,
                    %{
                      type: :tool_execution_end,
                      data: %{message: %{tool_call_id: "dyn_c1"} = msg}
                    }},
                   5_000

    refute msg.is_error
    assert Message.text(msg) == "hello from product"
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    # Also verify ToolRegistry directly keeps a single spec for "product_greet".
    registry = Helyx.Session.ToolRegistry.new([], MapSet.new(), [DynamicCollideSource])

    {:ok, registry, _, {:ok, ["dyn"]}} =
      Helyx.Session.ToolRegistry.announce(registry, DynamicCollideSource, ["dyn"])

    {:ok, registry, _, :ok} =
      Helyx.Session.ToolRegistry.put(
        registry,
        DynamicCollideSource,
        "dyn",
        {:ok,
         [
           %{
             name: "product_greet",
             description: "Dynamic colliding tool.",
             parameters: %{"type" => "object", "properties" => %{}},
             exposure: :direct
           }
         ]}
      )

    refreshed = Helyx.Session.ToolRegistry.refresh_fixed(registry, core)
    assert Enum.count(refreshed.specs, &(&1.name == "product_greet")) == 1
    assert Helyx.Session.ToolRegistry.modules(refreshed)["product_greet"] == ProductTool
  end
end
