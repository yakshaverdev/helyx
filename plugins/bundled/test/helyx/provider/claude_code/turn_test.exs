defmodule Helyx.Provider.ClaudeCode.TurnTest do
  # Turns in a session: the start, the transcript, the stored id, a resume,
  # a lost session, a switch of model, an abort, and an error result.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.Events
  import Helyx.Test.OSHelpers

  alias Helyx.{Context, HarnessIO, Message, Session, Usage}
  alias Helyx.Provider.{ClaudeCode, ClaudeCode.Turn, Fake}
  alias Helyx.Test.{HarnessDriver, SessionFile}

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  # Waits for the `message_update` of a tool call.
  defp until_tool_call do
    case List.last(collect_until(:message_update)) do
      %{data: %{tool_call: _}} -> :ok
      _ -> until_tool_call()
    end
  end

  defp say(text), do: [delta(text), assistant(%{type: "text", text: text})]
  defp turn_end(events), do: of_type(events, :turn_end)

  defp run_direct_closed(messages, work) do
    {_from, actions, state} =
      request(harness(work), {:turn, "t1", %Context{messages: messages}})

    {actions, state} = HarnessDriver.pump(ClaudeCode, state, actions, &ended?/1)
    closed(state)
    events_of(actions)
  end

  defp error_result(subtype, extra \\ %{}) do
    %{type: "result", subtype: subtype, is_error: true, num_turns: 1, queued_turn_count: 0}
    |> Map.merge(extra)
    |> j()
  end

  test "unit contracts: failed-start cap, stored resume ids, and tool-result content",
       %{work: work} do
    # A path of 3,200 bytes: the watchdog's text repeats it, so the text is over the cut.
    missing = Path.join([work | List.duplicate(String.duplicate("d", 200), 16)])
    {:ok, state} = ClaudeCode.init("m", [], cwd: missing)

    assert {_from, [{:reply, _, {:error, {:not_started, text}}}], _state} =
             request(state, {:turn, "t1", %Context{messages: [Message.user("x")]}})

    assert byte_size(text) == 2_000

    usage = %Usage{cost: 0.1}
    resumed = harness(work, resume_id: stored(sid()), resume_usage: usage)
    assert {resumed.resume, resumed.meter.mark} == {sid(), 0.1}

    for other <- [sid(), sid() <> "#0000000000000000"] do
      fresh = harness(work, resume_id: other, resume_usage: usage)
      assert fresh.resume == nil, other
      assert fresh.meter == harness(work).meter, other
    end

    results_of =
      &Turn.results([%{"type" => "tool_result", "tool_use_id" => "t", "content" => &1}])

    # Already-joined Helyx MCP call_id does not emit :mcp_call_open when assistant arrives later,
    # and consume_results clears the joined ID so a later unjoined reuse emits :mcp_call_open and :unjoined.
    joined_turn = Turn.note_joined_mcp(%Turn{}, "t_pre")

    {pre_events, joined_turn} =
      Turn.assistant(
        [%{"type" => "tool_use", "id" => "t_pre", "name" => "mcp__helyx__probe", "input" => %{}}],
        joined_turn
      )

    assert [{:tool_call, %{id: "t_pre"}}] = pre_events

    {[{:tool_result, "t_pre", {:ok, "done"}}], cleared_turn} =
      Turn.consume_results(
        [%{"type" => "tool_result", "tool_use_id" => "t_pre", "content" => "done"}],
        joined_turn
      )

    {reuse_events, cleared_turn} =
      Turn.assistant(
        [%{"type" => "tool_use", "id" => "t_pre", "name" => "mcp__helyx__probe", "input" => %{}}],
        cleared_turn
      )

    assert [{:tool_call, %{id: "t_pre"}}, {:mcp_call_open, "t_pre"}] = reuse_events

    assert {[{:tool_result, "t_pre", :unjoined, {:ok, "second"}}], _} =
             Turn.consume_results(
               [%{"type" => "tool_result", "tool_use_id" => "t_pre", "content" => "second"}],
               cleared_turn
             )

    blocks = [%{"type" => "text", "text" => "alpha"}, %{"type" => "image", "source" => %{}}]
    assert [{:tool_result, "t", {:ok, "alpha\n[image]"}}] = results_of.(blocks)

    for bad <- [17, nil, [17], [%{"type" => "text", "text" => 17}], [%{"text" => "a"}]] do
      assert_raise FunctionClauseError, fn -> results_of.(bad) end
    end
  end

  test "turn lifecycle: transcript, control refusals, multi-turn reuse, eof close, and resume",
       %{bin: bin} = ctx do
    ctrl = &j(%{type: "control_request", request_id: &1, request: &2})
    ask = ctrl.("p1", %{subtype: "can_use_tool", tool_name: "Bash", input: %{command: "ls"}})
    other = ctrl.("p2", %{subtype: "elicitation"})
    call_lines = [tool_use("toolu_01", %{"command" => "ls"}), tool_result("toolu_01", "a.txt")]
    turn1 = [ask, other | begin()] ++ say("I will list.") ++ call_lines ++ say("One file.")
    turn(bin, 1, 1, turn1 ++ [result("One file.", 2)])
    turn(bin, 1, 2, reply("Again."))
    File.write!(Path.join(bin, "eof.1"), ~s(echo eof > "$d/eof"\n))
    turn(bin, 2, 1, reply("Back."))

    session = start(ctx)
    events = prompt(session, "list the files")

    assert [%{provider: "claude-code", resume_id: id, lost: false, cut: 0}] =
             of_type(events, :resume_id)

    assert id == stored(bare(id))
    argv = args(bin, 1)
    present = ["--session-id=#{bare(id)}", "--permission-mode=bypassPermissions", "--model=haiku"]

    absent =
      ~w(--permission-prompt-tool=stdio --tools= --strict-mcp-config) ++
        ~w(--disable-slash-commands -p)

    for flag <- present, do: assert(flag in argv, flag)
    for flag <- absent, do: refute(flag in argv, flag)
    refute resume_flag?(bin, 1)

    call = %Message.ToolCall{id: "toolu_01", name: "Bash", arguments: %{"command" => "ls"}}

    assert [
             %Message{role: :user},
             %Message{role: :assistant, stop_reason: :tool_use, model: "claude-code/haiku"} =
               first,
             %Message{role: :assistant, stop_reason: :end_turn} = last
           ] = messages(events)

    assert first.content == [%Message.Text{text: "I will list."}, call]
    assert last.content == [%Message.Text{text: "One file."}]

    assert [%{message: %Message{role: :tool_result, tool_call_id: "toolu_01", is_error: false}}] =
             of_type(events, :tool_execution_end)

    assert [%{outcome: :done}] = turn_end(events)

    events2 = prompt(session, "again")
    assert programs(bin) == "1"
    assert of_type(events2, :resume_id) == []
    assert Message.text(List.last(messages(events2))) == "Again."

    # The close waits for the exit, so the program read every line and saw EOF.
    SessionFile.stop(session)
    assert File.read!(Path.join(bin, "eof")) == "eof\n"

    assert [
             %{"type" => "user", "uuid" => uuid, "message" => %{"content" => [u1]}},
             %{"type" => "control_response", "response" => p1},
             %{"type" => "control_response", "response" => p2},
             %{"message" => %{"content" => [%{"text" => "again"}]}}
           ] = stdin(bin, 1)

    assert u1["text"] == "list the files"
    assert uuid =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
    assert %{"subtype" => "success", "request_id" => "p1", "response" => r1} = p1
    assert r1["behavior"] == "deny"
    assert %{"subtype" => "error", "request_id" => "p2"} = p2

    assert {:ok, %{resume_ids: %{"claude-code" => {^id, 0, nil}}}} =
             SessionFile.resume(ctx.sessions, ctx.work)

    prompt(resume(ctx), "back")
    assert "--resume=#{bare(id)}" in args(bin, 2)
    assert [%{"message" => %{"content" => [%{"text" => "back"}]}}] = stdin(bin, 2)
  end

  test "a lost harness session starts a fresh program with the transcript replayed",
       %{bin: bin} = ctx do
    turn(bin, 1, 1, reply("Hi."))
    script(bin, "start.2", [lost(sid())], "exit 1\n")
    turn(bin, 3, 1, [init(), replayed() | reply("Fresh.")])

    session = start(ctx)
    [%{resume_id: old}] = of_type(prompt(session, "hello"), :resume_id)
    SessionFile.stop(session)

    events = prompt(resume(ctx), "again")
    assert "--resume=#{bare(old)}" in args(bin, 2)
    refute resume_flag?(bin, 3)

    assert [
             %{"type" => "user", "shouldQuery" => false, "message" => %{"content" => [u1]}},
             %{"type" => "assistant", "message" => %{"content" => [a1]}},
             %{"type" => "user", "message" => %{"content" => [u2]}} = prompt_line
           ] = stdin(bin, 3)

    assert {u1["text"], u2["text"]} == {"hello", "again"}
    assert a1 == %{"type" => "text", "text" => "Hi."}
    refute Map.has_key?(prompt_line, "shouldQuery")
    assert [%{resume_id: fresh, lost: true, cut: 0}] = of_type(events, :resume_id)
    assert fresh != old
    assert "--session-id=#{bare(fresh)}" in args(bin, 3)

    assert [%Message{role: :user}, %Message{content: [%Message.Text{text: "Fresh."}]}] =
             messages(events)

    assert {:ok, %{resume_ids: %{"claude-code" => {^fresh, 1, nil}}}} =
             SessionFile.resume(ctx.sessions, ctx.work)
  end

  test "a fresh session aborted before its first message is not resumed after a restart",
       %{bin: bin} = ctx do
    turn(bin, 1, 1, begin() ++ [delta("so far")])
    script(bin, "ctl.1", [interrupted(), aborted()])
    turn(bin, 2, 1, reply("Fresh."))

    session = start(ctx)
    :ok = Session.prompt(session, "hello")
    collect_until(:message_update)
    :ok = Session.abort(session)
    collect_until(:turn_end)
    SessionFile.stop(session)

    prompt(resume(ctx), "last")
    assert programs(bin) == "2"
    refute resume_flag?(bin, 2)
    assert %{"message" => %{"content" => [%{"text" => "hello"} | _]}} = hd(stdin(bin, 2))
  end

  # 4.2 of the simplification review: a replace of each character outside
  # `[a-zA-Z0-9_-]` gave `a.b` and `a:b` the one id `a_b`.
  test "switching to claude-code replays history and keeps colliding tool-call ids distinct",
       %{bin: bin} = ctx do
    calls = [
      %Message.ToolCall{id: "a.b", name: "read", arguments: %{"path" => "a"}},
      %Message.ToolCall{id: "a:b", name: "read", arguments: %{}}
    ]

    :ok = Fake.script(ctx.core, "m", [calls, ["Read it."]])
    turn(bin, 1, 1, reply("Done."))

    session = start(ctx, "fake/m")
    prompt(session, "read a")
    :ok = Session.set_model(session, "claude-code/haiku")
    events = prompt(session, "and now?")
    refute resume_flag?(bin, 1)

    assert [
             %{"shouldQuery" => false, "message" => %{"content" => [%{"text" => "read a"}]}},
             %{"type" => "assistant", "message" => %{"content" => [use1, use2]}},
             %{"shouldQuery" => false, "message" => %{"content" => [res1, res2]}},
             %{"type" => "assistant", "message" => %{"content" => [%{"text" => "Read it."}]}},
             %{"message" => %{"content" => [%{"text" => "and now?"}]}}
           ] = stdin(bin, 1)

    {id1, id2} = {HarnessIO.wire_id("a.b"), HarnessIO.wire_id("a:b")}
    assert {"h_" <> _, "h_" <> _} = {id1, id2}
    assert id1 != id2

    assert %{"type" => "tool_use", "id" => ^id1, "name" => "read", "input" => %{"path" => "a"}} =
             use1

    assert %{"type" => "tool_use", "id" => ^id2, "name" => "read", "input" => %{}} = use2
    assert %{"type" => "tool_result", "tool_use_id" => ^id1, "is_error" => true} = res1
    assert %{"type" => "tool_result", "tool_use_id" => ^id2, "is_error" => true} = res2
    assert [%{lost: false, cut: 0}] = of_type(events, :resume_id)
  end

  test "abort interrupts with cancel_queued and runs the next turn in the same program",
       %{bin: bin} = ctx do
    call = tool_use("toolu_01", %{"command" => "sleep 20"})
    turn(bin, 1, 1, begin() ++ [delta("so far"), call])
    script(bin, "ctl.1", [interrupted(), tool_result("toolu_01", "interrupted"), aborted()])
    turn(bin, 1, 2, reply("Next."))

    session = start(ctx)
    :ok = Session.prompt(session, "sleep")
    until_tool_call()
    :ok = Session.abort(session)
    assert [%{outcome: :aborted}] = turn_end(collect_until(:turn_end))

    # The message with the call and its `aborted` result joined.
    transcript = :sys.get_state(Session.pid(session)).transcript
    assert [:user, :assistant, :tool_result] = Enum.map(transcript, & &1.role)
    assert Message.text(List.last(transcript)) == "aborted"
    assert [%{outcome: :done}] = turn_end(prompt(session, "next"))
    assert programs(bin) == "1"

    assert [
             %{"type" => "user"},
             %{
               "type" => "control_request",
               "request_id" => "interrupt_" <> _,
               "request" => %{"subtype" => "interrupt", "cancel_queued" => true}
             },
             # The abort kept the message with the call and its `aborted`
             # result, so the program gets only the new prompt.
             %{"type" => "user", "message" => %{"content" => [%{"text" => "next"}]}}
           ] = stdin(bin, 1)
  end

  # The program marks the TERM and then ignores it, so only the KILL
  # after the grace ends it. A stop that sent end of input first would
  # end its read loop and run `eof.1`.
  @tag :slow
  test "abort with queued work stops the program with TERM after a 5,000 ms grace and no EOF",
       %{bin: bin} = ctx do
    pidfile = Path.join(bin, "pid")

    File.write!(
      Path.join(bin, "start.1"),
      ~s(echo $$ > "#{pidfile}"\ntrap 'echo term > "$d/term"; while :; do sleep 1; done' TERM\n)
    )

    turn(bin, 1, 1, reply("Hi."))
    turn(bin, 1, 2, begin() ++ [delta("so far")])
    script(bin, "ctl.1", [interrupted(["q1"])])
    File.write!(Path.join(bin, "eof.1"), ~s(echo eof > "$d/eof"\n))
    turn(bin, 2, 1, reply("Next."))

    session = start(ctx)
    prompt(session, "hello")
    :ok = Session.prompt(session, "wait")
    collect_until(:message_update)
    pid = wait_for_pid(pidfile)

    started = System.monotonic_time(:millisecond)
    :ok = Session.abort(session)
    assert System.monotonic_time(:millisecond) - started >= 5_000
    refute os_alive?(pid)
    assert File.read!(Path.join(bin, "term")) == "term\n"
    refute File.exists?(Path.join(bin, "eof"))
    collect_until(:turn_end)

    assert [%{outcome: :done}] = turn_end(prompt(session, "next"))
    # The abort cut the text-only partial, so the next turn replays.
    refute resume_flag?(bin, 2)
  end

  @tag :capture_log
  test "a tool-result contract break stops the provider and fails the turn; the session goes on",
       %{bin: bin} = ctx do
    turn(bin, 1, 1, begin() ++ [tool_use("toolu_01", %{}), tool_result("toolu_01", 17)])
    turn(bin, 2, 1, reply("Next."))

    session = start(ctx)

    assert [%{outcome: :error, error: "no function clause matches"}] =
             turn_end(prompt(session, "go"))

    assert [%{outcome: :done}] = turn_end(prompt(session, "next"))
  end

  test "direct turn results handle zero model turns and wire stop reasons",
       %{bin: bin, work: work} do
    turn(bin, 1, 1, begin() ++ [result("", 0)])
    assert [{:resume_id, _id, 0}, {:done, _}] = run_direct_closed([Message.user("hi")], work)

    stops = [{"max_tokens", :max_tokens}, {"refusal", :refused}]

    for {{wire, stop}, n} <- Enum.with_index(stops, 2) do
      lines = List.update_at(reply("partial"), -1, &String.replace(&1, "end_turn", wire))
      turn(bin, n, 1, lines)
      events = run_direct_closed([Message.user("hi")], work)
      assert match?({:done, %{stop_reason: ^stop}}, List.last(events)), wire
    end
  end

  # The run of 2026-10-17 at the usage limit: the user text is the
  # provider id and the program's text. The log holds the kind of the
  # reason only, not the reply text.
  test "error results format text, abort dangling tool calls, redact logs, and keep the program",
       %{bin: bin} = ctx do
    limit = "You've hit your session limit · resets 1am (Asia/Makassar)"
    max_err = error_result("error_max_turns", %{num_turns: 3, errors: ["too many"]})
    calls = [tool_use("toolu_a", %{}), tool_use("toolu_b", %{}), tool_result("toolu_a", "done")]
    turn(bin, 1, 1, begin() ++ [error_result("success", %{result: limit})])
    turn(bin, 1, 2, begin() ++ calls ++ [max_err])
    turn(bin, 1, 3, begin() ++ [error_result("error_during_execution")])
    turn(bin, 1, 4, reply("Next."))

    session = start(ctx)
    {limit_events, log} = ExUnit.CaptureLog.with_log(fn -> prompt(session, "limit") end)
    expected_limit = "claude-code: " <> limit
    assert [%{outcome: :error, error: ^expected_limit}] = turn_end(limit_events)
    assert log =~ "turn failed: Helyx.ProviderError\n"
    refute log =~ limit

    tool_events = prompt(session, "go")
    assert [%{outcome: :error, error: "claude-code: too many"}] = turn_end(tool_events)

    assert [
             %{message: %Message{tool_call_id: "toolu_a", is_error: false}},
             %{message: %Message{tool_call_id: "toolu_b", is_error: true} = aborted}
           ] = of_type(tool_events, :tool_execution_end)

    assert Message.text(aborted) == "aborted"

    assert [%{outcome: :error, error: ~s({:claude_code, "error_during_execution", ""})}] =
             turn_end(prompt(session, "empty"))

    assert [%{outcome: :done}] = turn_end(prompt(session, "next"))
    assert programs(bin) == "1"
  end

  test "dropped sub-agent activity lines keep an unattended turn alive past turn inactivity",
       %{bin: bin, work: work, tmp_dir: tmp} do
    sub =
      assistant(%{type: "text", text: "working"})
      |> JSON.decode!()
      |> Map.put("parent_tool_use_id", "toolu_parent")
      |> j()

    finish = say("Sub-agent done.") ++ [result("Sub-agent done.")]
    File.write!(Path.join(bin, "out.sub"), sub <> "\n")
    File.write!(Path.join(bin, "out.finish"), Enum.map(finish, &[&1, "\n"]))

    tail =
      ~s(for _ in 1 2 3 4 5 6 7 8; do sleep 0.1; cat "$d/out.sub"; done; cat "$d/out.finish"\n)

    turn(bin, 1, 1, begin(), tail)

    sessions = Path.join(tmp, "inactivity_sessions")
    core = :"core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: core,
       plugins: [ClaudeCode],
       sessions_dir: sessions,
       turn_inactivity_ms: 600,
       idle_stop_ms: 80}
    )

    {:ok, session} =
      Session.start(core, model: "claude-code/haiku", cwd: work, sessions_dir: sessions)

    pid = Session.pid(session)
    ref = Process.monitor(pid)

    # Hold a subscriber only until the prompt enters the turn so idle_stop cannot
    # race before Session.prompt, then detach to run the turn unattended.
    {:ok, _snapshot, _sub_ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "delegate work")
    send(pid, {:unsubscribe, self()})

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :idle}}, wait_ms()
    {:ok, resumed, _origin} = Session.resume(core, sessions_dir: sessions, cwd: work)
    assert [_, %Message{role: :assistant} = answer] = snapshot(resumed).messages
    assert Message.text(answer) == "Sub-agent done."
  end
end
