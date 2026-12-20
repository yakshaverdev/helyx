defmodule CodingAgent.Tool.NodeInvokeTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Node.Registry
  alias CodingAgent.Tool.NodeInvoke

  @tool %{name: "echo", description: "Echo the text", parameters: %{"type" => "object"}}

  setup do
    registry = start_supervised!({Registry, name: nil})
    %{registry: registry}
  end

  test "lists connected nodes and their tools", %{registry: registry} do
    assert {:ok, "no connected nodes"} =
             NodeInvoke.run(%{"action" => "list"}, "/", registry: registry)

    :ok = Registry.register(registry, "phone", %{name: "Phone", kind: :device, tools: [@tool]})
    :ok = Registry.register(registry, "box", %{name: "Box", kind: :server, tools: []})

    assert {:ok, text} = NodeInvoke.run(%{"action" => "list"}, "/", registry: registry)

    assert text ==
             "box (server, Box):\n  (no tools)\nphone (device, Phone):\n  - echo: Echo the text"
  end

  test "invokes a tool on a node", %{registry: registry} do
    pid =
      spawn(fn ->
        receive do
          {:helyx_node_invoke, ref, from, "echo", %{"text" => text}} ->
            send(from, {:helyx_node_result, ref, {:ok, "echo: " <> text}})
        end
      end)

    :ok =
      Registry.register(registry, "phone", %{name: "Phone", kind: :device, tools: [@tool]}, pid)

    args = %{
      "action" => "invoke",
      "node_id" => "phone",
      "tool" => "echo",
      "arguments" => %{"text" => "hi"}
    }

    assert {:ok, "echo: hi"} = NodeInvoke.run(args, "/", registry: registry)
  end

  test "returns clean errors", %{registry: registry} do
    :ok = Registry.register(registry, "phone", %{name: "Phone", kind: :device, tools: [@tool]})
    invoke = &NodeInvoke.run(%{"action" => "invoke", "node_id" => &1, "tool" => &2}, "/", &3)

    assert {:error, "node_invoke: unknown node"} = invoke.("tablet", "echo", registry: registry)

    assert {:error, "node_invoke: the node does not advertise this tool"} =
             invoke.("phone", "x", registry: registry)

    assert {:error, "node_invoke: the node did not answer in time"} =
             invoke.("phone", "echo", registry: registry, timeout_ms: 20)

    assert {:error, "node_invoke: the node registry is not running"} =
             invoke.("phone", "echo", registry: :no_such_registry)

    assert {:error, "node_invoke: invoke needs node_id and tool"} =
             NodeInvoke.run(%{"action" => "invoke"}, "/", registry: registry)

    assert {:error, "node_invoke: " <> _} =
             NodeInvoke.run(%{"action" => "drop"}, "/", registry: registry)
  end

  test "reports a disconnect during invoke", %{registry: registry} do
    pid = spawn(fn -> receive do: ({:helyx_node_invoke, _, _, _, _} -> exit(:boom)) end)

    :ok =
      Registry.register(registry, "phone", %{name: "Phone", kind: :device, tools: [@tool]}, pid)

    assert {:error, "node_invoke: the node disconnected"} =
             NodeInvoke.run(%{"action" => "invoke", "node_id" => "phone", "tool" => "echo"}, "/",
               registry: registry
             )
  end
end
