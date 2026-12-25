defmodule Helyx.Provider.ClaudeCode.ModesTest do
  # The permission and interaction modes, and the `can_use_tool` requests
  # that every mode but full access sends (docs/features/harness-modes.md).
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

    assert {:ok, [{:event, "t1", {:tool_request, call_id, "read", %{"path" => "a"}}}], state} =
             ClaudeCode.info(call, state)

    {_from, [{:reply, _, :ok}], _} = request(state, {:tool_result, "t1", call_id, {:ok, "x"}})
    assert_received {^ref, {:ok, "x"}}
  end
end
