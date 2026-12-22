defmodule CodingAgent.Node.RegistryTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Node.Registry

  @tool %{name: "echo", description: "Echo the text", parameters: %{"type" => "object"}}
  @info %{name: "Phone", kind: :device, tools: [@tool]}

  setup do
    %{registry: start_supervised!({Registry, name: nil})}
  end

  defp handler(fun) do
    pid = spawn(fn -> loop(fun) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp loop(fun) do
    receive do
      {:helyx_node_invoke, ref, from, tool, args} ->
        fun.(ref, from, tool, args)
        loop(fun)
    end
  end

  defp wait_until(fun) do
    unless fun.() do
      Process.sleep(5)
      wait_until(fun)
    end
  end

  test "registers, lists, fetches, unregisters, and rejects invalid input", %{registry: reg} do
    assert :ok = Registry.register(reg, "phone", @info)
    assert :ok = Registry.register(reg, "box-1", %{@info | name: "Box", kind: :server})

    assert [%{id: "box-1", kind: :server}, %{id: "phone", name: "Phone", tools: [@tool]}] =
             Registry.list(reg)

    assert {:ok, %{id: "phone", connected_at: %DateTime{}}} = Registry.fetch(reg, "phone")
    assert :ok = Registry.unregister(reg, "phone")
    assert Registry.fetch(reg, "phone") == :error
    assert [%{id: "box-1"}] = Registry.list(reg)

    long_id = String.duplicate("a", 65)

    for {label, id, info, expected} <- [
          {"space in id", "bad id", @info, {:error, :invalid_node_id}},
          {"overlong id", long_id, @info, {:error, :invalid_node_id}},
          {"bad kind", "x", %{name: "X", kind: :other, tools: []}, {:error, :invalid_info}},
          {"bad tool", "x", %{@info | tools: [%{name: "t"}]}, {:error, :invalid_tools}}
        ] do
      assert Registry.register(reg, id, info) == expected, label
    end
  end

  test "monitors handlers on exit and demonitors on re-register", %{registry: reg} do
    stopper = fn -> spawn(fn -> receive do: (:stop -> :ok) end) end

    pid = stopper.()
    :ok = Registry.register(reg, "phone", @info, pid)
    send(pid, :stop)
    wait_until(fn -> Registry.fetch(reg, "phone") == :error end)

    old = stopper.()
    :ok = Registry.register(reg, "phone", @info, old)
    :ok = Registry.register(reg, "phone", %{@info | name: "New"})
    ref = Process.monitor(old)
    send(old, :stop)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert {:ok, %{name: "New"}} = Registry.fetch(reg, "phone")
  end

  test "invokes tools and reports errors", %{registry: reg} do
    echo =
      handler(fn ref, from, "echo", %{"text" => text} ->
        send(from, {:helyx_node_result, ref, {:ok, text}})
      end)

    :ok = Registry.register(reg, "phone", @info, echo)
    :ok = Registry.register(reg, "crash", @info, handler(fn _, _, _, _ -> exit(:boom) end))
    slow = handler(fn _, _, _, _ -> Process.sleep(:infinity) end)
    :ok = Registry.register(reg, "slow", @info, slow)

    for {label, target, id, tool, opts, expected} <- [
          {"ok", reg, "phone", "echo", [], {:ok, "hi"}},
          {"unknown node", reg, "tablet", "echo", [], {:error, :unknown_node}},
          {"unknown tool", reg, "phone", "nope", [], {:error, :unknown_tool}},
          {"disconnect", reg, "crash", "echo", [], {:error, :node_disconnected}},
          {"timeout", reg, "slow", "echo", [timeout_ms: 20], {:error, :timeout}},
          {"not running", :no_such_registry, "phone", "echo", [], {:error, :not_running}}
        ] do
      assert Registry.invoke(target, id, tool, %{"text" => "hi"}, opts) == expected, label
    end
  end
end
