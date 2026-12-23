defmodule Helyx.Transport.WebSocketMCPIsolationTest do
  use ExUnit.Case, async: true

  alias Helyx.MCPServer
  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @tools [%{name: "read", description: "Reads a file.", parameters: %{"type" => "object"}}]

  defp rpc(url, token, method, params \\ %{}, opts \\ []) do
    defaults = [
      json: %{jsonrpc: "2.0", id: 1, method: method, params: params},
      headers: [authorization: "Bearer " <> token],
      retry: false,
      receive_timeout: 5_000
    ]

    Req.post!(url, Keyword.merge(defaults, opts))
  end

  defp async_tool_call(url, token, i, finch) do
    Task.async(fn ->
      try do
        {:ok,
         rpc(url, token, "tools/call", %{name: "read", arguments: %{i: i}}, finch: [name: finch])}
      rescue
        error -> {:error, error}
      end
    end)
  end

  describe "single transport" do
    setup do
      core = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: core, plugins: [Fake]})
      transport = start_supervised!({WebSocket, core: core, port: 0})
      %{core: core, transport: transport, port: WebSocket.port(transport)}
    end

    @tag capture_log: true
    test "MCPServer crash restarts only it, keeps live WS/grants, and re-monitors grantees", %{
      core: core,
      transport: transport,
      port: port
    } do
      socket = Client.open(port)
      on_exit(fn -> :gen_tcp.close(socket) end)
      assert %{"ok" => true} = Client.request(socket, "1", "sessions.live", %{})

      # :transport must precede MCPServer in which_children/1 so Drain stops before MCPServer.
      assert [{:transport, inner, :supervisor, _}, {MCPServer, old_mcp, :worker, _}] =
               Supervisor.which_children(transport)

      mcp_name = MCPServer.name(core)
      assert Process.whereis(mcp_name) == old_mcp

      parent = self()

      holder =
        spawn(fn ->
          send(parent, {:grant, MCPServer.grant(core, @tools)})
          receive do: (:stop -> :ok)
        end)

      on_exit(fn -> send(holder, :stop) end)

      assert_receive {:grant, {:ok, pre_url, pre_token}}
      assert pre_url == "http://127.0.0.1:#{port}/mcp"
      assert rpc(pre_url, pre_token, "ping").status == 200

      Process.exit(old_mcp, :kill)

      Events.wait_until(fn ->
        pid = Process.whereis(mcp_name)
        is_pid(pid) and pid != old_mcp and Process.alive?(pid)
      end)

      # Transport supervisor, inner supervisor, live WS, and pre-crash token survive restart.
      assert Process.alive?(transport)
      assert Process.alive?(inner)
      assert %{"ok" => true} = Client.request(socket, "2", "sessions.live", %{})
      assert rpc(pre_url, pre_token, "ping").status == 200

      # Restarted MCPServer re-monitored the holder, so stopping it revokes grant & ETS entry.
      pre_hash = :crypto.hash(:sha256, pre_token)
      ref = Process.monitor(holder)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, ^holder, _}
      Events.wait_until(fn -> :ets.lookup(mcp_name, pre_hash) == [] end)
      assert rpc(pre_url, pre_token, "ping").status == 401

      assert {:ok, ^pre_url, new_token} = MCPServer.grant(core, @tools)
      assert rpc(pre_url, new_token, "ping").status == 200
    end

    @tag capture_log: true
    test "/mcp caps concurrency with 503, isolates WS, and frees slots on finish or kill", %{
      core: core,
      port: port
    } do
      max_mcp = WebSocket.max_mcp_requests()
      finch = :"mcp_pool_#{System.unique_integer([:positive])}"
      start_supervised!({Finch, name: finch, pools: %{:default => [size: max_mcp + 4]}})
      assert {:ok, url, token} = MCPServer.grant(core, @tools)
      ping_status = fn -> rpc(url, token, "ping", %{}, finch: [name: finch]).status end

      tasks = Map.new(1..max_mcp, &{&1, async_tool_call(url, token, &1, finch)})

      in_flight =
        Map.new(1..max_mcp, fn _ ->
          assert_receive {:mcp_call, caller, ref, "read", %{"i" => i}}, 5_000
          {i, {caller, ref}}
        end)

      assert ping_status.() == 503

      # WS clients still connect and execute requests while /mcp is saturated.
      socket = Client.open(port)
      assert %{"ok" => true} = Client.request(socket, "1", "sessions.live", %{})
      :gen_tcp.close(socket)

      # Completing one /mcp request frees its slot once the handler's after block runs.
      {{first_caller, first_ref}, rest_in_flight} = Map.pop!(in_flight, 1)
      send(first_caller, {first_ref, {:ok, "done"}})
      {first_task, rest_tasks} = Map.pop!(tasks, 1)
      assert {:ok, %{status: 200}} = Task.await(first_task, 5_000)
      Events.wait_until(fn -> ping_status.() == 200 end)

      # Abruptly killing the handler skips `after`; Gate monitor must still release the slot.
      refill_task = async_tool_call(url, token, :killed, finch)
      assert_receive {:mcp_call, killed_caller, _ref, "read", %{"i" => "killed"}}, 5_000
      assert ping_status.() == 503

      kill_ref = Process.monitor(killed_caller)
      Process.exit(killed_caller, :kill)
      assert_receive {:DOWN, ^kill_ref, :process, ^killed_caller, :killed}, 5_000
      Events.wait_until(fn -> ping_status.() == 200 end)
      assert {:error, _} = Task.await(refill_task, 5_000)

      for {_i, {caller, ref}} <- rest_in_flight, do: send(caller, {ref, {:ok, "done"}})
      for {_i, task} <- rest_tasks, do: assert({:ok, %{status: 200}} = Task.await(task, 5_000))
    end

    test "saturating all WS connection slots does not starve /mcp", %{core: core, port: port} do
      assert {:ok, url, token} = MCPServer.grant(core, @tools)
      sockets = for _ <- 1..WebSocket.max_connections(), do: elem(Client.upgrade(port), 1)

      try do
        assert rpc(url, token, "ping").status == 200
      after
        Enum.each(sockets, &:gen_tcp.close/1)
      end
    end
  end

  test "concurrent transports keep ETS grants and MCPServer owned by the same supervisor" do
    core = :"ws_mcp_concurrent_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})

    start_ws = fn ->
      {:ok, pid} = WebSocket.start_link(core: core, port: 0)
      Process.unlink(pid)
      pid
    end

    [t1, t2] = Task.await_many([Task.async(start_ws), Task.async(start_ws)], 5_000)
    on_exit(fn -> for pid <- [t1, t2], Process.alive?(pid), do: Supervisor.stop(pid) end)

    has_mcp? = &List.keymember?(Supervisor.which_children(&1), MCPServer, 0)
    {primary, secondary} = if has_mcp?.(t1), do: {t1, t2}, else: {t2, t1}
    assert has_mcp?.(primary)
    refute has_mcp?.(secondary)
    assert :ets.info(MCPServer.name(core), :owner) == primary

    assert {:ok, url, token} = MCPServer.grant(core, @tools)
    assert rpc(url, token, "ping").status == 200

    # Stopping secondary leaves primary's ETS table, MCPServer, and grants intact.
    :ok = Supervisor.stop(secondary)
    assert :ets.info(MCPServer.name(core), :owner) == primary
    assert rpc(url, token, "ping").status == 200
    assert {:ok, ^url, token2} = MCPServer.grant(core, @tools)
    assert rpc(url, token2, "ping").status == 200
  end
end
