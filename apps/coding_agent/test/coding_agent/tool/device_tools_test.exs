defmodule CodingAgent.Tool.DeviceToolsTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Node.Registry
  alias CodingAgent.Tool.{DeviceList, DeviceOpen, DeviceScreenshot}

  @open %{name: "device_open", description: "Open a device", parameters: %{"type" => "object"}}
  @shot %{
    name: "device_screenshot",
    description: "Screenshot a device",
    parameters: %{"type" => "object"}
  }

  setup do
    %{registry: start_supervised!({Registry, name: nil})}
  end

  # A node process that answers one call with `reply.(tool, args)`.
  defp node(registry, id, reply) do
    test = self()

    pid =
      spawn_link(fn ->
        receive do
          {:helyx_node_invoke, ref, from, tool, args} ->
            send(test, {:called, tool, args})
            send(from, {:helyx_node_result, ref, reply.(tool, args)})
        end
      end)

    :ok =
      Registry.register(registry, id, %{name: "Sim", kind: :device, tools: [@open, @shot]}, pid)
  end

  describe "device_list" do
    test "reports no device nodes", %{registry: registry} do
      assert {:ok, "no connected device nodes"} = DeviceList.run(%{}, "/", registry: registry)

      :ok = Registry.register(registry, "box", %{name: "Box", kind: :server, tools: [@open]})
      assert {:ok, "no connected device nodes"} = DeviceList.run(%{}, "/", registry: registry)
    end

    test "lists only device nodes", %{registry: registry} do
      :ok = Registry.register(registry, "box", %{name: "Box", kind: :server, tools: [@open]})

      :ok =
        Registry.register(registry, "mac", %{name: "Mac", kind: :device, tools: [@open, @shot]})

      :ok = Registry.register(registry, "pixel", %{name: "Pixel", kind: :device, tools: []})

      assert {:ok, text} = DeviceList.run(%{}, "/", registry: registry)

      assert text ==
               "mac (Mac): tools: device_open, device_screenshot\npixel (Pixel): no tools"
    end

    test "reports a missing registry" do
      assert {:error, "device_list: the node registry is not running"} =
               DeviceList.run(%{}, "/", registry: :no_such_registry)
    end
  end

  describe "device_open" do
    test "calls device_open on the node", %{registry: registry} do
      node(registry, "mac", fn "device_open", _args -> {:ok, "opened"} end)
      args = %{"node_id" => "mac", "device_id" => "iphone-16", "app" => "com.example"}

      assert {:ok, "opened"} = DeviceOpen.run(args, "/", registry: registry)

      assert_received {:called, "device_open",
                       %{"device_id" => "iphone-16", "app" => "com.example"} = sent}

      refute Map.has_key?(sent, "node_id")
    end

    test "reports an unknown node and a node error", %{registry: registry} do
      assert {:error, "device_open: unknown node"} =
               DeviceOpen.run(%{"node_id" => "x", "device_id" => "d"}, "/", registry: registry)

      node(registry, "mac", fn _tool, _args -> {:error, "no such device"} end)

      assert {:error, "device_open: no such device"} =
               DeviceOpen.run(%{"node_id" => "mac", "device_id" => "d"}, "/", registry: registry)
    end

    test "rejects bad arguments", %{registry: registry} do
      assert {:error, "device_open: " <> _} =
               DeviceOpen.run(%{"node_id" => "mac"}, "/", registry: registry)

      assert {:error, "device_open: " <> _} =
               DeviceOpen.run(%{"node_id" => "mac", "device_id" => 1}, "/", registry: registry)
    end
  end

  describe "device_screenshot" do
    @args %{"node_id" => "mac", "device_id" => "iphone-16"}

    test "returns a media block for a path", %{registry: registry} do
      reply = ~s({"path": "/tmp/shot.png", "width": 1179, "height": 2556, "alt": "Home screen"})
      node(registry, "mac", fn "device_screenshot", _args -> {:ok, reply} end)

      assert {:ok, text, [block]} = DeviceScreenshot.run(@args, "/", registry: registry)
      assert text == "[media: Home screen] /tmp/shot.png"
      assert {:ok, ^block} = Helyx.UIBlock.check(block)

      assert block == %{
               "kind" => "media",
               "text" => text,
               "mime" => "image/png",
               "path" => "/tmp/shot.png",
               "alt" => "Home screen",
               "width" => 1179,
               "height" => 2556
             }

      assert_received {:called, "device_screenshot", %{"device_id" => "iphone-16"}}
    end

    test "returns a media block for a url and drops ill-typed fields", %{registry: registry} do
      reply = ~s({"url": "https://x.test/s.jpg", "mime": "image/jpeg", "width": "wide"})
      node(registry, "mac", fn _tool, _args -> {:ok, reply} end)

      assert {:ok, _text, [block]} = DeviceScreenshot.run(@args, "/", registry: registry)
      assert {:ok, ^block} = Helyx.UIBlock.check(block)
      assert %{"mime" => "image/jpeg", "url" => "https://x.test/s.jpg"} = block
      refute Map.has_key?(block, "width")
    end

    test "returns plain text for other answers", %{registry: registry} do
      node(registry, "mac", fn _tool, _args -> {:ok, "saved somewhere"} end)
      assert {:ok, "saved somewhere"} = DeviceScreenshot.run(@args, "/", registry: registry)

      node(registry, "mac", fn _tool, _args -> {:ok, ~s({"ok": true})} end)
      assert {:ok, ~s({"ok": true})} = DeviceScreenshot.run(@args, "/", registry: registry)
    end

    test "reports errors", %{registry: registry} do
      assert {:error, "device_screenshot: unknown node"} =
               DeviceScreenshot.run(@args, "/", registry: registry)

      assert {:error, "device_screenshot: " <> _} =
               DeviceScreenshot.run(%{"node_id" => "mac"}, "/", registry: registry)

      node(registry, "mac", fn _tool, _args -> {:ok, "never"} end)
      :ok = Registry.unregister(registry, "mac")

      :ok =
        Registry.register(
          registry,
          "mac",
          %{name: "Sim", kind: :device, tools: [@shot]},
          spawn(fn -> :ok end)
        )

      assert {:error, "device_screenshot: " <> _} =
               DeviceScreenshot.run(@args, "/", registry: registry, timeout_ms: 50)
    end
  end
end
