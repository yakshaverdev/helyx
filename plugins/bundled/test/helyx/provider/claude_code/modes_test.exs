defmodule Helyx.Provider.ClaudeCode.ModesTest do
  # The permission and interaction modes, and the `can_use_tool` requests
  # that every mode but full access sends.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Message
  alias Helyx.Provider.ClaudeCode
  alias Helyx.Provider.ClaudeCode.Program

  @moduletag :tmp_dir
  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  defp user_turn, do: {:turn, "t1", %Helyx.Context{messages: [Message.user("x")]}}

  defp can_use_tool(id, tool, input) do
    req = %{subtype: "can_use_tool", tool_name: tool, input: input, tool_use_id: "toolu_1"}
    j(%{type: "control_request", request_id: id, request: req})
  end

  defp turn_to_approval(work, opts) do
    {_from, _actions, state} = request(harness(work, opts), user_turn())
    approval? = &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
    pump(ClaudeCode, state, [], approval?)
  end

  defp allow_approval(bin, work, n, opts, call_line, tool, input) do
    turn(bin, n, 1, begin() ++ [call_line, can_use_tool("req1", tool, input)])
    script(bin, "resp.#{n}", [tool_result("toolu_1", ""), result("done")])
    {actions, state} = turn_to_approval(work, opts)
    assert {:event, "t1", {:approval, "req1", "toolu_1"}} in actions
    {_from, [{:reply, _, :ok}], state} = request(state, {:approval, "t1", "req1", :allow})
    {_actions, state} = pump(ClaudeCode, state, [], &ended?/1)
    closed(state)

    for %{"type" => "control_response", "response" => response} <- stdin(bin, n),
        do: {response["request_id"], response["response"]}
  end

  test "maps permission, interaction, and effort options to CLI flags", %{bin: bin, work: work} do
    ask = "--permission-prompt-tool=stdio"
    assert Program.mode_flags(:full_access, :default) == ["--permission-mode=bypassPermissions"]

    for {mode, flag} <- [supervised: "manual", auto_accept_edits: "acceptEdits", auto: "auto"] do
      assert Program.mode_flags(mode, :default) == ["--permission-mode=" <> flag, ask]
      assert Program.mode_flags(mode, :plan) == ["--permission-mode=plan", ask]
    end

    assert Program.mode_flags(:full_access, :plan) ==
             ["--permission-mode=plan", ask, "--allow-dangerously-skip-permissions"]

    for {n, opts} <- [
          {1, [permission_mode: :auto_accept_edits, interaction_mode: :default, effort: "max"]},
          {2, [permission_mode: :auto_accept_edits, interaction_mode: :default]}
        ] do
      turn(bin, n, 1, reply("ok"))
      {_from, actions, state} = request(harness(work, opts), user_turn())
      {_actions, state} = pump(ClaudeCode, state, actions, &ended?/1)
      closed(state)
    end

    {flags1, flags2} = {args(bin, 1), args(bin, 2)}
    assert Enum.all?(["--permission-mode=acceptEdits", ask, "--effort=max"], &(&1 in flags1))
    refute Enum.any?(flags1, &String.starts_with?(&1, "--mcp-config"))
    assert Enum.all?(["--permission-mode=acceptEdits", ask], &(&1 in flags2))
    refute Enum.any?(flags2, &String.starts_with?(&1, "--effort"))
  end

  test "routes can_use_tool approvals for allow, ExitPlanMode setMode, and deny-before-interrupt",
       %{bin: bin, work: work} do
    bash_in = %{"command" => "touch a"}
    plan_in = %{"plan" => "1. do it"}
    bash_call = tool_use("toolu_1", bash_in)
    plan_block = %{type: "tool_use", id: "toolu_1", name: "ExitPlanMode", input: plan_in}

    # Program 1: regular allow answers with the original input.
    opts1 = [permission_mode: :supervised]
    answers1 = allow_approval(bin, work, 1, opts1, bash_call, "Bash", bash_in)
    assert [{"req1", %{"behavior" => "allow", "updatedInput" => ^bash_in}}] = answers1

    # Program 2: an approved plan leaves plan mode for the session's permission mode.
    opts2 = [permission_mode: :auto_accept_edits, interaction_mode: :plan]
    answers2 = allow_approval(bin, work, 2, opts2, assistant(plan_block), "ExitPlanMode", plan_in)
    assert [{"req1", %{"behavior" => "allow", "updatedPermissions" => [set_mode]}}] = answers2
    assert set_mode == %{"type" => "setMode", "mode" => "acceptEdits", "destination" => "session"}

    # Program 3: an open permission request is denied before the interrupt.
    turn(bin, 3, 1, begin() ++ [bash_call, can_use_tool("req1", "Bash", bash_in)])
    script(bin, "ctl.3", [interrupted(), aborted()])
    {_actions, state} = turn_to_approval(work, opts1)
    {:ok, _actions} = interrupt(state)

    assert [
             %{"type" => "user"},
             %{"type" => "control_response", "response" => %{"request_id" => "req1"} = denied},
             %{"type" => "control_request", "request" => %{"subtype" => "interrupt"}}
           ] = stdin(bin, 3)

    assert %{"behavior" => "deny"} = denied["response"]
  end

  test "with a transport, the program gets /mcp and routes tool calls",
       %{bin: bin, work: work, core: core} do
    start_supervised!({Helyx.Transport.WebSocket, core: core, port: 0})
    tools = [%{name: "read", description: "Reads.", parameters: %{"type" => "object"}}]

    init_with_cmds =
      init()
      |> JSON.decode!()
      |> Map.merge(%{"slash_commands" => ["compact", "review-pr"], "skills" => ["ship"]})
      |> JSON.encode!()

    turn(bin, 1, 1, [lifecycle("queued"), lifecycle("started"), init_with_cmds])

    {:ok, state} = ClaudeCode.init("haiku", tools, cwd: work, core: core)
    {_from, _actions, state} = request(state, user_turn())
    state = settle(ClaudeCode, state, &(&1.turn.phase == :started))

    assert Enum.map(Helyx.SlashCommands.cached(core, "claude-code", work), & &1["name"]) ==
             ["compact", "review-pr", "ship"]

    ["--mcp-config=" <> config] =
      Enum.filter(args(bin, 1), &String.starts_with?(&1, "--mcp-config"))

    assert %{"mcpServers" => %{"helyx" => server}} = JSON.decode!(config)
    assert %{"type" => "http", "url" => "http://127.0.0.1:" <> _} = server
    assert server["headers"] == %{"Authorization" => "Bearer ${HELYX_MCP_TOKEN}"}
    assert [{"HELYX_MCP_TOKEN", _token}] = state.stream.env

    ref = make_ref()
    call = {:mcp_call, self(), ref, "read", %{"path" => "a"}}

    assert {:ok, [{:event, "t1", {:tool_request, call_id, "read", %{"path" => "a"}, :unjoined}}],
            state} =
             ClaudeCode.info(call, state)

    {_from, [{:reply, _, :ok}], _} =
      request(state, {:tool_result, "t1", call_id, nil, {:ok, "x"}})

    assert_received {^ref, {:ok, "x"}}
  end

  defmodule McpExecProbe do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "mcp_exec_probe"

    @impl true
    def description, do: "records execution_id and Store persistence during /mcp calls"

    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(args, _cwd) do
      ctx = Helyx.Tool.context()
      test = :persistent_term.get({__MODULE__, ctx.core})
      {:ok, resumed} = Helyx.Store.load_session(Helyx.Core.store(ctx.core), ctx.session_id)
      send(test, {:mcp_exec_probe, ctx, resumed.tool_executions})

      if args["ui_block"] do
        {:ok, "probed:" <> ctx.execution_id, [%{"kind" => "note", "text" => "mcp-ui"}]}
      else
        {:ok, "probed:" <> ctx.execution_id}
      end
    end
  end

  @tag :integration
  test "bridged /mcp tool calls join toolUseId execution_id and avoid conflicting IDs when unjoined",
       %{bin: bin, work: work, sessions: sessions} do
    core = :"core_mcp_exec_#{System.unique_integer([:positive])}"
    mcp_sessions = Path.join(Path.dirname(sessions), "mcp_exec_sessions")

    start_supervised!(
      {Helyx.Core, name: core, sessions_dir: mcp_sessions, plugins: [ClaudeCode, McpExecProbe]},
      id: core
    )

    start_supervised!({Helyx.Transport.WebSocket, core: core, port: 0}, id: {:ws, core})
    :persistent_term.put({McpExecProbe, core}, self())
    on_exit(fn -> :persistent_term.erase({McpExecProbe, core}) end)

    # Turn 1: joined via _meta["claudecode/toolUseId"] = "toolu_joined"
    # Turn 2: unjoined (no _meta) -> synthetic "mcp_..." + unrelated stdout "toolu_unjoined"
    joined_tool_use =
      assistant(%{
        type: "tool_use",
        id: "toolu_joined",
        name: "mcp__helyx__mcp_exec_probe",
        input: %{}
      })

    joined_result_line = tool_result("toolu_joined", "ok")

    unjoined_tool_use =
      assistant(%{
        type: "tool_use",
        id: "toolu_unjoined",
        name: "mcp__helyx__mcp_exec_probe",
        input: %{}
      })

    unjoined_result_line = tool_result("toolu_unjoined", "ok")

    mcp_call_py = fn meta_json ->
      """
      python3 - "$d/args.1" <<'PY'
      import json, os, sys, urllib.request
      url = None
      with open(sys.argv[1]) as fh:
        for line in fh:
          line = line.strip()
          if line.startswith("--mcp-config="):
            url = json.loads(line.split("=", 1)[1])["mcpServers"]["helyx"]["url"]
      assert url, "missing --mcp-config"
      params = {"name": "mcp_exec_probe", "arguments": {}}
      meta = #{meta_json}
      if meta is not None:
        params["_meta"] = meta
      payload = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params}).encode()
      req = urllib.request.Request(
        url,
        data=payload,
        headers={
          "Content-Type": "application/json",
          "Authorization": "Bearer " + os.environ["HELYX_MCP_TOKEN"],
        },
        method="POST",
      )
      with urllib.request.urlopen(req, timeout=5) as resp:
        body = json.loads(resp.read().decode())
        assert body["result"]["isError"] is False, body
      PY
      """
    end

    turn1_script =
      mcp_call_py.(~s({"claudecode/toolUseId": "toolu_joined"})) <>
        "printf '%s\\n' '#{joined_result_line}'\n" <>
        "printf '%s\\n' '#{result("done1.", 1)}'\n"

    turn2_script =
      mcp_call_py.("None") <>
        "printf '%s\\n' '#{unjoined_result_line}'\n" <>
        "printf '%s\\n' '#{result("done2.", 1)}'\n"

    turn(
      bin,
      1,
      1,
      [lifecycle("queued"), lifecycle("started"), init(), joined_tool_use],
      turn1_script
    )

    turn(bin, 1, 2, [lifecycle("queued"), lifecycle("started"), unjoined_tool_use], turn2_script)

    {:ok, session} = Helyx.Sessions.start(core, cwd: work, model: "claude-code/haiku")
    {:ok, _snap, _ref} = Helyx.Session.subscribe(session)

    # Joined turn: tool_ctx, Store tool_execution, and tool_execution_end share exact execution_id.
    :ok = Helyx.Session.prompt(session, "call joined mcp tool")
    events1 = Helyx.Test.Events.collect_until(:turn_end)

    assert_receive {:mcp_exec_probe, ctx1, persisted1}
    assert String.starts_with?(ctx1.call_id, "mcp_")
    assert is_binary(ctx1.message_id)
    assert ctx1.execution_id == "#{ctx1.message_id}:0"

    assert Enum.any?(persisted1, fn entry ->
             entry.execution_id == ctx1.execution_id and entry.tool == "mcp_exec_probe"
           end)

    [%{message: end1}] = Helyx.Test.Events.of_type(events1, :tool_execution_end)
    assert end1.tool_call_id == "toolu_joined"
    assert end1.execution_id == ctx1.execution_id

    # Unjoined turn: tool_ctx gets x:... persisted with completion status; unjoined harness
    # tool_execution_end does NOT fabricate a contradicting message:position ID.
    :ok = Helyx.Session.prompt(session, "call unjoined mcp tool")
    events2 = Helyx.Test.Events.collect_until(:turn_end)

    assert_receive {:mcp_exec_probe, ctx2, persisted2}
    assert String.starts_with?(ctx2.execution_id, "x:")
    assert is_nil(ctx2.message_id)

    assert Enum.any?(persisted2, fn entry ->
             entry.execution_id == ctx2.execution_id and entry.tool == "mcp_exec_probe"
           end)

    [%{message: end2}] = Helyx.Test.Events.of_type(events2, :tool_execution_end)
    assert end2.tool_call_id == "toolu_unjoined"
    assert is_nil(end2.execution_id)

    {:ok, loaded} = Helyx.Store.load_session(Helyx.Core.store(core), session.id)

    assert Enum.any?(loaded.tool_executions, fn entry ->
             entry.execution_id == ctx2.execution_id and entry.status == :completed
           end)
  end

  defmodule AllowHook do
    @behaviour Helyx.Hook

    @impl true
    def limit(_point), do: 5_000

    @impl true
    def before_tool(input) do
      if test = :persistent_term.get({__MODULE__, Helyx.Tool.context().core}, nil) do
        send(test, {:allow_hook, input.provider, input.call_id, input.execution_id})
      end

      :allow
    end
  end

  @tag :integration
  test "supervised Claude Code can_use_tool approval followed by joined /mcp completes with one execution_id",
       %{bin: bin, work: work, sessions: sessions} do
    core = :"core_mcp_sup_#{System.unique_integer([:positive])}"
    sup_sessions = Path.join(Path.dirname(sessions), "mcp_sup_sessions")

    start_supervised!(
      {Helyx.Core,
       name: core, sessions_dir: sup_sessions, plugins: [ClaudeCode, McpExecProbe, AllowHook]},
      id: core
    )

    start_supervised!({Helyx.Transport.WebSocket, core: core, port: 0}, id: {:ws, core})
    :persistent_term.put({McpExecProbe, core}, self())
    :persistent_term.put({AllowHook, core}, self())

    on_exit(fn ->
      :persistent_term.erase({McpExecProbe, core})
      :persistent_term.erase({AllowHook, core})
    end)

    sup_tool_use =
      assistant(%{
        type: "tool_use",
        id: "toolu_sup",
        name: "mcp__helyx__mcp_exec_probe",
        input: %{}
      })

    sup_can_use =
      j(%{
        type: "control_request",
        request_id: "req_sup",
        request: %{
          subtype: "can_use_tool",
          tool_name: "mcp__helyx__mcp_exec_probe",
          input: %{},
          tool_use_id: "toolu_sup"
        }
      })

    sup_result_line = tool_result("toolu_sup", "ok")

    resp_script = """
    python3 - "$d/args.1" <<'PY'
    import json, os, sys, urllib.request
    url = None
    with open(sys.argv[1]) as fh:
      for line in fh:
        line = line.strip()
        if line.startswith("--mcp-config="):
          url = json.loads(line.split("=", 1)[1])["mcpServers"]["helyx"]["url"]
    assert url, "missing --mcp-config"
    payload = json.dumps({
      "jsonrpc": "2.0",
      "id": 1,
      "method": "tools/call",
      "params": {
        "name": "mcp_exec_probe",
        "arguments": {"ui_block": True},
        "_meta": {"claudecode/toolUseId": "toolu_sup"}
      }
    }).encode()
    req = urllib.request.Request(
      url,
      data=payload,
      headers={
        "Content-Type": "application/json",
        "Authorization": "Bearer " + os.environ["HELYX_MCP_TOKEN"],
      },
      method="POST",
    )
    with urllib.request.urlopen(req, timeout=5) as resp:
      body = json.loads(resp.read().decode())
      assert body["result"]["isError"] is False, body
    PY
    printf '%s\\n' '#{sup_result_line}'
    printf '%s\\n' '#{result("done_sup.", 1)}'
    """

    turn(
      bin,
      1,
      1,
      [lifecycle("queued"), lifecycle("started"), init(), sup_tool_use, sup_can_use]
    )

    script(bin, "resp.1", [], resp_script)

    {:ok, session} =
      Helyx.Sessions.start(core,
        cwd: work,
        model: "claude-code/haiku",
        permission_mode: :supervised
      )

    {:ok, _snap, _ref} = Helyx.Session.subscribe(session)
    :ok = Helyx.Session.prompt(session, "run supervised mcp")
    events = Helyx.Test.Events.collect_until(:turn_end)

    assert [%{outcome: :done}] = Helyx.Test.Events.of_type(events, :turn_end)
    assert_receive {:allow_hook, "claude-code", "toolu_sup", approval_exec_id}
    assert_receive {:mcp_exec_probe, ctx, _persisted}
    assert ctx.execution_id == approval_exec_id

    assert [
             %{
               message: %{
                 tool_call_id: "toolu_sup",
                 execution_id: ^approval_exec_id,
                 ui_blocks: [%{"kind" => "note", "text" => "mcp-ui"}]
               }
             }
           ] = Helyx.Test.Events.of_type(events, :tool_execution_end)
  end
end
