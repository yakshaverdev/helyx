defmodule CodingAgent.Tool.NodeInvokeTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Node.Registry
  alias CodingAgent.Tool.NodeInvoke

  @tool %{name: "echo", description: "Echo the text", parameters: %{"type" => "object"}}
  @phone %{name: "Phone", kind: :device, tools: [@tool]}

  setup do
    %{registry: start_supervised!({Registry, name: nil})}
  end

  defp invoke(id, tool, extra \\ %{}) do
    Map.merge(%{"action" => "invoke", "node_id" => id, "tool" => tool}, extra)
  end

  test "lists connected nodes and invokes advertised tools", %{registry: reg} do
    list = %{"action" => "list"}
    assert NodeInvoke.run(list, "/", registry: reg) == {:ok, "no connected nodes"}

    pid =
      spawn(fn ->
        receive do
          {:helyx_node_invoke, ref, from, "echo", %{"text" => text}} ->
            send(from, {:helyx_node_result, ref, {:ok, "echo: " <> text}})
        end
      end)

    :ok = Registry.register(reg, "phone", @phone, pid)
    :ok = Registry.register(reg, "box", %{name: "Box", kind: :server, tools: []})

    assert {:ok, text} = NodeInvoke.run(list, "/", registry: reg)

    assert text ==
             "box (server, Box):\n  (no tools)\nphone (device, Phone):\n  - echo: Echo the text"

    args = invoke("phone", "echo", %{"arguments" => %{"text" => "hi"}})
    assert NodeInvoke.run(args, "/", registry: reg) == {:ok, "echo: hi"}
  end

  test "returns clean errors for invoke and invalid actions", %{registry: reg} do
    crasher = spawn(fn -> receive do: ({:helyx_node_invoke, _, _, _, _} -> exit(:boom)) end)
    :ok = Registry.register(reg, "phone", @phone)
    :ok = Registry.register(reg, "drop", @phone, crasher)

    opts = [registry: reg]
    timeout = [registry: reg, timeout_ms: 20]
    missing = [registry: :no_such_registry]

    for {label, args, run_opts, msg} <- [
          {"unknown node", invoke("tablet", "echo"), opts, "unknown node"},
          {"unknown tool", invoke("phone", "x"), opts, "the node does not advertise this tool"},
          {"timeout", invoke("phone", "echo"), timeout, "the node did not answer in time"},
          {"disconnect", invoke("drop", "echo"), opts, "the node disconnected"},
          {"not running", invoke("phone", "echo"), missing, "the node registry is not running"},
          {"missing args", %{"action" => "invoke"}, opts, "invoke needs node_id and tool"}
        ] do
      assert NodeInvoke.run(args, "/", run_opts) == {:error, "node_invoke: " <> msg}, label
    end

    assert {:error, "node_invoke: " <> _} = NodeInvoke.run(%{"action" => "drop"}, "/", opts)
  end
end
