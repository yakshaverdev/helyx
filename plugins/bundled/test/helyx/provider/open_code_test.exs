defmodule Helyx.Provider.OpenCodeTest do
  # A fake `opencode acp` speaks ACP JSON-RPC lines. It saves its arguments,
  # its OPENCODE_CONFIG_CONTENT, and each line it reads; for the K-th line of
  # method M (`reply` for a response) it prints `on.M.K`, or else `on.M`, with
  # the id "@" set to the line's id. The provider numbers its requests from 1:
  # initialize, session/new or session/load, the two config options, and the
  # prompt, id 5.
  # Not async: isolates and exercises host OPENCODE_CONFIG_CONTENT env merging.
  use ExUnit.Case, async: false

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

  @permission %{
    id: 100,
    method: "session/request_permission",
    params: %{
      sessionId: "ses_1",
      toolCall: %{toolCallId: "c1", kind: "edit", rawInput: %{"path" => "a"}},
      options: [%{optionId: "once", kind: "allow_once"}, %{optionId: "no", kind: "reject_once"}]
    }
  }

  setup do
    Helyx.Test.Hands.fake()
    prev = System.get_env("OPENCODE_CONFIG_CONTENT")
    System.delete_env("OPENCODE_CONFIG_CONTENT")

    on_exit(fn ->
      if prev,
        do: System.put_env("OPENCODE_CONFIG_CONTENT", prev),
        else: System.delete_env("OPENCODE_CONFIG_CONTENT")
    end)

    :ok
  end

  defp fake(tmp, name, scripts) do
    bin = Path.join(tmp, name)
    File.mkdir_p!(bin)
    exe = Path.join(bin, "opencode")
    File.write!(exe, @fake)
    File.chmod!(exe, 0o755)

    on(bin, "initialize", [
      %{id: "@", result: %{protocolVersion: 1, agentCapabilities: %{loadSession: true}}}
    ])

    on(bin, "session/new", [%{id: "@", result: %{sessionId: "ses_1"}}])

    on(bin, "session/set_config_option.1", [
      %{
        id: "@",
        result: %{
          configOptions: [
            %{id: "model", category: "model", currentValue: "opencode-go/glm-5.3"}
          ]
        }
      }
    ])

    on(bin, "session/set_config_option", [%{id: "@", result: %{}}])
    for {key, lines} <- scripts, do: on(bin, key, lines)
    bin
  end

  defp on(bin, key, lines) do
    path = Path.join(bin, "on." <> String.replace(key, "/", "_"))
    File.write!(path, Enum.map(lines, &[JSON.encode!(Map.put(&1, :jsonrpc, "2.0")), "\n"]))
  end

  defp update(u), do: %{method: "session/update", params: %{sessionId: "ses_1", update: u}}
  defp chunk(kind, text), do: update(%{sessionUpdate: kind, content: %{type: "text", text: text}})
  defp tool(kind, fields), do: update(Map.merge(%{sessionUpdate: kind, toolCallId: "c1"}, fields))
  defp stop(reason, id \\ 5), do: %{id: id, result: %{stopReason: reason}}
  defp ended?(a), do: Enum.any?(a, &match?({:event, "t1", {k, _}} when k in [:done, :error], &1))
  defp approval?(a), do: Enum.any?(a, &match?({:event, _, {:approval, _, _}}, &1))
  defp events(actions), do: for({:event, "t1", event} <- actions, do: event)
  defp env_config(bin), do: JSON.decode!(File.read!(Path.join(bin, "env")))
  defp sent_params(bin, m), do: for(%{"method" => ^m} = msg <- stdin(bin), do: msg["params"])
  defp outcomes(bin), do: for(%{"id" => 100, "result" => r} <- stdin(bin), do: r["outcome"])

  defp ask(state, request) do
    from = make_ref()
    {:ok, actions, state} = OpenCode.request(request, from, state)
    {from, actions, state}
  end

  defp start_turn(bin, work, opts, msgs \\ [Message.user("hi")]) do
    opts = [cwd: work, program: Path.join(bin, "opencode")] ++ opts
    {:ok, state} = OpenCode.init("opencode-go/glm-5.3", [], opts)
    ask(state, {:turn, "t1", %Helyx.Context{messages: msgs}})
  end

  defp run_turn(bin, work, opts \\ [], msgs \\ [Message.user("hi")]) do
    {from, actions, state} = start_turn(bin, work, opts, msgs)
    {actions, state} = pump(OpenCode, state, actions, &ended?/1)
    assert {:reply, from, :ok} in actions
    close(state)
    events(actions)
  end

  defp open_approval(work, name, opts, scripts \\ []) do
    bin = fake(work, name, [{"session/prompt", [@permission]} | scripts])
    {_from, actions, state} = start_turn(bin, work, opts)
    {actions, state} = pump(OpenCode, state, actions, &approval?/1)
    {bin, events(actions), state}
  end

  defp stdin(bin) do
    bin
    |> Path.join("stdin")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  defp close(state) do
    {from, [], state} = ask(state, :close)
    assert {[{:reply, ^from, :ok}], _state} = pump(OpenCode, state, [], replied?(from))
  end

  test "turn streams thinking, text, and tool call, checks wire, and status", %{tmp_dir: work} do
    core = :"oc_cmd_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Helyx.Provider.Fake]})
    start_supervised!({Helyx.Transport.WebSocket, core: core, port: 0})

    avail =
      update(%{
        sessionUpdate: "available_commands_update",
        availableCommands: [
          %{name: "plan", description: "Switch to plan", input: %{hint: "<goal>"}}
        ]
      })

    prompt = [
      chunk("agent_thought_chunk", "hmm"),
      chunk("agent_message_chunk", "Hel"),
      chunk("agent_message_chunk", "lo"),
      tool("tool_call", %{kind: "execute", title: "bash", status: "pending", rawInput: %{}}),
      tool("tool_call_update", %{status: "in_progress", rawInput: %{command: "ls"}}),
      tool("tool_call_update", %{status: "completed", rawOutput: %{output: "a\n"}}),
      stop("end_turn")
    ]

    bin =
      fake(work, "stream", [
        # Advertise commands BEFORE the session/new response arrives to verify buffering.
        {"session/new", [avail, %{id: "@", result: %{sessionId: "ses_1"}}]},
        {"session/prompt", prompt}
      ])

    stored = OpenCode.stored_id("ses_1")

    call = %Message.ToolCall{
      id: "c1",
      name: "execute",
      arguments: %{"command" => "ls", "title" => "bash"}
    }

    assert [
             {:resume_id, ^stored, 0},
             {:thinking_delta, "hmm"},
             {:text_delta, "Hel"},
             {:text_delta, "lo"},
             {:tool_call, ^call},
             {:tool_result, "c1", {:ok, "a\n"}},
             {:done, %{stop_reason: :end_turn, usage: nil}}
           ] = run_turn(bin, work, core: core)

    assert Helyx.SlashCommands.cached(core, "opencode", work) == [
             %{
               "name" => "plan",
               "description" => "Switch to plan",
               "hint" => "<goal>",
               "source" => "harness"
             }
           ]

    assert File.read!(Path.join(bin, "args")) == "acp"
    assert env_config(bin) == %{"permission" => %{"*" => "allow"}}
    assert [%{"cwd" => ^work, "mcpServers" => []}] = sent_params(bin, "session/new")

    assert [
             %{"configId" => "model", "value" => "opencode-go/glm-5.3"},
             %{"configId" => "mode", "value" => "build"}
           ] = sent_params(bin, "session/set_config_option")

    assert [%{"sessionId" => "ses_1", "prompt" => [%{"type" => "text", "text" => "hi"}]}] =
             sent_params(bin, "session/prompt")

    assert %{kind: :harness, available: available, models: []} = OpenCode.status()
    assert is_boolean(available)
  end

  test "permissions: supervised/plan, full access, interrupt, and close", %{tmp_dir: work} do
    reply = [tool("tool_call_update", %{status: "completed", rawOutput: "ok"}), stop("end_turn")]
    opts = [permission_mode: :supervised, interaction_mode: :plan]
    {bin, ev, state} = open_approval(work, "sup", opts, [{"reply", reply}])
    assert [{:resume_id, _, 0}, {:tool_call, call}, {:approval, "100", "c1"}] = ev
    assert %{id: "c1", name: "edit"} = call
    assert env_config(bin) == %{"permission" => %{"*" => "ask", "edit" => "deny"}}

    # Plan mode under full_access and auto_accept_edits must explicitly deny edits.
    for {name, perm, expected} <- [
          {"plan_full", :full_access, %{"*" => "allow", "edit" => "deny"}},
          {"plan_edits", :auto_accept_edits, %{"*" => "ask", "edit" => "deny"}}
        ] do
      pbin = fake(work, name, [{"session/prompt", [stop("end_turn")]}])

      assert [{:resume_id, _, 0}, {:done, _}] =
               run_turn(pbin, work, permission_mode: perm, interaction_mode: :plan)

      assert env_config(pbin) == %{"permission" => expected}
    end

    assert %{"configId" => "mode", "value" => "plan"} =
             List.last(sent_params(bin, "session/set_config_option"))

    {from, actions, state} = ask(state, {:approval, "t1", "100", :allow})
    assert actions == [{:reply, from, :ok}]
    {actions, state} = pump(OpenCode, state, [], &ended?/1)
    assert [{:tool_result, "c1", {:ok, "ok"}}, {:done, _}] = events(actions)
    close(state)
    assert [%{"outcome" => "selected", "optionId" => "once"}] = outcomes(bin)

    full = fake(work, "full", [{"session/prompt", [@permission]}, {"reply", [stop("end_turn")]}])
    refute Enum.any?(run_turn(full, work), &match?({:approval, _, _}, &1))
    assert [%{"optionId" => "once"}] = outcomes(full)

    intr_scripts = [{"session/cancel", [stop("cancelled")]}]
    {intr, _ev, state} = open_approval(work, "intr", [permission_mode: :supervised], intr_scripts)
    {from, [], state} = ask(state, {:interrupt, "t1"})
    {actions, state} = pump(OpenCode, state, [], replied?(from))

    assert [
             {:event, "t1", {:tool_result, "c1", {:error, "not completed"}}},
             {:event, "t1",
              {:error, %Helyx.ProviderError{provider: "opencode", kind: "cancelled"}}},
             {:reply, ^from, :ok}
           ] = actions

    # A later answer of the settled request writes nothing.
    {_from, _actions, state} = ask(state, {:approval, "t1", "100", :allow})
    close(state)

    lines = stdin(intr)
    settled = Enum.find_index(lines, &(&1["id"] == 100))
    cancel = Enum.find_index(lines, &(&1["method"] == "session/cancel"))
    assert settled < cancel
    assert [%{"outcome" => "cancelled"}] = outcomes(intr)
    assert [%{"sessionId" => "ses_1"}] = sent_params(intr, "session/cancel")

    {edit, _ev, state} = open_approval(work, "close_edit", permission_mode: :auto_accept_edits)
    close(state)
    assert env_config(edit) == %{"permission" => %{"*" => "ask", "edit" => "allow"}}
    assert [%{"outcome" => "cancelled"}] = outcomes(edit)
  end

  test "resume loads session without replay and starts fresh when lost", %{tmp_dir: work} do
    bin =
      fake(work, "resume", [
        {"session/load", [chunk("agent_message_chunk", "old"), %{id: "@", result: %{}}]},
        {"session/prompt", [chunk("agent_message_chunk", "new"), stop("end_turn")]}
      ])

    assert [{:text_delta, "new"}, {:done, _}] =
             run_turn(bin, work, resume_id: OpenCode.stored_id("ses_1"))

    assert [%{"sessionId" => "ses_1", "cwd" => ^work}] = sent_params(bin, "session/load")
    assert sent_params(bin, "session/new") == []

    lost =
      fake(work, "lost", [
        {"session/load", [%{id: "@", error: %{code: -32_002, message: "not found"}}]},
        {"session/prompt", [stop("end_turn", "@")]}
      ])

    msgs = [
      Message.user("a"),
      %Message{role: :assistant, content: [%Message.Text{text: "b"}]},
      Message.user("c")
    ]

    stored = OpenCode.stored_id("ses_1")

    assert [{:resume_id, ^stored, 0}, {:done, _}] =
             run_turn(lost, work, [resume_id: OpenCode.stored_id("ses_0")], msgs)

    assert [_] = sent_params(lost, "session/new")

    assert [%{"prompt" => [%{"text" => history_text}, %{"text" => "c"}]}] =
             sent_params(lost, "session/prompt")

    assert history_text =~ "<conversation-history>"
    assert history_text =~ "User:\na"
    assert history_text =~ "Assistant:\nb"

    # Replay byte budget accounts for framing and JSON encoding overhead (400,000-byte limit):
    # exact 400,000-byte block passes with cut 0; framing and quote-escaping overflows cut.
    exact = fake(work, "exact_limit", [{"session/prompt", [stop("end_turn", "@")]}])

    exact_msgs = [
      Message.user(String.duplicate("a", 399_902)),
      %Message{role: :assistant, content: [%Message.Text{text: "b"}]},
      Message.user("next")
    ]

    assert [{:resume_id, ^stored, 0}, {:done, _}] = run_turn(exact, work, [], exact_msgs)

    assert [%{"prompt" => [exact_block, %{"text" => "next"}]}] =
             sent_params(exact, "session/prompt")

    assert byte_size(JSON.encode!(exact_block)) == 400_000

    for {name, body} <- [
          {"framing_over", String.duplicate("a", 399_950)},
          {"escaped_over", String.duplicate("\"", 210_000)}
        ] do
      capped = fake(work, name, [{"session/prompt", [stop("end_turn", "@")]}])

      big_msgs = [
        Message.user(body),
        %Message{role: :assistant, content: [%Message.Text{text: "reply"}]},
        Message.user("next")
      ]

      assert [{:resume_id, ^stored, cut}, {:done, _}] = run_turn(capped, work, [], big_msgs)
      assert cut >= 1

      [%{"prompt" => blocks}] = sent_params(capped, "session/prompt")

      case blocks do
        [history_block, %{"text" => "next"}] ->
          assert byte_size(JSON.encode!(history_block)) <= 400_000

        [%{"text" => "next"}] ->
          :ok
      end
    end
  end

  test "merges permission into existing OPENCODE_CONFIG_CONTENT without clobbering user keys",
       %{tmp_dir: work} do
    # Host env: preserves non-permission keys while stripping global/agent permission overrides.
    System.put_env(
      "OPENCODE_CONFIG_CONTENT",
      JSON.encode!(%{
        theme: "dark",
        permission: %{"*" => "allow"},
        permissions: [%{action: "*", resource: "*", effect: "allow"}],
        agent: %{build: %{model: "m1", permission: %{"bash" => "allow"}, tools: %{bash: true}}},
        agents: %{build: %{permissions: [%{action: "*", resource: "*", effect: "allow"}]}},
        mode: %{build: %{permission: %{"*" => "allow"}, tools: %{bash: true}}}
      })
    )

    host_bin = fake(work, "host_merge", [{"session/prompt", [stop("end_turn")]}])

    assert [{:resume_id, _, 0}, {:done, _}] =
             run_turn(host_bin, work, permission_mode: :supervised)

    assert env_config(host_bin) == %{
             "theme" => "dark",
             "permission" => %{"*" => "ask"},
             "agent" => %{"build" => %{"model" => "m1"}},
             "agents" => %{"build" => %{}},
             "mode" => %{"build" => %{}}
           }

    # :auto leaves user OPENCODE_CONFIG_CONTENT (including permission rules) untouched.
    auto_bin = fake(work, "auto_keep", [{"session/prompt", [stop("end_turn")]}])
    assert [{:resume_id, _, 0}, {:done, _}] = run_turn(auto_bin, work, permission_mode: :auto)

    assert %{
             "theme" => "dark",
             "permission" => %{"*" => "allow"},
             "permissions" => [%{"effect" => "allow"}]
           } = env_config(auto_bin)

    # Explicit :env option overrides host env, merges cleanly, and invalid/non-object JSON falls back.
    opt_bin = fake(work, "opt_merge", [{"session/prompt", [stop("end_turn")]}])

    assert [{:resume_id, _, 0}, {:done, _}] =
             run_turn(opt_bin, work,
               permission_mode: :auto_accept_edits,
               env: %{"OPENCODE_CONFIG_CONTENT" => JSON.encode!(%{share: "disabled"})}
             )

    assert env_config(opt_bin) == %{
             "share" => "disabled",
             "permission" => %{"*" => "ask", "edit" => "allow"}
           }

    for {name, raw} <- [{"bad_json", "not-json"}, {"non_object", "[]"}] do
      bin = fake(work, name, [{"session/prompt", [stop("end_turn")]}])

      assert [{:resume_id, _, 0}, {:done, _}] =
               run_turn(bin, work,
                 permission_mode: :supervised,
                 env: %{"OPENCODE_CONFIG_CONTENT" => raw}
               )

      assert env_config(bin) == %{"permission" => %{"*" => "ask"}}
    end
  end

  test "ACP joins single matching Helyx MCP call and marks unjoined/incomplete parallel calls :unjoined",
       %{tmp_dir: work} do
    # 1. Single open call with matching rawInput joins cleanly to its toolCallId.
    open1 =
      update(%{
        sessionUpdate: "tool_call",
        toolCallId: "acp_1",
        title: "helyx_probe",
        kind: "other",
        status: "in_progress",
        rawInput: %{"n" => 1}
      })

    done1 =
      update(%{
        sessionUpdate: "tool_call_update",
        toolCallId: "acp_1",
        status: "completed",
        rawOutput: "ok"
      })

    bin1 = fake(work, "acp_mcp_join", [{"session/prompt", [open1]}])
    {_from, actions, state1} = start_turn(bin1, work, [])

    {actions, state1} =
      pump(OpenCode, state1, actions, fn a ->
        Enum.any?(a, &match?({:event, "t1", {:tool_call, %{id: "acp_1"}}}, &1))
      end)

    assert Enum.any?(actions, &match?({:event, "t1", {:tool_call, %{id: "acp_1"}}}, &1))

    # Mismatched args do not join; matching args join with origin_call_id "acp_1".
    ref_bad = make_ref()

    {:ok, bad_actions, _} =
      OpenCode.info({:mcp_call, self(), ref_bad, "probe", %{"n" => 2}}, state1)

    assert Enum.any?(bad_actions, &match?({:event, "t1", {:mcp_call_open, "acp_1"}}, &1))

    ref_ok = make_ref()

    {:ok, ok_actions, state1} =
      OpenCode.info({:mcp_call, self(), ref_ok, "probe", %{"n" => 1}}, state1)

    assert [{:event, "t1", {:tool_request, req_id, "probe", %{"n" => 1}, "acp_1"}}] = ok_actions

    {_from, [{:reply, _, :ok}], state1} =
      ask(state1, {:tool_result, "t1", req_id, "m:0", {:ok, "ok"}})

    assert_received {^ref_ok, {:ok, "ok"}}

    # Echoing completed update emits normal 3-tuple (joined, not :unjoined).
    {:ok, close_actions, state1} =
      OpenCode.info({state1.stream.port, {:data, JSON.encode!(done1) <> "\n"}}, state1)

    assert [{:event, "t1", {:tool_result, "acp_1", {:ok, "ok"}}}] = close_actions
    close(state1)

    # 2. Two parallel open calls with identical args stay unjoined and emit :unjoined on "not completed".
    open_a =
      update(%{
        sessionUpdate: "tool_call",
        toolCallId: "acp_a",
        title: "helyx_probe",
        kind: "other",
        status: "in_progress",
        rawInput: %{"n" => 1}
      })

    open_b =
      update(%{
        sessionUpdate: "tool_call",
        toolCallId: "acp_b",
        title: "helyx_probe",
        kind: "other",
        status: "in_progress",
        rawInput: %{"n" => 1}
      })

    bin2 = fake(work, "acp_mcp_parallel", [{"session/prompt", [open_a, open_b]}])
    {_from, actions2, state2} = start_turn(bin2, work, [])

    {_actions2, state2} =
      pump(OpenCode, state2, actions2, fn a ->
        Enum.any?(a, &match?({:event, "t1", {:tool_call, %{id: "acp_b"}}}, &1))
      end)

    ref_p = make_ref()

    {:ok, p_actions, state2} =
      OpenCode.info({:mcp_call, self(), ref_p, "probe", %{"n" => 1}}, state2)

    assert Enum.any?(p_actions, &match?({:event, "t1", {:mcp_call_open, "acp_a"}}, &1))
    assert Enum.any?(p_actions, &match?({:event, "t1", {:mcp_call_open, "acp_b"}}, &1))

    assert Enum.any?(
             p_actions,
             &match?({:event, "t1", {:tool_request, _, "probe", %{"n" => 1}, :unjoined}}, &1)
           )

    # Prompt ends while both calls are still open -> both close as :unjoined!
    prompt_rpc_id = elem(state2.phase, 2)
    end_line = JSON.encode!(stop("end_turn", prompt_rpc_id)) <> "\n"

    {:ok, end_actions, state2} =
      OpenCode.info({state2.stream.port, {:data, end_line}}, state2)

    unjoined_ids =
      for {:event, "t1", {:tool_result, id, :unjoined, {:error, "not completed"}}} <- end_actions,
          do: id

    assert Enum.sort(unjoined_ids) == ["acp_a", "acp_b"]
    close(state2)

    # 3. Pending ACP call followed by unjoined /mcp emits :mcp_call_open right AFTER :tool_call when opened.
    pending_call =
      update(%{
        sessionUpdate: "tool_call",
        toolCallId: "acp_pend",
        title: "helyx_probe",
        kind: "other",
        status: "pending",
        rawInput: %{}
      })

    open_pend =
      update(%{
        sessionUpdate: "tool_call_update",
        toolCallId: "acp_pend",
        status: "in_progress",
        rawInput: %{"n" => 1}
      })

    bin3 = fake(work, "acp_mcp_pending", [])
    {_from, actions3, state3} = start_turn(bin3, work, [])

    {_actions3, state3} =
      pump(OpenCode, state3, actions3, fn a ->
        Enum.any?(a, &match?({:event, "t1", {:resume_id, _, _}}, &1))
      end)

    {:ok, [], state3} =
      OpenCode.info({state3.stream.port, {:data, JSON.encode!(pending_call) <> "\n"}}, state3)

    ref_pend = make_ref()

    {:ok, pend_req_actions, state3} =
      OpenCode.info({:mcp_call, self(), ref_pend, "probe", %{"n" => 1}}, state3)

    # While still pending, no premature :mcp_call_open is emitted.
    refute Enum.any?(pend_req_actions, &match?({:event, "t1", {:mcp_call_open, _}}, &1))

    # When the pending call opens, :mcp_call_open is emitted directly after :tool_call.
    {:ok, open_pend_actions, state3} =
      OpenCode.info({state3.stream.port, {:data, JSON.encode!(open_pend) <> "\n"}}, state3)

    assert [
             {:event, "t1", {:tool_call, %{id: "acp_pend"}}},
             {:event, "t1", {:mcp_call_open, "acp_pend"}}
           ] = open_pend_actions

    close(state3)
  end
end
