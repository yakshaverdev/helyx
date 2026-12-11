defmodule Helyx.Provider.ClaudeCode.ModesTest do
  # The permission and interaction modes, and the `can_use_tool` requests
  # that every mode but full access sends (docs/features/harness-modes.md).
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Message
  alias Helyx.Provider.ClaudeCode

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  defp can_use_tool(id, tool, input) do
    j(%{
      type: "control_request",
      request_id: id,
      request: %{subtype: "can_use_tool", tool_name: tool, input: input, tool_use_id: "toolu_1"}
    })
  end

  defp permission_answers(bin) do
    for %{"type" => "control_response", "response" => response} <- stdin(bin, 1),
        do: {response["request_id"], response["response"]}
  end

  defp turn_to_approval(work, opts) do
    {_from, _actions, state} =
      request(
        harness(work, opts),
        {:turn, "t1", %Helyx.Context{messages: [Message.user("x")]}}
      )

    {actions, state} =
      pump(
        ClaudeCode,
        state,
        [],
        &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
      )

    {actions, state}
  end

  test "each mode picks its permission mode, and every mode but full access asks Helyx" do
    assert ClaudeCode.Program.mode_flags(:full_access, :default) ==
             ["--permission-mode=bypassPermissions"]

    for {mode, flag} <- [supervised: "manual", auto_accept_edits: "acceptEdits", auto: "auto"] do
      assert ClaudeCode.Program.mode_flags(mode, :default) ==
               ["--permission-mode=" <> flag, "--permission-prompt-tool=stdio"]

      assert ClaudeCode.Program.mode_flags(mode, :plan) ==
               ["--permission-mode=plan", "--permission-prompt-tool=stdio"]
    end

    assert ClaudeCode.Program.mode_flags(:full_access, :plan) == [
             "--permission-mode=plan",
             "--permission-prompt-tool=stdio",
             "--allow-dangerously-skip-permissions"
           ]
  end

  test "the program starts with the flags of the modes", %{bin: bin, work: work} do
    turn(bin, 1, 1, reply("ok"))
    opts = [permission_mode: :auto_accept_edits, interaction_mode: :default]

    {_from, actions, state} =
      request(harness(work, opts), {:turn, "t1", %Helyx.Context{messages: [Message.user("x")]}})

    {_actions, _state} = pump(ClaudeCode, state, actions, &ended?/1)
    assert "--permission-mode=acceptEdits" in args(bin, 1)
    assert "--permission-prompt-tool=stdio" in args(bin, 1)
    refute Enum.any?(args(bin, 1), &String.starts_with?(&1, "--mcp-config"))
  end

  test "the session's effort is --effort; without one the program gets no effort flag",
       %{bin: bin, work: work} do
    for {n, opts} <- [{1, [effort: "max"]}, {2, []}] do
      turn(bin, n, 1, reply("ok"))
      context = %Helyx.Context{messages: [Message.user("x")]}
      {_from, actions, state} = request(harness(work, opts), {:turn, "t1", context})
      {_actions, _state} = pump(ClaudeCode, state, actions, &ended?/1)
    end

    assert "--effort=max" in args(bin, 1)
    refute Enum.any?(args(bin, 2), &String.starts_with?(&1, "--effort"))
  end

  test "a can_use_tool request is an approval; an allow answers with the input",
       %{bin: bin, work: work} do
    input = %{"command" => "touch a"}

    turn(bin, 1, 1, begin() ++ [tool_use("toolu_1", input), can_use_tool("req1", "Bash", input)])
    script(bin, "resp.1", [tool_result("toolu_1", ""), result("done")])

    {actions, state} = turn_to_approval(work, permission_mode: :supervised)
    assert {:event, "t1", {:approval, "req1", "toolu_1"}} in actions

    {_from, [{:reply, _, :ok}], state} = request(state, {:approval, "t1", "req1", :allow})
    {_actions, _state} = pump(ClaudeCode, state, [], &ended?/1)

    assert [{"req1", %{"behavior" => "allow", "updatedInput" => ^input}}] =
             permission_answers(bin)
  end

  test "an approved plan leaves plan mode for the permission mode of the session",
       %{bin: bin, work: work} do
    input = %{"plan" => "1. do it"}
    exit_plan = assistant(%{type: "tool_use", id: "toolu_1", name: "ExitPlanMode", input: input})

    turn(bin, 1, 1, begin() ++ [exit_plan, can_use_tool("req1", "ExitPlanMode", input)])
    script(bin, "resp.1", [tool_result("toolu_1", ""), result("done")])

    {_actions, state} =
      turn_to_approval(work, permission_mode: :auto_accept_edits, interaction_mode: :plan)

    {_from, _actions, state} = request(state, {:approval, "t1", "req1", :allow})
    {_actions, _state} = pump(ClaudeCode, state, [], &ended?/1)

    assert [{"req1", %{"behavior" => "allow", "updatedPermissions" => [set_mode]}}] =
             permission_answers(bin)

    assert set_mode == %{"type" => "setMode", "mode" => "acceptEdits", "destination" => "session"}
  end

  test "an open permission request is denied before the interrupt; a later answer writes nothing",
       %{bin: bin, work: work} do
    input = %{"command" => "touch a"}

    turn(bin, 1, 1, begin() ++ [tool_use("toolu_1", input), can_use_tool("req1", "Bash", input)])
    script(bin, "ctl.1", [interrupted(), aborted()])

    {_actions, state} = turn_to_approval(work, permission_mode: :supervised)
    {:ok, _actions} = interrupt(state)

    assert [
             %{"type" => "user"},
             %{"type" => "control_response", "response" => %{"request_id" => "req1"} = denied},
             %{"type" => "control_request", "request" => %{"subtype" => "interrupt"}}
           ] = stdin(bin, 1)

    assert %{"behavior" => "deny"} = denied["response"]
  end

  test "with a transport, the program gets the /mcp server and a call runs as a tool request",
       %{bin: bin, work: work, core: core} do
    start_supervised!({Helyx.Transport.WebSocket, core: core, port: 0})
    tools = [%{name: "read", description: "Reads.", parameters: %{"type" => "object"}}]
    turn(bin, 1, 1, begin())

    {:ok, state} = ClaudeCode.init("haiku", tools, cwd: work, core: core)
    context = %Helyx.Context{messages: [Message.user("x")]}
    {_from, _actions, state} = request(state, {:turn, "t1", context})
    state = settle(ClaudeCode, state, &(&1.turn.phase == :started))

    ["--mcp-config=" <> config] =
      Enum.filter(args(bin, 1), &String.starts_with?(&1, "--mcp-config"))

    assert %{
             "mcpServers" => %{
               "helyx" => %{
                 "type" => "http",
                 "url" => "http://127.0.0.1:" <> _,
                 "headers" => %{"Authorization" => "Bearer ${HELYX_MCP_TOKEN}"}
               }
             }
           } = JSON.decode!(config)

    assert [{"HELYX_MCP_TOKEN", _token}] = state.stream.env

    ref = make_ref()
    call = {:mcp_call, self(), ref, "read", %{"path" => "a"}}

    assert {:ok, [{:event, "t1", {:tool_request, call_id, "read", %{"path" => "a"}}}], state} =
             ClaudeCode.info(call, state)

    {_from, [{:reply, _, :ok}], _state} =
      request(state, {:tool_result, "t1", call_id, {:ok, "x"}})

    assert_received {^ref, {:ok, "x"}}
  end
end
