defmodule CodingAgent.Tool.DeviceToolsTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Node.Registry
  alias CodingAgent.Tool.{DeviceList, DeviceOpen, DeviceScreenshot}

  @shot_args %{"node_id" => "mac", "device_id" => "iphone-16"}

  setup do
    %{registry: start_supervised!({Registry, name: nil})}
  end

  defp tool(name), do: %{name: name, description: name, parameters: %{"type" => "object"}}

  defp register(reg, id, name, kind, tools, pid \\ self()) do
    :ok = Registry.register(reg, id, %{name: name, kind: kind, tools: tools}, pid)
  end

  defp node(reg, id, reply) do
    test = self()

    pid =
      spawn_link(fn ->
        receive do
          {:helyx_node_invoke, ref, from, tool, args} ->
            send(test, {:called, tool, args})
            send(from, {:helyx_node_result, ref, reply.(tool, args)})
        end
      end)

    register(reg, id, "Sim", :device, [tool("device_open"), tool("device_screenshot")], pid)
  end

  test "device_list filters to device nodes and reports missing registry", %{registry: reg} do
    assert DeviceList.run(%{}, "/", registry: reg) == {:ok, "no connected device nodes"}
    register(reg, "box", "Box", :server, [tool("device_open")])
    assert DeviceList.run(%{}, "/", registry: reg) == {:ok, "no connected device nodes"}

    register(reg, "mac", "Mac", :device, [tool("device_open"), tool("device_screenshot")])
    register(reg, "pixel", "Pixel", :device, [])

    assert DeviceList.run(%{}, "/", registry: reg) ==
             {:ok, "mac (Mac): tools: device_open, device_screenshot\npixel (Pixel): no tools"}

    assert DeviceList.run(%{}, "/", registry: :no_such_registry) ==
             {:error, "device_list: the node registry is not running"}
  end

  test "device_open forwards args without node_id and reports errors", %{registry: reg} do
    node(reg, "mac", fn "device_open", _args -> {:ok, "opened"} end)
    args = %{"node_id" => "mac", "device_id" => "iphone-16", "app" => "com.example"}

    assert DeviceOpen.run(args, "/", registry: reg) == {:ok, "opened"}

    assert_received {:called, "device_open",
                     %{"device_id" => "iphone-16", "app" => "com.example"} = sent}

    refute Map.has_key?(sent, "node_id")

    assert DeviceOpen.run(%{"node_id" => "x", "device_id" => "d"}, "/", registry: reg) ==
             {:error, "device_open: unknown node"}

    node(reg, "mac", fn _tool, _args -> {:error, "no such device"} end)

    assert DeviceOpen.run(%{"node_id" => "mac", "device_id" => "d"}, "/", registry: reg) ==
             {:error, "device_open: no such device"}

    for bad <- [%{"node_id" => "mac"}, %{"node_id" => "mac", "device_id" => 1}] do
      assert {:error, "device_open: " <> _} = DeviceOpen.run(bad, "/", registry: reg)
    end
  end

  test "device_screenshot builds media blocks and handles text/errors", %{registry: reg} do
    assert DeviceScreenshot.run(@shot_args, "/", registry: reg) ==
             {:error, "device_screenshot: unknown node"}

    assert {:error, "device_screenshot: " <> _} =
             DeviceScreenshot.run(%{"node_id" => "mac"}, "/", registry: reg)

    reply = ~s({"path": "/tmp/shot.png", "width": 1179, "height": 2556, "alt": "Home screen"})
    node(reg, "mac", fn "device_screenshot", _args -> {:ok, reply} end)

    assert {:ok, text, [block]} = DeviceScreenshot.run(@shot_args, "/", registry: reg)
    assert text == "[media: Home screen] /tmp/shot.png"
    assert {:ok, ^block} = Helyx.UIBlock.check(block)
    assert {block["kind"], block["text"], block["mime"]} == {"media", text, "image/png"}
    assert {block["path"], block["alt"]} == {"/tmp/shot.png", "Home screen"}
    assert {block["width"], block["height"]} == {1179, 2556}
    assert_received {:called, "device_screenshot", %{"device_id" => "iphone-16"}}

    url_reply = ~s({"url": "https://x.test/s.jpg", "mime": "image/jpeg", "width": "wide"})
    node(reg, "mac", fn _tool, _args -> {:ok, url_reply} end)
    assert {:ok, _text, [block]} = DeviceScreenshot.run(@shot_args, "/", registry: reg)
    assert {:ok, ^block} = Helyx.UIBlock.check(block)
    assert %{"mime" => "image/jpeg", "url" => "https://x.test/s.jpg"} = block
    refute Map.has_key?(block, "width")

    for plain <- ["saved somewhere", ~s({"ok": true})] do
      node(reg, "mac", fn _tool, _args -> {:ok, plain} end)
      assert DeviceScreenshot.run(@shot_args, "/", registry: reg) == {:ok, plain}, plain
    end

    pid = spawn(fn -> receive do: ({:helyx_node_invoke, _, _, _, _} -> exit(:boom)) end)
    register(reg, "mac", "Sim", :device, [tool("device_screenshot")], pid)

    assert DeviceScreenshot.run(@shot_args, "/", registry: reg) ==
             {:error, "device_screenshot: the node disconnected"}
  end
end
