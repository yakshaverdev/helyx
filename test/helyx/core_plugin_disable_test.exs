defmodule Helyx.CorePluginDisableTest do
  use ExUnit.Case, async: true

  alias Helyx.Core
  alias Helyx.Message
  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Session.ToolRegistry
  alias Helyx.Test

  defmodule FakeTool do
    @moduledoc false

    defmacro __using__(opts) do
      name = Keyword.fetch!(opts, :name)

      quote do
        @behaviour Helyx.Tool
        def name, do: unquote(name)
        def description, do: inspect(__MODULE__)
        def parameters, do: %{"type" => "object", "properties" => %{}}
      end
    end
  end

  defmodule ProductTool do
    @moduledoc false
    use FakeTool, name: "product_greet"

    def run(%{"notify" => pid_str}, _cwd) do
      send(:erlang.list_to_pid(String.to_charlist(pid_str)), :product_tool_ran)
      {:ok, "ran"}
    end

    def run(_args, _cwd), do: {:ok, "hello from product"}
  end

  defmodule ReplacementProductTool do
    @moduledoc false
    use FakeTool, name: "product_greet"
    def run(_args, _cwd), do: {:ok, "hello from replacement"}
  end

  defmodule SecondTool do
    @moduledoc false
    use FakeTool, name: "second_tool"
    def run(_args, _cwd), do: {:ok, "second"}
  end

  defmodule BackgroundTool do
    @moduledoc false
    use FakeTool, name: "bg_sleep"

    def run(%{"notify" => pid_str}, _cwd) do
      {:ok, _place} = Helyx.Tool.background()
      :ok = Helyx.Tool.started("started")
      send(:erlang.list_to_pid(String.to_charlist(pid_str)), :bg_started)
      Process.sleep(:infinity)
    end
  end

  defmodule DynamicCollideSource do
    @moduledoc false
    @behaviour Helyx.Tool

    def entry do
      %{
        name: "product_greet",
        description: "dyn",
        parameters: %{"type" => "object", "properties" => %{}},
        exposure: :direct
      }
    end

    def source(%{core: core}) do
      {:ok, ["dyn"]} = Helyx.Tool.announce(["dyn"])
      :ok = Helyx.Tool.put_tools("dyn", {:ok, [entry()]})
      if pid = Process.whereis(:"dyn_src_#{core}"), do: send(pid, :dyn_ready)

      receive do
        {:EXIT, _pid, _reason} -> :ok
      end
    end

    def run(_args, _cwd), do: {:ok, "hello from dynamic source"}
  end

  defmodule SettleHook do
    @moduledoc false
    @behaviour Helyx.Hook
    def limit(:before_settle), do: 5_000
    def before_settle(_settle), do: :settle
  end

  defmodule DenyToolHook do
    @moduledoc false
    @behaviour Helyx.Hook
    def limit(:before_tool), do: 5_000
    def before_tool(%{tool: "second_tool"}), do: {:deny, "denied by hook"}
    def before_tool(_call), do: :allow
  end

  defmodule AskBeforeHook do
    @moduledoc false
    @behaviour Helyx.Hook
    def limit(:before_tool), do: 5_000

    def before_tool(%{tool: "product_greet"}) do
      case Helyx.Hook.ask(%{"question" => "allow product_greet?"}) do
        {:ok, %{"decision" => "allow"}} -> :allow
        _other -> {:deny, "denied"}
      end
    end

    def before_tool(_call), do: :allow
  end

  defmodule RaisingProvider do
    @moduledoc false
    use Helyx.Provider.Loop
    @impl true
    def id, do: raise("boom in id/0")
    @impl true
    def stream(_model, _context, _opts), do: {:ok, []}
  end

  defmodule HangingProvider do
    @moduledoc false
    @behaviour Helyx.Provider
    def id, do: "hanging"
    def init(_model, _opts, _context), do: {:ok, :ready}
    def request(_req, from, state), do: {:ok, [{:reply, from, :ok}], state}
    def info(_msg, state), do: {:ok, [], state}
  end

  defmodule ProbeMemory do
    @moduledoc false
    @behaviour Helyx.Memory
    def recall(_query, _opts), do: {:ok, []}

    def sync(entries, opts) do
      if pid = Process.whereis(:"probe_mem_#{opts[:core]}"),
        do: send(pid, {:memory_synced, length(entries)})

      :ok
    end
  end

  defmodule ScriptProvider do
    @moduledoc false
    use Helyx.Provider.Loop
    @impl true
    def id, do: "script_safe"

    @impl true
    def stream(model, _context, _opts) do
      items =
        Agent.get_and_update(String.to_existing_atom(model), fn
          [head | tail] -> {head, tail}
          [] -> {["done"], []}
        end)

      events =
        Enum.map(items, fn
          %ToolCall{} = call -> {:tool_call, call}
          text when is_binary(text) -> {:text_delta, text}
        end)

      stop = if Enum.any?(items, &match?(%ToolCall{}, &1)), do: :tool_use, else: :end_turn
      {:ok, events ++ [{:done, %{stop_reason: stop, usage: nil}}]}
    end
  end

  defp start_core(plugins) do
    name = :"safe_core_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: name, plugins: plugins})
    name
  end

  defp start_session(plugins, turns, opts \\ []) do
    core = start_core(plugins)
    {reg_prefix, opts} = Keyword.pop(opts, :register)
    if reg_prefix, do: Process.register(self(), :"#{reg_prefix}_#{core}")
    {sub_opts, start_opts} = Keyword.pop(opts, :subscribe, [])
    model = if is_binary(turns), do: turns, else: scripted_model(turns)
    {:ok, session} = Session.start(core, [model: model] ++ start_opts)
    {:ok, _snap, _ref} = Session.subscribe(session, sub_opts)
    {core, session}
  end

  defp scripted_model(turns) do
    name = :"script_turns_#{System.unique_integer([:positive])}"
    spec = %{id: name, start: {Agent, :start_link, [fn -> turns end, [name: name]]}}
    start_supervised!(spec)
    "script_safe/#{name}"
  end

  defp call(id, name, args \\ %{}), do: %ToolCall{id: id, name: name, arguments: args}
  defp notify_arg, do: %{"notify" => to_string(:erlang.pid_to_list(self()))}

  defp prompt_tool(session, text) do
    assert :ok = Session.prompt(session, text)
    assert_receive {:helyx_event, %{type: :tool_execution_end, data: %{message: msg}}}, 5_000
    assert_receive {:helyx_event, %{type: :turn_end, data: turn_end}}, 5_000
    {msg, turn_end}
  end

  test "disable_plugins/2 removes a fixed tool from live sessions and re-enables it" do
    turns = [[call("c1", "product_greet", notify_arg())], ["ok"], [call("c2", "product_greet")]]
    {core, session} = start_session([ScriptProvider, ProductTool], turns)
    assert ProductTool in Core.plugins(core, Helyx.Tool)

    # Disable after the session has cached its ToolRegistry and Hands.
    assert :ok = Core.disable_plugins(core, [ProductTool])
    refute ProductTool in Core.plugins(core, Helyx.Tool)
    assert Core.plugin_disabled?(core, ProductTool)

    {msg1, _} = prompt_tool(session, "call disabled")
    assert msg1.is_error and Message.text(msg1) =~ "unknown tool"
    refute_received :product_tool_ran

    assert :ok = Core.enable_plugins(core, [ProductTool])
    {msg2, _} = prompt_tool(session, "call restored")
    assert not msg2.is_error and Message.text(msg2) == "hello from product"
  end

  test "disable_plugins/2 cancels an in-flight approval wait and never runs the tool" do
    turns = [[call("c1", "product_greet", notify_arg())], ["done"]]
    plugins = [ScriptProvider, ProductTool, AskBeforeHook]
    {core, session} = start_session(plugins, turns, subscribe: [answers: true])

    assert :ok = Session.prompt(session, "run greet")
    assert_receive {:helyx_event, %{type: :ask, data: %{ask_id: ask_id}}}, 5_000
    assert :ok = Core.disable_plugins(core, [ProductTool])

    assert_receive {:helyx_event, %{type: :ask_end, data: %{ask_id: ^ask_id, outcome: :ended}}},
                   5_000

    assert {:error, :not_waiting} = Session.answer(session, ask_id, %{"decision" => "allow"})
    assert_receive {:helyx_event, %{type: :tool_execution_end, data: %{message: msg}}}, 5_000
    assert msg.is_error and Message.text(msg) =~ "plugin is disabled"
    refute_received :product_tool_ran
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
  end

  test "enable_plugins/2 registers omitted plugins, rejects bad ones, and isolates Cores" do
    core = start_core([ScriptProvider])
    other = start_core([ScriptProvider, ProductTool])
    refute ProductTool in Core.plugins(core, Helyx.Tool)

    assert :ok = Core.enable_plugins(core, [ProductTool])
    assert ProductTool in Core.plugins(core, Helyx.Tool)

    ps_pid = Process.whereis(Core.PluginState.server_name(core))

    for {label, mod, reason} <- [
          {"not a plugin", Test.NoInterface, {:not_a_plugin, Test.NoInterface}},
          {"child_spec requires restart", Test.MultiChild, {:requires_restart, Test.MultiChild}}
        ] do
      assert Core.enable_plugins(core, [mod]) == {:error, reason}, label
    end

    assert ProductTool in Core.plugins(core, Helyx.Tool)
    assert :ok = Core.disable_plugins(core, [ProductTool])
    refute ProductTool in Core.plugins(core, Helyx.Tool)
    assert ProductTool in Core.plugins(other, Helyx.Tool)

    assert Core.enable_plugins(core, [RaisingProvider]) ==
             {:error, {:plugin_callback_failed, %RuntimeError{message: "boom in id/0"}}}

    assert Process.whereis(Core.PluginState.server_name(core)) == ps_pid
    assert Core.plugin_disabled?(core, ProductTool)
    assert Core.plugins(core, Helyx.Tool) == []
  end

  test "disable, re-enable, and swap refresh live hooks and reject invalid swaps" do
    turns = [
      [call("c1", "second_tool")],
      ["d1"],
      [call("c2", "second_tool")],
      ["d2"],
      [call("c3", "second_tool")],
      ["d3"]
    ]

    # Start without DenyToolHook so swap_plugins proves a newly introduced denial hook takes effect.
    {core, session} = start_session([ScriptProvider, SecondTool, SettleHook], turns)

    assert :ok = Core.swap_plugins(core, [SettleHook], [DenyToolHook])
    assert Core.plugins(core, Helyx.Hook) == [DenyToolHook]
    {msg1, turn1} = prompt_tool(session, "after swap")
    assert msg1.is_error and Message.text(msg1) =~ "denied by hook"
    assert turn1.outcome == :done

    # Disabling removes the live hook; re-enabling enforces denial again without crashing Hands.
    assert :ok = Core.disable_plugins(core, [DenyToolHook])
    {unhooked, turn2} = prompt_tool(session, "while disabled")
    assert not unhooked.is_error and Message.text(unhooked) == "second"
    assert turn2.outcome == :done

    assert :ok = Core.enable_plugins(core, [DenyToolHook, SettleHook])
    {msg3, turn3} = prompt_tool(session, "after re-enable")
    assert msg3.is_error and Message.text(msg3) =~ "denied by hook"
    assert turn3.outcome == :done

    assert {:error, {:plugin_callback_failed, %RuntimeError{message: "boom in id/0"}}} =
             Core.swap_plugins(core, [DenyToolHook], [RaisingProvider])

    assert Core.plugins(core, Helyx.Hook) == [SettleHook, DenyToolHook]
    assert :ok = Core.swap_plugins(core, [DenyToolHook], [SettleHook])
    assert Core.plugins(core, Helyx.Hook) == [SettleHook]
  end

  test "disabling a running provider delivers provider_down and rejects subsequent starts" do
    {core, session} = start_session([HangingProvider], "hanging/m1")
    assert :ok = Session.prompt(session, "start hanging turn")
    assert_receive {:helyx_event, %{type: :turn_start}}, 5_000

    assert :ok = Core.disable_plugins(core, [HangingProvider])
    assert_receive {:helyx_event, %{type: :turn_end, data: %{error: error}}}, 5_000
    assert is_binary(error) and error =~ "provider plugin is disabled"

    assert :ok = Session.prompt(session, "second attempt")
    assert_receive {:helyx_event, %{type: :turn_end, data: %{error: second_error}}}, 5_000
    assert is_binary(second_error)
  end

  test "concurrent disable_plugins/2 calls merge cleanly and survive Registry restart" do
    core = start_core([ScriptProvider, ProductTool, SecondTool])

    tasks =
      for mod <- [ProductTool, SecondTool],
          do: Task.async(fn -> Core.disable_plugins(core, [mod]) end)

    assert [:ok, :ok] = Task.await_many(tasks)
    assert Core.plugin_disabled?(core, ProductTool) and Core.plugin_disabled?(core, SecondTool)

    reg = Core.sessions_registry(core)
    old_pid = Process.whereis(reg)
    :ok = Supervisor.terminate_child(core, reg)
    {:ok, new_pid} = Supervisor.restart_child(core, reg)
    assert new_pid != old_pid
    assert Core.plugin_disabled?(core, ProductTool) and Core.plugin_disabled?(core, SecondTool)
    assert Core.plugins(core, Helyx.Tool) == []
  end

  test "disabling a tool with an active background run emits background_end and frees the slot" do
    turns = [[call("bg1", "bg_sleep", notify_arg())], ["started"], ["after"]]
    {core, session} = start_session([ScriptProvider, BackgroundTool], turns)

    assert :ok = Session.prompt(session, "start background")
    assert_receive :bg_started, 5_000
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    assert :ok = Core.disable_plugins(core, [BackgroundTool])
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    snap = Helyx.Test.Events.snapshot(session)

    assert Enum.any?(
             snap.messages,
             &(&1.role == :user and Message.text(&1) =~ "plugin is disabled")
           )

    assert snap.queue.running == 0 and snap.queue.waiting == 0
  end

  test "disabling a memory plugin stops the live sync worker so subsequent turns do not sync" do
    plugins = [ScriptProvider, ProbeMemory]
    {core, session} = start_session(plugins, [["a"], ["b"]], register: :probe_mem)

    assert :ok = Session.prompt(session, "one")
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
    assert_receive {:memory_synced, _count}, 5_000

    assert :ok = Core.disable_plugins(core, [ProbeMemory])
    assert :ok = Session.prompt(session, "two")
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
    refute_receive {:memory_synced, _count}, 100
  end

  test "swap_plugins/3 replaces fixed tools both ways while preserving restrictions" do
    turns = [
      [call("t1", "product_greet")],
      ["ok"],
      [call("t2", "second_tool")],
      ["ok"],
      [call("t3", "product_greet")]
    ]

    {core, session} =
      start_session([ScriptProvider, ProductTool, SecondTool], turns, tools: ["product_greet"])

    assert :ok = Core.swap_plugins(core, [ProductTool], [ReplacementProductTool])
    {msg1, _} = prompt_tool(session, "replacement")
    assert msg1.tool_call_id == "t1" and not msg1.is_error
    assert Message.text(msg1) == "hello from replacement"

    # Session's tools: ["product_greet"] restriction must still block SecondTool.
    {msg2, _} = prompt_tool(session, "restricted")
    assert msg2.tool_call_id == "t2" and msg2.is_error
    assert Message.text(msg2) =~ "unknown tool: second_tool"

    assert :ok = Core.swap_plugins(core, [ReplacementProductTool], [ProductTool])
    {msg3, _} = prompt_tool(session, "original")
    assert msg3.tool_call_id == "t3" and not msg3.is_error
    assert Message.text(msg3) == "hello from product"
  end

  test "enabling a fixed tool overrides a colliding dynamic source tool" do
    turns = [[call("dyn_c1", "product_greet")], ["done"]]
    plugins = [ScriptProvider, DynamicCollideSource]
    {core, session} = start_session(plugins, turns, register: :dyn_src)
    assert_receive :dyn_ready, 5_000

    assert :ok = Core.enable_plugins(core, [ProductTool])
    {msg, _} = prompt_tool(session, "call product_greet")
    assert msg.tool_call_id == "dyn_c1" and not msg.is_error
    assert Message.text(msg) == "hello from product"

    reg = ToolRegistry.new([], MapSet.new(), [DynamicCollideSource])
    {:ok, reg, _, {:ok, ["dyn"]}} = ToolRegistry.announce(reg, DynamicCollideSource, ["dyn"])
    entry = DynamicCollideSource.entry()
    {:ok, reg, _, :ok} = ToolRegistry.put(reg, DynamicCollideSource, "dyn", {:ok, [entry]})
    refreshed = ToolRegistry.refresh_fixed(reg, core)
    assert Enum.count(refreshed.specs, &(&1.name == "product_greet")) == 1
    assert ToolRegistry.modules(refreshed)["product_greet"] == ProductTool
  end
end
