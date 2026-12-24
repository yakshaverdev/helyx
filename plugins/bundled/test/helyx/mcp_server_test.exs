defmodule Helyx.MCPServerTest do
  # The `/mcp` endpoint of the loopback listener (docs/features/harness-modes.md).
  # The test process holds the grant, so it stands in for the provider process.
  use ExUnit.Case, async: true

  alias Helyx.MCPServer
  alias Helyx.Transport.WebSocket

  @tools [%{name: "read", description: "Reads a file.", parameters: %{"type" => "object"}}]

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

  defp call_tool(url, token, params),
    do: Task.async(fn -> rpc(url, token, "tools/call", params).body end)

  test "grants tokens, guards HTTP, and serves JSON-RPC calls", %{core: core, port: port} do
    assert {:ok, url, token} = MCPServer.grant(core, @tools)
    assert url == "http://127.0.0.1:#{port}/mcp"
    assert byte_size(token) >= 43
    assert MCPServer.grant(:no_such_core, @tools) == :none

    list = rpc(url, token, "tools/list")
    notify = post(url, token, %{jsonrpc: "2.0", method: "notifications/initialized"})

    oversized_int =
      Req.post!(url,
        body:
          ~s({"jsonrpc":"2.0","id":1,"method":"ping","params":{"n":#{String.duplicate("9", 311)}}}),
        headers: [authorization: "Bearer " <> token, "content-type": "application/json"],
        retry: false,
        receive_timeout: 5_000
      )

    for {label, resp, status} <- [
          {"non-POST", Req.get!(url, retry: false), 405},
          {"missing token", rpc(url, nil, "tools/list"), 401},
          {"wrong token", rpc(url, token <> "x", "tools/list"), 401},
          {"oversized integer", oversized_int, 400},
          {"valid token", list, 200},
          {"notification", notify, 202}
        ] do
      assert resp.status == status, label
    end

    init = rpc(url, token, "initialize", %{protocolVersion: "2025-03-26"}).body["result"]
    assert {init["protocolVersion"], init["serverInfo"]["name"]} == {"2025-03-26", "helyx"}

    assert list.body["result"]["tools"] == [
             %{
               "name" => "read",
               "description" => "Reads a file.",
               "inputSchema" => %{"type" => "object"}
             }
           ]

    for {label, method, params, code} <- [
          {"unknown method", "resources/list", %{}, -32_601},
          {"unknown tool", "tools/call", %{name: "write", arguments: %{}}, -32_602}
        ] do
      assert rpc(url, token, method, params).body["error"]["code"] == code, label
    end

    task = call_tool(url, token, %{name: "read", arguments: %{path: "a"}})
    assert_receive {:mcp_call, caller, ref, "read", %{"path" => "a"} = arguments}

    {[{:event, "t1", {:tool_request, call_id, "read", ^arguments}}], calls} =
      MCPServer.request(%{}, "t1", {:mcp_call, caller, ref, "read", arguments})

    assert MCPServer.result(calls, call_id, {:error, "no such file"}) == %{}

    assert Task.await(task)["result"] == %{
             "content" => [%{"type" => "text", "text" => "no such file"}],
             "isError" => true
           }

    no_turn = call_tool(url, token, %{name: "read"})
    assert_receive {:mcp_call, _caller, _ref, "read", %{}} = call
    assert {[], %{}} = MCPServer.request(%{}, nil, call)
    assert Task.await(no_turn)["result"]["isError"] == true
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

  defmodule CustomRead do
    @behaviour Helyx.Tool
    @impl true
    def name, do: Helyx.Tool.Read.name()
    @impl true
    def description, do: Helyx.Tool.Read.description()
    @impl true
    def parameters, do: Helyx.Tool.Read.parameters()
    @impl true
    def run(_args, _cwd), do: {:ok, "custom"}
  end

  defmodule ProbeProvider do
    @behaviour Helyx.Provider
    @impl true
    def id, do: "probe"
    @impl true
    def native_tools?, do: true
    @impl true
    def init(_model, tools, opts) do
      {:ok, %{grant: MCPServer.grant(opts[:core], tools), test_pid: opts[:test_pid]}}
    end

    @impl true
    def request({:turn, id, ctx}, from, state) do
      text =
        case state.grant do
          {:ok, url, token} -> "#{url}|#{token}"
          :none -> "none"
        end

      if Helyx.Message.text(List.last(ctx.messages)) == "hold" do
        send(state.test_pid, {:holding, self(), id})
        {:ok, [{:reply, from, :ok}], Map.put(state, :held, {id, text})}
      else
        {:ok,
         [
           {:reply, from, :ok},
           {:event, id, {:text_delta, text}},
           {:event, id, {:done, %{stop_reason: :end_turn, usage: nil}}}
         ], state}
      end
    end

    def request(:close, from, state), do: {:ok, [{:reply, from, :ok}], state}
    def request(:idle_close, from, state), do: {:ok, [{:reply, from, :ok}], state}

    @impl true
    def info(:release, %{held: {id, text}} = state) do
      {:ok,
       [
         {:event, id, {:text_delta, text}},
         {:event, id, {:done, %{stop_reason: :end_turn, usage: nil}}}
       ], Map.delete(state, :held)}
    end

    def info(_msg, state), do: {:ok, [], state}
  end

  test "filters bundled harness-duplicate tools and refreshes idle sessions on module swap",
       %{core: core} do
    duplicates = [
      Helyx.Tool.Read,
      Helyx.Tool.Write,
      Helyx.Tool.Edit,
      Helyx.Tool.Bash,
      Helyx.Tool.Grep,
      Helyx.Tool.Find,
      Helyx.Tool.WebFetch,
      Helyx.Tool.Skill,
      Helyx.Tool.Todo,
      Helyx.Tool.ToolSearch
    ]

    additive = [Helyx.Tool.Agent, Helyx.Tool.Question]
    :ok = Helyx.Core.enable_plugins(core, [ProbeProvider | duplicates ++ additive])

    {:ok, entries} = Helyx.Tool.specs(core)
    all_specs = Enum.map(entries, &elem(&1, 1))

    assert {:ok, url, token} = MCPServer.grant(core, all_specs)
    names = rpc(url, token, "tools/list").body["result"]["tools"] |> Enum.map(& &1["name"])
    assert names == ["agent", "question"]

    assert rpc(url, token, "tools/call", %{name: "read", arguments: %{}}).body["error"]["code"] ==
             -32_602

    # When only duplicate bundled tools (or none) remain, no grant or server config is created.
    dup_specs = Enum.reject(all_specs, &(&1.name in ["agent", "question"]))
    assert MCPServer.grant(core, dup_specs) == :none
    assert MCPServer.http_servers(core, dup_specs) == []
    assert MCPServer.grant(core, []) == :none

    # Swapping bundled Read for a custom tool with the exact same spec refreshes the idle
    # provider so its MCP grant exposes custom "read", and swapping back hides it again.
    {:ok, session} =
      Helyx.Session.start(core,
        model: "probe/m",
        cwd: System.tmp_dir!(),
        provider_opts: [test_pid: self()]
      )

    {:ok, _, _} = Helyx.Session.subscribe(session)

    turn_tools = fn prompt ->
      :ok = Helyx.Session.prompt(session, prompt)
      events = Helyx.Test.Events.collect_until(:turn_end)

      [msg] =
        for %Helyx.Event{type: :message_end, data: %{message: %{role: :assistant} = m}} <- events,
            do: Helyx.Message.text(m)

      [grant_url, grant_token] = String.split(msg, "|")
      rpc(grant_url, grant_token, "tools/list").body["result"]["tools"] |> Enum.map(& &1["name"])
    end

    assert turn_tools.("go") == ["agent", "question"]

    :ok = Helyx.Core.disable_plugins(core, [Helyx.Tool.Read])
    :ok = Helyx.Core.enable_plugins(core, [CustomRead])
    assert turn_tools.("go") == ["agent", "question", "read"]

    # Replacing back mid-turn marks the active provider to close on idle so the next turn updates.
    :ok = Helyx.Session.prompt(session, "hold")
    assert_receive {:holding, provider_pid, _id}
    :ok = Helyx.Core.disable_plugins(core, [CustomRead])
    :ok = Helyx.Core.enable_plugins(core, [Helyx.Tool.Read])
    send(provider_pid, :release)
    Helyx.Test.Events.collect_until(:turn_end)

    assert turn_tools.("go") == ["agent", "question"]
  end
end
