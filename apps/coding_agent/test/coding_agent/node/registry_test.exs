defmodule CodingAgent.Node.RegistryTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Node.Registry

  @tool %{name: "echo", description: "Echo the text", parameters: %{"type" => "object"}}
  @info %{name: "Phone", kind: :device, tools: [@tool]}

  setup do
    registry = start_supervised!({Registry, name: nil})
    %{registry: registry}
  end

  defp handler(fun) do
    spawn(fn ->
      receive do
        {:helyx_node_invoke, ref, from, tool, args} -> fun.(ref, from, tool, args)
      end
    end)
  end

  defp wait_until(fun) do
    unless fun.() do
      Process.sleep(5)
      wait_until(fun)
    end
  end

  test "registers, lists, fetches, and unregisters", %{registry: registry} do
    assert :ok = Registry.register(registry, "phone", @info)
    assert :ok = Registry.register(registry, "box-1", %{@info | name: "Box", kind: :server})

    assert [%{id: "box-1", kind: :server}, %{id: "phone", name: "Phone", tools: [@tool]}] =
             Registry.list(registry)

    assert {:ok, %{id: "phone", connected_at: %DateTime{}}} = Registry.fetch(registry, "phone")

    assert :ok = Registry.unregister(registry, "phone")
    assert :error = Registry.fetch(registry, "phone")
    assert [%{id: "box-1"}] = Registry.list(registry)
  end

  test "rejects invalid ids and info", %{registry: registry} do
    assert {:error, :invalid_node_id} = Registry.register(registry, "bad id", @info)

    assert {:error, :invalid_node_id} =
             Registry.register(registry, String.duplicate("a", 65), @info)

    assert {:error, :invalid_info} =
             Registry.register(registry, "x", %{name: "X", kind: :other, tools: []})

    assert {:error, :invalid_tools} =
             Registry.register(registry, "x", %{@info | tools: [%{name: "t"}]})
  end

  test "removes a node when its handler exits", %{registry: registry} do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    :ok = Registry.register(registry, "phone", @info, pid)
    send(pid, :stop)
    wait_until(fn -> Registry.fetch(registry, "phone") == :error end)
  end

  test "re-registering replaces the entry and its monitor", %{registry: registry} do
    old = spawn(fn -> receive do: (:stop -> :ok) end)
    :ok = Registry.register(registry, "phone", @info, old)
    :ok = Registry.register(registry, "phone", %{@info | name: "New"})

    send(old, :stop)
    ref = Process.monitor(old)
    assert_receive {:DOWN, ^ref, :process, _, _}

    assert {:ok, %{name: "New"}} = Registry.fetch(registry, "phone")
  end

  test "invokes a tool on a node", %{registry: registry} do
    pid =
      handler(fn ref, from, "echo", %{"text" => text} ->
        send(from, {:helyx_node_result, ref, {:ok, text}})
      end)

    :ok = Registry.register(registry, "phone", @info, pid)

    assert {:ok, "hi"} = Registry.invoke(registry, "phone", "echo", %{"text" => "hi"})
  end

  test "returns errors for unknown nodes and tools", %{registry: registry} do
    :ok = Registry.register(registry, "phone", @info)
    assert {:error, :unknown_node} = Registry.invoke(registry, "tablet", "echo", %{})
    assert {:error, :unknown_tool} = Registry.invoke(registry, "phone", "nope", %{})
  end

  test "returns :node_disconnected when the handler crashes", %{registry: registry} do
    pid = handler(fn _ref, _from, _tool, _args -> exit(:boom) end)
    :ok = Registry.register(registry, "phone", @info, pid)

    assert {:error, :node_disconnected} =
             Registry.invoke(registry, "phone", "echo", %{}, timeout_ms: 5_000)
  end

  test "returns :timeout when the handler does not answer", %{registry: registry} do
    pid = handler(fn _ref, _from, _tool, _args -> Process.sleep(:infinity) end)
    :ok = Registry.register(registry, "phone", @info, pid)

    assert {:error, :timeout} = Registry.invoke(registry, "phone", "echo", %{}, timeout_ms: 20)
  end

  test "returns :not_running without a registry" do
    assert {:error, :not_running} = Registry.invoke(:no_such_registry, "phone", "echo", %{})
  end
end
