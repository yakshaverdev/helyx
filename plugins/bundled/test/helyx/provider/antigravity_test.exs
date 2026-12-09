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

  setup %{tmp_dir: tmp} do
    program = Path.join(tmp, "antigravity")
    File.write!(program, @fake)
    File.chmod!(program, 0o755)
    Helyx.Test.Hands.fake()

    on(tmp, "initialize", [
      %{id: "@", result: %{protocolVersion: 1, agentCapabilities: %{loadSession: true}}}
    ])

    on(tmp, "session/new", [
      %{
        id: "@",
        result: %{sessionId: "s1", modes: %{availableModes: [%{id: "default"}, %{id: "plan"}]}}
      }
    ])

    on(tmp, "session/set_mode", [%{id: "@", result: %{}}])
    %{dir: tmp, program: program}
  end

  defp on(dir, name, lines) do
    file =
      if String.starts_with?(name, "reply."),
        do: name,
        else: "on." <> String.replace(name, "/", "_")

    File.write!(Path.join(dir, file), Enum.map(lines, &[JSON.encode!(&1), "\n"]))
  end

  defp update(update), do: %{method: "session/update", params: %{sessionId: "s1", update: update}}
  defp ended(reason), do: %{id: "@P", result: %{stopReason: reason}}

  defp tool(status, fields \\ %{}) do
    Map.merge(
      %{
        sessionUpdate: "tool_call",
        toolCallId: "c1",
        title: "Run ls",
        kind: "execute",
        status: status,
        rawInput: %{command: "ls"}
      },
      fields
    )
  end

  defp asking do
    %{
      id: 7,
      method: "session/request_permission",
      params: %{
        sessionId: "s1",
        toolCall: %{toolCallId: "c1", title: "Run ls", kind: "execute"},
        options: [
          %{optionId: "yes", name: "Allow", kind: "allow_once"},
          %{optionId: "no", name: "Reject", kind: "reject_once"}
        ]
      }
    }
  end

  defp lines(dir) do
    dir
    |> Path.join("stdin.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  defp sent(dir, method), do: Enum.find(lines(dir), &(&1["method"] == method))

  defp answer_to(dir, id),
    do: Enum.find(lines(dir), &(&1["id"] == id and not Map.has_key?(&1, "method")))

  defp connect(ctx, opts \\ []),
    do: Antigravity.init("m", [], [cwd: ctx.dir, program: ctx.program] ++ opts)

  defp ask(state, request) do
    from = make_ref()
    {:ok, actions, state} = Antigravity.request(request, from, state)
    {from, actions, state}
  end

  defp turn(state), do: ask(state, {:turn, "t1", %Helyx.Context{messages: [Message.user("go")]}})

  defp ended?(actions),
    do: Enum.any?(actions, &match?({:event, _, {kind, _}} when kind in [:done, :error], &1))

  defp events(actions), do: for({:event, "t1", event} <- actions, do: event)

  defp close(state) do
    {from, [], state} = ask(state, :close)
    assert {[{:reply, ^from, :ok}], _state} = pump(Antigravity, state, [], replied?(from))
  end

  test "a turn streams thinking, text, and tool calls, and stores the session id", ctx do
    on(ctx.dir, "session/prompt", [
      update(%{sessionUpdate: "agent_thought_chunk", content: %{type: "text", text: "hmm"}}),
      update(%{sessionUpdate: "agent_message_chunk", content: %{type: "text", text: "Listing."}}),
      update(tool("pending")),
      update(%{
        sessionUpdate: "tool_call_update",
        toolCallId: "c1",
        status: "completed",
        content: [%{type: "content", content: %{type: "text", text: "a.txt"}}]
      }),
      update(%{sessionUpdate: "agent_message_chunk", content: %{type: "text", text: "Done."}}),
      ended("end_turn")
    ])

    {:ok, state} = connect(ctx)
    {from, actions, state} = turn(state)
    assert [{:reply, ^from, :ok} | _] = actions
    {actions, state} = pump(Antigravity, state, actions, &ended?/1)

    stored = HarnessIO.session_id("s1", ["acp"])

    assert [
             {:resume_id, ^stored, 0},
             {:thinking_delta, "hmm"},
             {:text_delta, "Listing."},
             {:tool_call,
              %Message.ToolCall{
                id: "c1",
                name: "execute",
                arguments: %{"command" => "ls", "title" => "Run ls"}
              }},
             {:tool_result, "c1", {:ok, "a.txt"}},
             {:text_delta, "Done."},
             {:done, %{stop_reason: :end_turn, usage: nil}}
           ] = events(actions)

    close(state)
    assert %{"params" => %{"protocolVersion" => 1}} = sent(ctx.dir, "initialize")
    assert %{"params" => %{"cwd" => cwd, "mcpServers" => []}} = sent(ctx.dir, "session/new")
    assert cwd == ctx.dir

    assert %{
             "params" => %{"sessionId" => "s1", "prompt" => [%{"type" => "text", "text" => "go"}]}
           } = sent(ctx.dir, "session/prompt")

    assert sent(ctx.dir, "session/set_mode") == nil
  end

  test "plan mode selects the plan session mode", ctx do
    {:ok, state} = connect(ctx, interaction_mode: :plan)
    close(state)

    assert %{"params" => %{"sessionId" => "s1", "modeId" => "plan"}} =
             sent(ctx.dir, "session/set_mode")
  end

  test "a saved resume id loads the session, and its replay is not streamed", ctx do
    on(ctx.dir, "session/load", [
      update(%{sessionUpdate: "agent_message_chunk", content: %{type: "text", text: "old"}}),
      %{id: "@", result: %{}}
    ])

    on(ctx.dir, "session/prompt", [ended("end_turn")])

    {:ok, state} = connect(ctx, resume_id: HarnessIO.session_id("s1", ["acp"]))
    {_from, actions, state} = turn(state)
    {actions, state} = pump(Antigravity, state, actions, &ended?/1)
    assert [{:done, %{stop_reason: :end_turn}}] = events(actions)
    close(state)

    assert %{"params" => %{"sessionId" => "s1"}} = sent(ctx.dir, "session/load")
    assert sent(ctx.dir, "session/new") == nil
  end

  for {decision, option} <- [allow: "yes", deny: "no"] do
    test "a supervised permission request is an approval: #{decision}", ctx do
      on(ctx.dir, "session/prompt", [update(tool("pending")), asking()])

      on(ctx.dir, "reply.7", [
        update(tool("completed", %{sessionUpdate: "tool_call_update"})),
        ended("end_turn")
      ])

      {:ok, state} = connect(ctx, permission_mode: :supervised)
      {_from, actions, state} = turn(state)

      {actions, state} =
        pump(
          Antigravity,
          state,
          actions,
          &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
        )

      assert {:approval, "7", "c1"} = List.last(events(actions))

      decision = if unquote(decision) == :allow, do: :allow, else: {:deny, "no"}
      {_from, [{:reply, _, :ok}], state} = ask(state, {:approval, "t1", "7", decision})
      {actions, state} = pump(Antigravity, state, [], &ended?/1)
      assert {:done, _} = List.last(events(actions))
      close(state)

      assert %{
               "result" => %{
                 "outcome" => %{"outcome" => "selected", "optionId" => unquote(option)}
               }
             } =
               answer_to(ctx.dir, 7)
    end
  end

  test "full access allows a permission request without asking", ctx do
    on(ctx.dir, "session/prompt", [update(tool("pending")), asking()])
    on(ctx.dir, "reply.7", [ended("end_turn")])

    {:ok, state} = connect(ctx)
    {_from, actions, state} = turn(state)
    {actions, state} = pump(Antigravity, state, actions, &ended?/1)
    refute Enum.any?(events(actions), &match?({:approval, _, _}, &1))
    close(state)
    assert %{"result" => %{"outcome" => %{"optionId" => "yes"}}} = answer_to(ctx.dir, 7)
  end

  test "an interrupt settles a pending request and cancels the turn", ctx do
    on(ctx.dir, "session/prompt", [update(tool("pending")), asking()])
    on(ctx.dir, "session/cancel", [ended("cancelled")])

    {:ok, state} = connect(ctx, permission_mode: :supervised)
    {_from, actions, state} = turn(state)

    {_actions, state} =
      pump(
        Antigravity,
        state,
        actions,
        &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
      )

    {from, [], state} = ask(state, {:interrupt, "t1"})
    {actions, state} = pump(Antigravity, state, [], replied?(from))

    assert [{:tool_result, "c1", {:error, _}}, {:error, %Helyx.ProviderError{kind: "cancelled"}}] =
             events(actions)

    close(state)

    assert %{"result" => %{"outcome" => %{"outcome" => "cancelled"}}} = answer_to(ctx.dir, 7)
    assert %{"params" => %{"sessionId" => "s1"}} = sent(ctx.dir, "session/cancel")
  end

  test "a close settles a pending request", ctx do
    on(ctx.dir, "session/prompt", [update(tool("pending")), asking()])

    {:ok, state} = connect(ctx, permission_mode: :supervised)
    {_from, actions, state} = turn(state)

    {_actions, state} =
      pump(
        Antigravity,
        state,
        actions,
        &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
      )

    close(state)

    assert %{"result" => %{"outcome" => %{"outcome" => "cancelled"}}} = answer_to(ctx.dir, 7)
  end

  test "status reports a harness with no catalog" do
    assert %{kind: :harness, available: available, models: []} = Antigravity.status()
    assert is_boolean(available)
  end
end
