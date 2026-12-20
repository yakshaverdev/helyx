defmodule Helyx.CoreSafeModeTest do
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
    assert Message.text(msg) =~ "safe mode"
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
end
