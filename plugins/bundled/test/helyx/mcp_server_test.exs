defmodule Helyx.MCPServerTest do
  # The `/mcp` endpoint of the loopback listener (docs/features/harness-modes.md).
  # The test process holds the grant, so it stands in for the provider process.
  use ExUnit.Case, async: true

  alias Helyx.MCPServer
  alias Helyx.Transport.WebSocket

  @tools [
    %{name: "read", description: "Reads a file.", parameters: %{"type" => "object"}}
  ]

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]})
    transport = start_supervised!({WebSocket, core: core, port: 0})
    %{core: core, port: WebSocket.port(transport)}
  end

  defp post(url, token, body) do
    headers = if token, do: [authorization: "Bearer " <> token], else: []
    Req.post!(url, json: body, headers: headers, retry: false, receive_timeout: 5_000)
  end

  defp rpc(url, token, method, params \\ %{}),
    do: post(url, token, %{jsonrpc: "2.0", id: 1, method: method, params: params})

  test "a grant gives the URL of the listener and a token", %{core: core, port: port} do
    assert {:ok, url, token} = MCPServer.grant(core, @tools)
    assert url == "http://127.0.0.1:#{port}/mcp"
    assert byte_size(token) >= 43
    assert MCPServer.grant(:no_such_core, @tools) == :none
  end

  test "no token or another token gets 401", %{core: core} do
    {:ok, url, token} = MCPServer.grant(core, @tools)

    assert rpc(url, nil, "tools/list").status == 401
    assert rpc(url, token <> "x", "tools/list").status == 401
    assert rpc(url, token, "tools/list").status == 200
  end

  test "initialize, tools/list, and a notification", %{core: core} do
    {:ok, url, token} = MCPServer.grant(core, @tools)

    assert %{
             "result" => %{
               "protocolVersion" => "2025-03-26",
               "serverInfo" => %{"name" => "helyx"}
             }
           } =
             rpc(url, token, "initialize", %{protocolVersion: "2025-03-26"}).body

    assert %{"result" => %{"tools" => [tool]}} = rpc(url, token, "tools/list").body

    assert tool == %{
             "name" => "read",
             "description" => "Reads a file.",
             "inputSchema" => %{"type" => "object"}
           }

    assert post(url, token, %{jsonrpc: "2.0", method: "notifications/initialized"}).status == 202
    assert %{"error" => %{"code" => -32_601}} = rpc(url, token, "resources/list").body
  end

  test "tools/call goes to the provider process and answers with its result", %{core: core} do
    {:ok, url, token} = MCPServer.grant(core, @tools)

    task =
      Task.async(fn ->
        rpc(url, token, "tools/call", %{name: "read", arguments: %{path: "a"}}).body
      end)

    assert_receive {:mcp_call, caller, ref, "read", %{"path" => "a"} = arguments}

    {[{:event, "t1", {:tool_request, call_id, "read", ^arguments}}], calls} =
      MCPServer.request(%{}, "t1", {:mcp_call, caller, ref, "read", arguments})

    assert MCPServer.result(calls, call_id, {:error, "no such file"}) == %{}

    assert %{
             "result" => %{
               "content" => [%{"type" => "text", "text" => "no such file"}],
               "isError" => true
             }
           } =
             Task.await(task)

    assert %{"error" => %{"code" => -32_602}} =
             rpc(url, token, "tools/call", %{name: "write", arguments: %{}}).body
  end

  test "a call with no running turn gets an error result", %{core: core} do
    {:ok, url, token} = MCPServer.grant(core, @tools)
    task = Task.async(fn -> rpc(url, token, "tools/call", %{name: "read"}).body end)

    assert_receive {:mcp_call, _caller, _ref, "read", %{}} = call
    assert {[], %{}} = MCPServer.request(%{}, nil, call)
    assert %{"result" => %{"isError" => true}} = Task.await(task)
  end

  test "the grant ends with the process that holds it", %{core: core} do
    parent = self()

    holder =
      spawn(fn ->
        send(parent, MCPServer.grant(core, @tools))
        receive do: (:stop -> :ok)
      end)

    assert_receive {:ok, url, token}
    assert rpc(url, token, "ping").status == 200

    ref = Process.monitor(holder)
    send(holder, :stop)
    assert_receive {:DOWN, ^ref, :process, _, _}
    # The server drops the grant when it takes the DOWN of the holder.
    assert Enum.any?(1..100, fn _ ->
             rpc(url, token, "ping").status == 401 or (Process.sleep(10) && false)
           end)
  end

  test "only POST is served", %{core: core} do
    {:ok, url, _token} = MCPServer.grant(core, @tools)
    assert Req.get!(url, retry: false).status == 405
  end
end
