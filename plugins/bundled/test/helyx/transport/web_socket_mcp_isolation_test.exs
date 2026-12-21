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
  test "killing MCPServer restarts only MCPServer, preserves live WebSockets and pre-crash grants, and re-monitors grantees",
       %{core: core, transport: transport, port: port} do
    socket = Client.open(port)
    assert %{"ok" => true} = Client.request(socket, "1", "sessions.live", %{})

    # Verify shutdown order: `:transport` (containing Drain) is started after `MCPServer`
    # so `Supervisor.which_children/1` lists `:transport` first and stops Drain before MCPServer.
    assert [{:transport, inner, :supervisor, _}, {MCPServer, old_mcp, :worker, _}] =
             Supervisor.which_children(transport)

    mcp_name = MCPServer.name(core)
    assert Process.whereis(mcp_name) == old_mcp

    # Create a grant owned by a separate live holder process BEFORE killing MCPServer.
    parent = self()

    holder =
      spawn(fn ->
        send(parent, {:grant, MCPServer.grant(core, @tools)})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:grant, {:ok, pre_url, pre_token}}
    assert pre_url == "http://127.0.0.1:#{port}/mcp"
    assert rpc(pre_url, pre_token, "ping").status == 200

    Process.exit(old_mcp, :kill)

    Events.wait_until(fn ->
      pid = Process.whereis(mcp_name)
      is_pid(pid) and pid != old_mcp and Process.alive?(pid)
    end)

    # Transport supervisor, inner supervisor, and existing WebSocket stay intact.
    assert Process.alive?(transport)
    assert Process.alive?(inner)
    assert %{"ok" => true} = Client.request(socket, "2", "sessions.live", %{})

    # The exact same pre-crash bearer token still works after MCPServer restarts.
    assert rpc(pre_url, pre_token, "ping").status == 200

    # And the restarted MCPServer re-monitored the holder, so exiting the holder revokes
    # the grant (both HTTP 401 and ETS entry cleanup).
    pre_hash = :crypto.hash(:sha256, pre_token)
    ref = Process.monitor(holder)
    send(holder, :stop)
    assert_receive {:DOWN, ^ref, :process, ^holder, _}

    Events.wait_until(fn -> :ets.lookup(mcp_name, pre_hash) == [] end)
    assert rpc(pre_url, pre_token, "ping").status == 401

    # Restarted MCPServer also serves new grants with the preserved port-0 URL.
    assert {:ok, new_url, new_token} = MCPServer.grant(core, @tools)
    assert new_url == pre_url
    assert rpc(new_url, new_token, "ping").status == 200
  end

  @tag capture_log: true
  test "/mcp enforces its concurrency cap with 503, does not starve WebSockets, and releases slots on completion and abrupt kill",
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
           try do
             {:ok,
              rpc(url, token, "tools/call", %{name: "read", arguments: %{i: i}},
                finch: [name: finch]
              )}
           rescue
             error -> {:error, error}
           end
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

    # Completing one /mcp request releases its slot immediately.
    {{first_caller, first_ref}, rest_in_flight} = Map.pop!(in_flight, 1)
    send(first_caller, {first_ref, {:ok, "done"}})

    {first_task, rest_tasks} = Map.pop!(tasks, 1)
    assert {:ok, %{status: 200}} = Task.await(first_task, 5_000)

    # The released slot becomes available once the server finishes its `after` cleanup.
    Events.wait_until(fn ->
      rpc(url, token, "ping", %{}, finch: [name: finch]).status == 200
    end)

    # Refill the 64th slot, then abruptly `:kill` its request handler process so `after`
    # never runs: the monitored WebSocket.Gate must still release the slot automatically.
    refill_task =
      Task.async(fn ->
        try do
          {:ok,
           rpc(url, token, "tools/call", %{name: "read", arguments: %{i: :killed}},
             finch: [name: finch]
           )}
        rescue
          error -> {:error, error}
        end
      end)

    assert_receive {:mcp_call, killed_caller, _killed_ref, "read", %{"i" => "killed"}}, 5_000
    assert rpc(url, token, "ping", %{}, finch: [name: finch]).status == 503

    kill_ref = Process.monitor(killed_caller)
    Process.exit(killed_caller, :kill)
    assert_receive {:DOWN, ^kill_ref, :process, ^killed_caller, :killed}, 5_000

    Events.wait_until(fn ->
      rpc(url, token, "ping", %{}, finch: [name: finch]).status == 200
    end)

    assert {:error, _} = Task.await(refill_task, 5_000)

    # Drain remaining in-flight calls cleanly.
    for {_i, {caller, ref}} <- rest_in_flight, do: send(caller, {ref, {:ok, "done"}})

    for {_i, task} <- rest_tasks do
      assert {:ok, %{status: 200}} = Task.await(task, 5_000)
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

  test "concurrent transports keep ETS grants and MCPServer owned by the same supervisor" do
    core = :"ws_mcp_concurrent_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})

    [t1, t2] =
      1..2
      |> Enum.map(fn _ ->
        Task.async(fn ->
          {:ok, pid} = WebSocket.start_link(core: core, port: 0)
          Process.unlink(pid)
          pid
        end)
      end)
      |> Task.await_many(5_000)

    on_exit(fn ->
      for pid <- [t1, t2], Process.alive?(pid), do: Supervisor.stop(pid)
    end)

    {primary, secondary} =
      if List.keymember?(Supervisor.which_children(t1), MCPServer, 0) do
        {t1, t2}
      else
        {t2, t1}
      end

    assert List.keymember?(Supervisor.which_children(primary), MCPServer, 0)
    refute List.keymember?(Supervisor.which_children(secondary), MCPServer, 0)
    assert :ets.info(MCPServer.name(core), :owner) == primary

    assert {:ok, url, token} = MCPServer.grant(core, @tools)
    assert rpc(url, token, "ping").status == 200

    # Stopping the secondary transport leaves the primary's ETS table, MCPServer,
    # existing grants, and future grants intact.
    :ok = Supervisor.stop(secondary)

    assert :ets.info(MCPServer.name(core), :owner) == primary
    assert rpc(url, token, "ping").status == 200
    assert {:ok, ^url, token2} = MCPServer.grant(core, @tools)
    assert rpc(url, token2, "ping").status == 200
  end
end
