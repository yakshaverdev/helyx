defmodule Helyx.Provider.OpenCodeTest do
  # A fake `opencode acp` speaks ACP JSON-RPC lines. It saves its arguments,
  # its OPENCODE_CONFIG_CONTENT, and each line it reads; for the K-th line of
  # method M (`reply` for a response) it prints `on.M.K`, or else `on.M`, with
  # the id "@" set to the line's id. The provider numbers its requests from 1:
  # initialize, session/new or session/load, the two config options, and the
  # prompt, id 5.
  use ExUnit.Case, async: true

  import Helyx.Test.HarnessDriver

  alias Helyx.Message
  alias Helyx.Provider.OpenCode

  @moduletag :tmp_dir

  @fake ~S"""
  #!/usr/bin/perl
  use strict; use JSON::PP;
  my $d = $0; $d =~ s{/[^/]*$}{};
  my %n; $| = 1;
  open(my $a, '>', "$d/args"); print $a join("\n", @ARGV); close $a;
  open(my $e, '>', "$d/env"); print $e ($ENV{OPENCODE_CONFIG_CONTENT} // ''); close $e;
  while (my $line = <STDIN>) {
    open(my $l, '>>', "$d/stdin"); print $l $line; close $l;
    my $o = eval { decode_json($line) } or next;
    my $m = defined $o->{method} ? ($o->{method} =~ tr{/}{_}r) : 'reply';
    my $id = $o->{id} // ''; my $k = ++$n{$m};
    my ($f) = grep { -f } ("$d/on.$m.$k", "$d/on.$m") or next;
    open(my $h, '<', $f); while (<$h>) { s/"id":"@"/"id":$id/g; print } close $h;
  }
  """

  setup %{tmp_dir: tmp} do
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "opencode"), @fake)
    File.chmod!(Path.join(bin, "opencode"), 0o755)
    Helyx.Test.Hands.fake()
    on(bin, "initialize", [%{id: "@", result: %{protocolVersion: 1}}])
    on(bin, "session/new", [%{id: "@", result: %{sessionId: "ses_1"}}])
    on(bin, "session/set_config_option", [%{id: "@", result: %{}}])
    %{bin: bin, work: tmp}
  end

  defp on(bin, key, lines),
    do:
      File.write!(
        Path.join(bin, "on." <> String.replace(key, "/", "_")),
        Enum.map(lines, &[JSON.encode!(Map.put(&1, :jsonrpc, "2.0")), "\n"])
      )

  defp update(update),
    do: %{method: "session/update", params: %{sessionId: "ses_1", update: update}}

  defp chunk(kind, text), do: update(%{sessionUpdate: kind, content: %{type: "text", text: text}})
  defp tool(kind, fields), do: update(Map.merge(%{sessionUpdate: kind, toolCallId: "c1"}, fields))
  defp stop(reason, id \\ 5), do: %{id: id, result: %{stopReason: reason}}

  defp permission do
    options = [%{optionId: "once", kind: "allow_once"}, %{optionId: "no", kind: "reject_once"}]

    %{
      id: 100,
      method: "session/request_permission",
      params: %{
        sessionId: "ses_1",
        toolCall: %{toolCallId: "c1", kind: "edit", rawInput: %{"path" => "a"}},
        options: options
      }
    }
  end

  defp connect(bin, work, opts \\ []),
    do:
      OpenCode.init(
        "opencode-go/glm-5.3",
        [],
        [cwd: work, program: Path.join(bin, "opencode")] ++ opts
      )

  defp ask(state, request) do
    from = make_ref()
    {:ok, actions, state} = OpenCode.request(request, from, state)
    {from, actions, state}
  end

  defp turn(state), do: ask(state, {:turn, "t1", %Helyx.Context{messages: [Message.user("hi")]}})

  defp ended?(actions),
    do: Enum.any?(actions, &match?({:event, "t1", {kind, _}} when kind in [:done, :error], &1))

  defp events(actions), do: for({:event, "t1", event} <- actions, do: event)

  defp stdin(bin),
    do:
      bin
      |> Path.join("stdin")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

  defp sent(bin, method), do: Enum.filter(stdin(bin), &(&1["method"] == method))

  defp replies(bin),
    do: Enum.filter(stdin(bin), &(&1["id"] == 100 and Map.has_key?(&1, "result")))

  defp close(state) do
    {from, [], state} = ask(state, :close)
    assert {[{:reply, ^from, :ok}], state} = pump(OpenCode, state, [], replied?(from))
    state
  end

  test "a turn streams text, thinking, and a tool call, then ends with done", %{
    bin: bin,
    work: work
  } do
    on(bin, "session/prompt", [
      chunk("agent_thought_chunk", "hmm"),
      chunk("agent_message_chunk", "Hel"),
      chunk("agent_message_chunk", "lo"),
      tool("tool_call", %{kind: "execute", title: "bash", status: "pending", rawInput: %{}}),
      tool("tool_call_update", %{status: "in_progress", rawInput: %{command: "ls"}}),
      tool("tool_call_update", %{status: "completed", rawOutput: %{output: "a\n"}}),
      stop("end_turn")
    ])

    {:ok, state} = connect(bin, work)
    {from, actions, state} = turn(state)
    {actions, state} = pump(OpenCode, state, actions, &ended?/1)

    assert {:reply, from, :ok} in actions
    stored = OpenCode.stored_id("ses_1")

    assert [
             {:resume_id, ^stored, 0},
             {:thinking_delta, "hmm"},
             {:text_delta, "Hel"},
             {:text_delta, "lo"},
             {:tool_call,
              %Message.ToolCall{id: "c1", name: "execute", arguments: %{"command" => "ls"}}},
             {:tool_result, "c1", {:ok, "a\n"}},
             {:done, %{stop_reason: :end_turn, usage: nil}}
           ] = events(actions)

    close(state)
    assert File.read!(Path.join(bin, "args")) == "acp"
    assert JSON.decode!(File.read!(Path.join(bin, "env"))) == %{"permission" => %{"*" => "allow"}}
    assert [%{"params" => %{"cwd" => ^work, "mcpServers" => []}}] = sent(bin, "session/new")

    assert [
             %{"configId" => "model", "value" => "opencode-go/glm-5.3"},
             %{"configId" => "mode", "value" => "build"}
           ] =
             Enum.map(sent(bin, "session/set_config_option"), & &1["params"])

    assert [
             %{
               "params" => %{
                 "sessionId" => "ses_1",
                 "prompt" => [%{"type" => "text", "text" => "hi"}]
               }
             }
           ] =
             sent(bin, "session/prompt")
  end

  test "under supervised mode a permission request is an approval, and allow picks allow_once",
       %{bin: bin, work: work} do
    on(bin, "session/prompt", [permission()])

    on(bin, "reply", [
      tool("tool_call_update", %{status: "completed", rawOutput: "ok"}),
      stop("end_turn")
    ])

    {:ok, state} = connect(bin, work, permission_mode: :supervised, interaction_mode: :plan)
    {_from, actions, state} = turn(state)

    {actions, state} =
      pump(
        OpenCode,
        state,
        actions,
        &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
      )

    assert [{:resume_id, _, 0}, {:tool_call, %{id: "c1", name: "edit"}}, {:approval, "100", "c1"}] =
             events(actions)

    assert JSON.decode!(File.read!(Path.join(bin, "env"))) == %{"permission" => %{"*" => "ask"}}

    assert %{"configId" => "mode", "value" => "plan"} =
             List.last(sent(bin, "session/set_config_option"))["params"]

    {from, actions, state} = ask(state, {:approval, "t1", "100", :allow})
    assert actions == [{:reply, from, :ok}]
    {actions, state} = pump(OpenCode, state, [], &ended?/1)
    assert [{:tool_result, "c1", {:ok, "ok"}}, {:done, _}] = events(actions)
    close(state)

    assert [%{"result" => %{"outcome" => %{"outcome" => "selected", "optionId" => "once"}}}] =
             replies(bin)
  end

  test "under full access a permission request is allowed at once", %{bin: bin, work: work} do
    on(bin, "session/prompt", [permission()])
    on(bin, "reply", [stop("end_turn")])

    {:ok, state} = connect(bin, work)
    {_from, actions, state} = turn(state)
    {actions, state} = pump(OpenCode, state, actions, &ended?/1)
    refute Enum.any?(events(actions), &match?({:approval, _, _}, &1))
    close(state)
    assert [%{"result" => %{"outcome" => %{"optionId" => "once"}}}] = replies(bin)
  end

  test "an interrupt settles the open permission request, then cancels the session", %{
    bin: bin,
    work: work
  } do
    on(bin, "session/prompt", [permission()])
    on(bin, "session/cancel", [stop("cancelled")])

    {:ok, state} = connect(bin, work, permission_mode: :supervised)
    {_from, actions, state} = turn(state)

    {_actions, state} =
      pump(
        OpenCode,
        state,
        actions,
        &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
      )

    {from, [], state} = ask(state, {:interrupt, "t1"})
    {actions, state} = pump(OpenCode, state, [], replied?(from))
    assert [{:event, "t1", {:error, {:opencode, "cancelled"}}}, {:reply, ^from, :ok}] = actions

    # A later answer of the settled request writes nothing.
    {_from, _actions, state} = ask(state, {:approval, "t1", "100", :allow})
    close(state)

    lines = stdin(bin)
    settled = Enum.find_index(lines, &(&1["id"] == 100))
    cancel = Enum.find_index(lines, &(&1["method"] == "session/cancel"))
    assert settled < cancel
    assert [%{"result" => %{"outcome" => %{"outcome" => "cancelled"}}}] = replies(bin)
    assert [%{"params" => %{"sessionId" => "ses_1"}}] = sent(bin, "session/cancel")
  end

  test "a close settles the open permission request", %{bin: bin, work: work} do
    on(bin, "session/prompt", [permission()])

    {:ok, state} = connect(bin, work, permission_mode: :auto_accept_edits)
    {_from, actions, state} = turn(state)

    {_actions, state} =
      pump(
        OpenCode,
        state,
        actions,
        &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
      )

    close(state)

    assert JSON.decode!(File.read!(Path.join(bin, "env"))) == %{
             "permission" => %{"*" => "ask", "edit" => "allow"}
           }

    assert [%{"result" => %{"outcome" => %{"outcome" => "cancelled"}}}] = replies(bin)
  end

  test "a resume loads the stored session and ignores its replayed history", %{
    bin: bin,
    work: work
  } do
    on(bin, "session/load", [chunk("agent_message_chunk", "old"), %{id: "@", result: %{}}])
    on(bin, "session/prompt", [chunk("agent_message_chunk", "new"), stop("end_turn")])

    {:ok, state} = connect(bin, work, resume_id: OpenCode.stored_id("ses_1"))
    {_from, actions, state} = turn(state)
    {actions, state} = pump(OpenCode, state, actions, &ended?/1)
    close(state)

    assert [{:text_delta, "new"}, {:done, _}] = events(actions)
    assert [%{"params" => %{"sessionId" => "ses_1", "cwd" => ^work}}] = sent(bin, "session/load")
    assert sent(bin, "session/new") == []
  end

  test "a lost session starts fresh and reports the history it left out", %{bin: bin, work: work} do
    on(bin, "session/load", [%{id: "@", error: %{code: -32_002, message: "not found"}}])
    on(bin, "session/prompt", [stop("end_turn", "@")])

    messages = [
      Message.user("a"),
      %Message{role: :assistant, content: [%Message.Text{text: "b"}]},
      Message.user("c")
    ]

    {:ok, state} = connect(bin, work, resume_id: OpenCode.stored_id("ses_0"))
    {_from, actions, state} = ask(state, {:turn, "t1", %Helyx.Context{messages: messages}})
    {actions, state} = pump(OpenCode, state, actions, &ended?/1)
    close(state)

    stored = OpenCode.stored_id("ses_1")
    assert [{:resume_id, ^stored, 2}, {:done, _}] = events(actions)
    assert [_] = sent(bin, "session/new")
  end

  test "status/0 reports a harness for providers.list" do
    assert %{kind: :harness, available: available, models: []} = OpenCode.status()
    assert is_boolean(available)
  end
end
