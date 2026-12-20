defmodule Helyx.Transport.WebSocketMCPIsolationTest do
  use ExUnit.Case, async: true

  alias Helyx.MCPServer
  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @tools [
    %{name: "read", description: "Reads a file.", parameters: %{"type" => "object"}}
  ]

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
    transport = start_supervised!({WebSocket, core: core, port: 0})
    %{core: core, transport: transport, port: WebSocket.port(transport)}
  end

  defp post(url, token, body, opts) do
    headers = if token, do: [authorization: "Bearer " <> token], else: []

    Req.post!(
      url,
      Keyword.merge([json: body, headers: headers, retry: false, receive_timeout: 5_000], opts)
    )
  end

  defp rpc(url, token, method, params \\ %{}, opts \\ []),
    do: post(url, token, %{jsonrpc: "2.0", id: 1, method: method, params: params}, opts)

  @tag capture_log: true
  test "killing MCPServer restarts only MCPServer while open WebSocket connections stay alive",
       %{core: core, transport: transport, port: port} do
    socket = Client.open(port)
    assert %{"ok" => true} = Client.request(socket, "1", "sessions.live", %{})

    {:transport, inner, :supervisor, _} =
      List.keyfind(Supervisor.which_children(transport), :transport, 0)

    mcp_name = MCPServer.name(core)
    old_mcp = Process.whereis(mcp_name)
    assert is_pid(old_mcp)

    Process.exit(old_mcp, :kill)

    Events.wait_until(fn ->
      pid = Process.whereis(mcp_name)
      is_pid(pid) and pid != old_mcp and Process.alive?(pid)
    end)

    # Transport supervisor, inner supervisor, and existing WebSocket stay intact.
    assert Process.alive?(transport)
    assert Process.alive?(inner)
    assert %{"ok" => true} = Client.request(socket, "2", "sessions.live", %{})

    # Restarted MCPServer serves new grants and /mcp requests seamlessly.
    assert {:ok, url, token} = MCPServer.grant(core, @tools)
    assert rpc(url, token, "ping").status == 200
  end

  test "/mcp enforces its concurrency cap with 503, does not starve WebSockets, and releases slots",
       %{core: core, port: port} do
    max_mcp = WebSocket.max_mcp_requests()
    finch = :"mcp_pool_#{System.unique_integer([:positive])}"
    start_supervised!({Finch, name: finch, pools: %{:default => [size: max_mcp + 4]}})
    assert {:ok, url, token} = MCPServer.grant(core, @tools)

    # Fill all 64 /mcp slots deterministically with in-flight tools/call requests.
    tasks =
      Map.new(1..max_mcp, fn i ->
        {i,
         Task.async(fn ->
           rpc(url, token, "tools/call", %{name: "read", arguments: %{i: i}},
             finch: [name: finch]
           )
         end)}
      end)

    in_flight =
      Map.new(1..max_mcp, fn _ ->
        assert_receive {:mcp_call, caller, ref, "read", %{"i" => i}}, 5_000
        {i, {caller, ref}}
      end)

    # The 65th concurrent /mcp request is rejected immediately with HTTP 503.
    assert rpc(url, token, "ping", %{}, finch: [name: finch]).status == 503

    # WebSocket clients can still connect and run requests while /mcp is saturated.
    socket = Client.open(port)
    assert %{"ok" => true} = Client.request(socket, "1", "sessions.live", %{})
    :gen_tcp.close(socket)

    # Completing one /mcp request releases its slot in `after`.
    {{first_caller, first_ref}, rest_in_flight} = Map.pop!(in_flight, 1)
    send(first_caller, {first_ref, {:ok, "done"}})

    {first_task, rest_tasks} = Map.pop!(tasks, 1)
    assert Task.await(first_task, 5_000).status == 200

    # The released slot is now available for a new /mcp request.
    assert rpc(url, token, "ping", %{}, finch: [name: finch]).status == 200

    # Drain remaining in-flight calls cleanly.
    for {_i, {caller, ref}} <- rest_in_flight, do: send(caller, {ref, {:ok, "done"}})

    for {_i, task} <- rest_tasks do
      assert Task.await(task, 5_000).status == 200
    end
  end

  test "saturating all WebSocket connection slots does not starve /mcp",
       %{core: core, port: port} do
    assert {:ok, url, token} = MCPServer.grant(core, @tools)

    sockets = for _ <- 1..WebSocket.max_connections(), do: elem(Client.upgrade(port), 1)

    try do
      assert rpc(url, token, "ping").status == 200
    after
      Enum.each(sockets, &:gen_tcp.close/1)
    end
  end
end
