defmodule Helyx.Provider.AntigravityTest do
  # A fake ACP agent: it logs each line it reads to `stdin.log`; for a
  # request or notification of method M it prints `on.M` (M with `/` as
  # `_`), and for a response with id N it prints `reply.N`. In the printed
  # lines `"@"` is the id of the line read and `"@P"` the id of the last
  # `session/prompt`.
  use ExUnit.Case, async: true

  import Helyx.Test.HarnessDriver

  alias Helyx.{HarnessIO, Message}
  alias Helyx.Provider.Antigravity

  @moduletag :tmp_dir

  @fake ~S"""
  #!/usr/bin/env perl
  use strict; use warnings; use JSON::PP; use File::Basename;
  $| = 1;
  my $d = dirname($0);
  my $prompt = "";
  open(my $log, '>>', "$d/stdin.log") or die;
  $log->autoflush(1);
  while (my $line = <STDIN>) {
    print $log $line;
    my $o = eval { decode_json($line) } or next;
    my $id = $o->{id} // "";
    my $name = defined $o->{method} ? "on." . ($o->{method} =~ tr{/}{_}r) : "reply.$id";
    $prompt = $id if ($o->{method} // "") eq "session/prompt";
    open(my $in, '<', "$d/$name") or next;
    while (my $out = <$in>) { $out =~ s/"\@P"/$prompt/g; $out =~ s/"\@"/$id/g; print $out; }
  }
  """

  @call %{toolCallId: "c1", title: "Run ls", kind: "execute"}
  @tool Map.merge(@call, %{sessionUpdate: "tool_call", rawInput: %{command: "ls"}})

  @asking %{
    id: 7,
    method: "session/request_permission",
    params: %{
      sessionId: "s1",
      toolCall: @call,
      options: [%{optionId: "yes", kind: "allow_once"}, %{optionId: "no", kind: "reject_once"}]
    }
  }

  setup do
    Helyx.Test.Hands.fake()
    :ok
  end

  defp fake(tmp, name, scripts \\ []) do
    dir = Path.join(tmp, name)
    File.mkdir_p!(dir)
    exe = Path.join(dir, "antigravity")
    File.write!(exe, @fake)
    File.chmod!(exe, 0o755)
    modes = %{availableModes: [%{id: "default"}, %{id: "plan"}]}
    init = %{protocolVersion: 1, agentCapabilities: %{loadSession: true}}
    on(dir, "initialize", [%{id: "@", result: init}])
    on(dir, "session/new", [%{id: "@", result: %{sessionId: "s1", modes: modes}}])
    on(dir, "session/set_mode", [%{id: "@", result: %{}}])
    for {key, lines} <- scripts, do: on(dir, key, lines)
    dir
  end

  defp on(dir, "reply." <> _ = f, lines), do: put(dir, f, lines)
  defp on(dir, name, lines), do: put(dir, "on." <> String.replace(name, "/", "_"), lines)
  defp put(d, f, ls), do: File.write!(Path.join(d, f), Enum.map(ls, &[JSON.encode!(&1), "\n"]))
  defp update(u), do: %{method: "session/update", params: %{sessionId: "s1", update: u}}
  defp chunk(kind, text), do: update(%{sessionUpdate: kind, content: %{type: "text", text: text}})
  defp ended(reason), do: %{id: "@P", result: %{stopReason: reason}}
  defp tool(status, fields \\ %{}), do: Map.merge(@tool, Map.put(fields, :status, status))
  defp ended?(a), do: Enum.any?(a, &match?({:event, _, {k, _}} when k in [:done, :error], &1))
  defp approval?(a), do: Enum.any?(a, &match?({:event, _, {:approval, _, _}}, &1))
  defp events(actions), do: for({:event, "t1", event} <- actions, do: event)
  defp sent_msg(dir, method), do: Enum.find(lines(dir), &(&1["method"] == method))
  defp sent(dir, method), do: sent_msg(dir, method)["params"]

  defp lines(dir) do
    dir
    |> Path.join("stdin.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  defp outcome(dir, id) do
    dir
    |> lines()
    |> Enum.find(&(&1["id"] == id and not Map.has_key?(&1, "method")))
    |> get_in(["result", "outcome"])
  end

  defp connect(dir, opts),
    do: Antigravity.init("m", [], [cwd: dir, program: Path.join(dir, "antigravity")] ++ opts)

  defp ask(state, request) do
    from = make_ref()
    {:ok, actions, state} = Antigravity.request(request, from, state)
    {from, actions, state}
  end

  defp start_turn(dir, opts) do
    {:ok, state} = connect(dir, opts)
    ask(state, {:turn, "t1", %Helyx.Context{messages: [Message.user("go")]}})
  end

  defp run_turn(dir, opts \\ []) do
    {from, actions, state} = start_turn(dir, opts)
    assert [{:reply, ^from, :ok} | _] = actions
    {actions, state} = pump(Antigravity, state, actions, &ended?/1)
    close(state)
    events(actions)
  end

  defp open_approval(tmp, name, scripts \\ []) do
    dir = fake(tmp, name, [{"session/prompt", [update(tool("pending")), @asking]} | scripts])
    {_from, actions, state} = start_turn(dir, permission_mode: :supervised)
    {actions, state} = pump(Antigravity, state, actions, &approval?/1)
    {dir, events(actions), state}
  end

  defp close(state) do
    {from, [], state} = ask(state, :close)
    assert {[{:reply, ^from, :ok}], _state} = pump(Antigravity, state, [], replied?(from))
  end

  test "turn streams thinking, text, and tool calls, checks wire, and status", %{tmp_dir: tmp} do
    content = [%{type: "content", content: %{type: "text", text: "a.txt"}}]

    done = %{
      sessionUpdate: "tool_call_update",
      toolCallId: "c1",
      status: "completed",
      content: content
    }

    prompt = [
      chunk("agent_thought_chunk", "hmm"),
      chunk("agent_message_chunk", "Listing."),
      update(tool("pending")),
      update(done),
      chunk("agent_message_chunk", "Done."),
      ended("end_turn")
    ]

    dir =
      fake(tmp, "stream", [
        {"session/new",
         [
           %{id: "@", result: %{sessionId: "s1", modes: %{availableModes: [%{id: "default"}]}}},
           update(%{
             sessionUpdate: "available_commands_update",
             availableCommands: [
               %{name: "plan", description: "Create a plan", input: %{hint: "<topic>"}}
             ]
           })
         ]},
        {"session/prompt", prompt}
      ])

    core = :"agy_cmd_#{System.unique_integer([:positive])}"
    Helyx.MCPServer.ensure_table(core)
    start_supervised!({Helyx.MCPServer, {core, "http://127.0.0.1:0/mcp"}})
    stored = HarnessIO.session_id("s1", ["acp"])
    args = %{"command" => "ls", "title" => "Run ls"}
    call = %Message.ToolCall{id: "c1", name: "execute", arguments: args}

    assert [
             {:resume_id, ^stored, 0},
             {:thinking_delta, "hmm"},
             {:text_delta, "Listing."},
             {:tool_call, ^call},
             {:tool_result, "c1", {:ok, "a.txt"}},
             {:text_delta, "Done."},
             {:done, %{stop_reason: :end_turn, usage: nil}}
           ] = run_turn(dir, core: core)

    assert [
             %{
               "name" => "plan",
               "description" => "Create a plan",
               "hint" => "<topic>",
               "source" => "harness"
             }
           ] = Helyx.MCPServer.commands(core, "antigravity", dir)

    assert %{"protocolVersion" => 1} = sent(dir, "initialize")
    assert %{"cwd" => ^dir, "mcpServers" => []} = sent(dir, "session/new")

    assert %{"sessionId" => "s1", "prompt" => [%{"type" => "text", "text" => "go"}]} =
             sent(dir, "session/prompt")

    assert sent_msg(dir, "session/set_mode") == nil
    assert %{kind: :harness, available: available, models: []} = Antigravity.status()
    assert is_boolean(available)
  end

  test "plan mode selects plan and resume loads session without replay", %{tmp_dir: tmp} do
    plan = fake(tmp, "plan")
    {:ok, state} = connect(plan, interaction_mode: :plan)
    close(state)
    assert %{"sessionId" => "s1", "modeId" => "plan"} = sent(plan, "session/set_mode")

    resume =
      fake(tmp, "resume", [
        {"session/load", [chunk("agent_message_chunk", "old"), %{id: "@", result: %{}}]},
        {"session/prompt", [ended("end_turn")]}
      ])

    assert [{:done, %{stop_reason: :end_turn}}] =
             run_turn(resume, resume_id: HarnessIO.session_id("s1", ["acp"]))

    assert %{"sessionId" => "s1"} = sent(resume, "session/load")
    assert sent_msg(resume, "session/new") == nil
  end

  test "permissions: supervised allow/deny, auto-allow, interrupt, and close", %{tmp_dir: tmp} do
    reply = [update(tool("completed", %{sessionUpdate: "tool_call_update"})), ended("end_turn")]

    for {label, decision, option} <- [{"allow", :allow, "yes"}, {"deny", {:deny, "no"}, "no"}] do
      {dir, ev, state} = open_approval(tmp, "sup_" <> label, [{"reply.7", reply}])
      assert List.last(ev) == {:approval, "7", "c1"}, label
      {_from, replies, state} = ask(state, {:approval, "t1", "7", decision})
      assert match?([{:reply, _, :ok}], replies), label
      {actions, state} = pump(Antigravity, state, [], &ended?/1)
      assert match?({:done, _}, List.last(events(actions))), label
      close(state)
      assert outcome(dir, 7) == %{"outcome" => "selected", "optionId" => option}, label
    end

    full =
      fake(tmp, "full", [
        {"session/prompt", [update(tool("pending")), @asking]},
        {"reply.7", [ended("end_turn")]}
      ])

    refute Enum.any?(run_turn(full), &match?({:approval, _, _}, &1))
    assert %{"optionId" => "yes"} = outcome(full, 7)

    {intr, _ev, state} = open_approval(tmp, "intr", [{"session/cancel", [ended("cancelled")]}])
    {from, [], state} = ask(state, {:interrupt, "t1"})
    {actions, state} = pump(Antigravity, state, [], replied?(from))

    assert [
             {:tool_result, "c1", {:error, _}},
             {:error, %Helyx.ProviderError{kind: "cancelled"}}
           ] = events(actions)

    close(state)
    assert %{"outcome" => "cancelled"} = outcome(intr, 7)
    assert %{"sessionId" => "s1"} = sent(intr, "session/cancel")

    {closing, _ev, state} = open_approval(tmp, "close")
    close(state)
    assert %{"outcome" => "cancelled"} = outcome(closing, 7)
  end
end
