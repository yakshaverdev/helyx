defmodule Helyx.Provider.Codex.TurnsTest do
  # Turns in a session, resume, the replay of the history, and server requests.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.Events
  import Helyx.Test.HarnessDriver, only: [pump: 4]

  alias Helyx.{Message, Session}
  alias Helyx.Provider.{Codex, Fake}

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  defp restart_session(session, ctx) do
    Helyx.Test.SessionFile.stop(session)

    {:ok, session, _} =
      Session.resume(ctx.core,
        sessions_dir: ctx.sessions,
        cwd: ctx.work,
        permission_mode: :full_access
      )

    {:ok, _, _} = Session.subscribe(session)
    session
  end

  defp approval(id, method, item, thread \\ tid(), turn \\ "turn1") do
    j(%{id: id, method: method, params: %{threadId: thread, turnId: turn, itemId: item}})
  end

  defp rpc_answers(bin, n) do
    for %{"id" => id} = line <- stdin(bin, n),
        not is_map_key(line, "method"),
        do: {id, Map.delete(line, "id")}
  end

  test "turns record text, tool calls, and results, reuse the program, and resume the thread",
       %{bin: bin, work: work} = ctx do
    turn1 =
      message(tid(), "msg_a", "I will list.") ++
        [
          started(tid(), command("exec-1", %{status: "inProgress"})),
          # A sub-agent's thread stays inside the harness.
          delta("019a0000-0000-7000-8000-00000000000f", "msg_x", "not mine"),
          completed(tid(), command("exec-1", %{done() | aggregatedOutput: "a.txt\n"}))
        ] ++ reply(tid(), "One file.")

    fresh(bin, 1, tid(), turn1)
    on(bin, 1, "turn/start", as_turn(turn(tid(), reply(tid(), "Again.")), "turn2"), "", 2)
    initialize(bin, 2)
    on(bin, 2, "thread/resume", [j(%{id: "@", result: %{thread: thread(tid())}})])
    on(bin, 2, "turn/start", turn(tid(), reply(tid(), "Back.")))

    session = start(ctx)
    events = prompt(session, "list the files")

    assert %{"params" => %{"clientInfo" => %{"name" => "helyx"}}} =
             request(bin, 1, "initialize")

    assert %{"method" => "initialized"} = Enum.at(stdin(bin, 1), 1)
    assert request(bin, 1, "thread/inject_items") == nil

    assert %{
             "params" => %{
               "approvalPolicy" => "never",
               "sandbox" => "danger-full-access",
               "model" => "gpt-6-luna",
               "cwd" => ^work
             }
           } = request(bin, 1, "thread/start")

    assert %{"params" => %{"threadId" => tid(), "input" => [%{"text" => "list the files"}]}} =
             request(bin, 1, "turn/start")

    assert [%{provider: "codex", resume_id: stored_tid(), lost: false, cut: 0}] =
             of_type(events, :resume_id)

    call = %Message.ToolCall{
      id: "exec-1",
      name: "commandExecution",
      arguments: %{"command" => "/bin/zsh -lc ls", "cwd" => "/work"}
    }

    assert [
             %Message{role: :user},
             %Message{role: :assistant, stop_reason: :tool_use, model: "codex/gpt-6-luna"} =
               first,
             %Message{role: :assistant, stop_reason: :end_turn} = last
           ] = messages(events)

    assert first.content == [%Message.Text{text: "I will list."}, call]
    assert last.content == [%Message.Text{text: "One file."}]
    assert %Helyx.Usage{input: 12, output: 7, cache_read: 0, cache_write: 0} = last.usage

    assert [%{message: %Message{role: :tool_result, tool_call_id: "exec-1"} = result}] =
             of_type(events, :tool_execution_end)

    assert Message.text(result) == "a.txt\n"
    refute result.is_error
    assert [%{outcome: :done}] = of_type(events, :turn_end)

    assert {:ok, %{resume_ids: %{"codex" => {stored_tid(), 0, nil}}}} =
             Helyx.Test.SessionFile.resume(ctx.sessions, work)

    # One program: no start, no resume, and only the prompt.
    events = prompt(session, "again")
    assert runs(bin) == "1"
    assert request(bin, 1, "thread/resume") == nil
    assert of_type(events, :resume_id) == []

    assert [_, %{"params" => %{"threadId" => tid(), "input" => [%{"text" => "again"}]}}] =
             for(%{"method" => "turn/start"} = line <- stdin(bin, 1), do: line)

    assert [%Message{role: :user}, %Message{content: [%Message.Text{text: "Again."}]}] =
             messages(events)

    # The session end closes the program: its input ends, and it exits.
    session = restart_session(session, ctx)
    prompt(session, "back")

    assert %{
             "params" => %{
               "threadId" => tid(),
               "excludeTurns" => true,
               "approvalPolicy" => "never",
               "sandbox" => "danger-full-access"
             }
           } = request(bin, 2, "thread/resume")

    assert request(bin, 2, "thread/start") == nil
    assert request(bin, 2, "thread/inject_items") == nil
    assert %{"params" => %{"input" => [%{"text" => "back"}]}} = request(bin, 2, "turn/start")
  end

  test "a lost thread starts a fresh one in the same program, with the transcript replayed",
       %{bin: bin} = ctx do
    fresh(bin, 1, tid(), reply(tid(), "Hi."))
    fresh(bin, 2, fresh_tid(), reply(fresh_tid(), "Fresh."))

    on(bin, 2, "thread/resume", [
      j(%{id: "@", error: %{code: -32_600, message: "no rollout found for thread id #{tid()}"}})
    ])

    session = start(ctx)
    prompt(session, "hello")
    session = restart_session(session, ctx)
    events = prompt(session, "again")

    assert runs(bin) == "2"
    assert %{"params" => %{"threadId" => tid()}} = request(bin, 2, "thread/resume")
    assert %{"params" => %{"model" => "gpt-6-luna"}} = request(bin, 2, "thread/start")

    msg = fn role, type, text ->
      %{"type" => "message", "role" => role, "content" => [%{"type" => type, "text" => text}]}
    end

    assert %{"params" => %{"threadId" => fresh_tid(), "items" => items}} =
             request(bin, 2, "thread/inject_items")

    assert items == [msg.("user", "input_text", "hello"), msg.("assistant", "output_text", "Hi.")]

    assert %{"params" => %{"threadId" => fresh_tid(), "input" => [%{"text" => "again"}]}} =
             request(bin, 2, "turn/start")

    assert [%{resume_id: stored_fresh_tid(), lost: true, cut: 0}] = of_type(events, :resume_id)

    assert [%Message{role: :user}, %Message{content: [%Message.Text{text: "Fresh."}]}] =
             messages(events)

    assert {:ok, %{resume_ids: %{"codex" => {stored_fresh_tid(), 1, nil}}}} =
             Helyx.Test.SessionFile.resume(ctx.sessions, ctx.work)
  end

  test "a switch to a codex model replays the history, tool calls too", %{bin: bin} = ctx do
    calls = [
      %Message.ToolCall{id: "call:1", name: "read", arguments: %{"path" => "a"}},
      %Message.ToolCall{id: String.duplicate("i", 65), name: "mcp/srv.tool", arguments: %{}}
    ]

    :ok = Fake.script(ctx.core, "m", [calls, ["Read it."]])
    fresh(bin, 1, tid(), reply(tid(), "Done."))

    session = start(ctx, "fake/m")
    prompt(session, "read a")
    :ok = Session.set_model(session, "codex/gpt-6-luna")
    events = prompt(session, "and now?")

    assert request(bin, 1, "thread/resume") == nil

    assert %{"params" => %{"items" => [user, read, mcp, read_res, mcp_res, assistant]}} =
             request(bin, 1, "thread/inject_items")

    assert %{"type" => "message", "role" => "user"} = user
    assert %{"type" => "message", "role" => "assistant"} = assistant
    assert %{"type" => "function_call", "name" => "read", "arguments" => ~s({"path":"a"})} = read
    assert %{"call_id" => "h_" <> _ = id} = read

    assert %{"type" => "function_call", "name" => "mcp_srv_tool", "call_id" => "h_" <> _ = lid} =
             mcp

    assert %{"type" => "function_call_output", "call_id" => ^id, "output" => out} = read_res
    assert %{"type" => "function_call_output", "call_id" => ^lid} = mcp_res
    assert byte_size(id) == 64 and byte_size(lid) == 64 and lid != id and is_binary(out)
    assert [%{lost: false, cut: 0}] = of_type(events, :resume_id)
  end

  test "failed turns report tool failures and cap error text at 2,000 bytes",
       %{bin: bin} = ctx do
    exec_fail = command("exec-a", %{status: "failed", aggregatedOutput: "no", exitCode: 2})

    fresh(bin, 1, tid(), [
      started(tid(), command("exec-a", %{status: "inProgress"})),
      started(tid(), %{search() | id: "exec-b"}),
      completed(tid(), exec_fail),
      completed(tid(), %{search() | id: "exec-b", status: "failed"}),
      turn_end(tid(), "failed", "usage limit")
    ])

    long_err = "a" <> String.duplicate("é", 1_000)
    turn2 = as_turn(turn(tid(), [turn_end(tid(), "failed", long_err)]), "turn2")
    on(bin, 1, "turn/start", turn2, "", 2)

    session = start(ctx)
    events = prompt(session, "go")
    assert [%{outcome: :error, error: "codex: usage limit"}] = of_type(events, :turn_end)

    assert [
             %{message: %Message{tool_call_id: "exec-a", is_error: true}},
             %{message: %Message{tool_call_id: "exec-b", is_error: true}}
           ] = of_type(events, :tool_execution_end)

    assert [%{outcome: :error, error: "codex: " <> text}] =
             of_type(prompt(session, "again"), :turn_end)

    assert byte_size(text) == 1_999 and String.valid?(text)
  end

  test "unmatched, unsupported, and post-turn server requests are declined or rejected at once",
       %{bin: bin, work: work} do
    decline = %{"result" => %{"decision" => "decline"}}

    fresh(
      bin,
      1,
      tid(),
      [
        j(%{id: 0, method: "item/commandExecution/requestApproval", params: %{threadId: tid()}}),
        j(%{id: "r", method: "item/fileChange/requestApproval", params: %{threadId: tid()}}),
        j(%{id: 7, method: "item/tool/requestUserInput", params: %{threadId: tid()}}),
        j(%{id: 8, method: "applyPatchApproval", params: %{conversationId: tid()}})
      ] ++ reply(tid(), "ok") ++ [approval(5, "item/fileChange/requestApproval", "call_1")]
    )

    assert [{:resume_id, stored_tid(), 0}, {:text_delta, "ok"}, {:done, _}] =
             run_direct([Message.user("go")], work)

    assert [
             {0, ^decline},
             {"r", ^decline},
             {7, %{"error" => %{"code" => -32_601}}},
             {8, %{"error" => %{"code" => -32_601}}},
             {5, ^decline}
           ] = rpc_answers(bin, 1)
  end

  # ADR 0013 §4; docs/research/codex-app-server.md, "An `apply_patch`
  # approval under `untrusted` and `read-only`". A request of another thread,
  # turn, or item type must not reach Core or receive an open call's decision.
  test "only matching active-item approvals reach Core; integer and string ids stay distinct",
       %{bin: bin, work: work} do
    child = "019a0000-0000-7000-8000-00000000000f"
    file_req = "item/fileChange/requestApproval"
    cmd_req = "item/commandExecution/requestApproval"

    mcp_call = %{
      type: "mcpToolCall",
      id: "call_m",
      server: "docs",
      tool: "search",
      arguments: %{},
      status: "inProgress"
    }

    fresh(bin, 1, tid(), [
      started(tid(), mcp_call),
      started(tid(), %{type: "fileChange", id: "call_1", changes: [], status: "inProgress"}),
      started(tid(), command("call_2", %{status: "inProgress"})),
      approval(1, file_req, "call_1", child),
      approval(2, file_req, "call_1", tid(), "turn0"),
      approval(3, file_req, "call_1", child, "turnc"),
      approval(4, file_req, "call_m"),
      approval(5, cmd_req, "call_1"),
      approval(6, file_req, "call_x"),
      j(%{id: 7, method: file_req}),
      approval(0, file_req, "call_1"),
      approval("0", cmd_req, "call_2")
    ])

    {:ok, state} = connect(work)
    {_from, actions, state} = turn_on(state)
    approvals = fn list -> for {:event, "t1", {:approval, _, _} = ev} <- list, do: ev end
    {actions, state} = pump(Codex, state, actions, &(length(approvals.(&1)) == 2))

    # The JSON of the id: the integer 0 and the string "0" are two ids.
    assert [{:approval, "0", "call_1"}, {:approval, ~s("0"), "call_2"}] = approvals.(actions)

    {from, actions, state} = ask(state, {:approval, "t1", ~s("0"), {:deny, "no"}})
    assert [{:reply, ^from, :ok}] = actions
    {from, actions, state} = ask(state, {:approval, "t1", "0", :allow})
    assert [{:reply, ^from, :ok}] = actions
    close(state)

    decline = %{"result" => %{"decision" => "decline"}}

    assert rpc_answers(bin, 1) ==
             Enum.map([1, 2, 3, 4, 5, 6, 7, "0"], &{&1, decline}) ++
               [{0, %{"result" => %{"decision" => "accept"}}}]
  end

  # A tool name keeps its length, so two names that differ only after 64
  # characters stay different.
  test "a replayed call id keeps to the API limit and a tool name to its characters",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), reply(tid(), "ok"))
    dup = &String.duplicate/2
    [a63, b64, m64] = [dup.("a", 63), dup.("b", 64), dup.("m", 64)]

    pairs = [
      {a63, dup.("l", 63), dup.("l", 63)},
      {b64, dup.("n", 64), dup.("n", 64)},
      {dup.("c", 65), m64 <> "x", m64 <> "x"},
      {"é", "é" <> dup.("o", 64), "_" <> dup.("o", 64)},
      {"e", "", "_"},
      {"", "p", "p"},
      {"f", m64 <> "y", m64 <> "y"}
    ]

    calls = for {id, name, _} <- pairs, do: %Message.ToolCall{id: id, name: name, arguments: %{}}
    run_direct([%Message{role: :assistant, content: calls}, Message.user("go")], work)
    %{"params" => %{"items" => items}} = request(bin, 1, "thread/inject_items")

    assert [^a63, ^b64, id65, id_mb, "e", "h_" <> _, "f"] = Enum.map(items, & &1["call_id"])
    assert "h_" <> _ = id65
    assert "h_" <> _ = id_mb
    assert byte_size(id65) == 64 and byte_size(id_mb) == 64 and id65 != id_mb
    assert Enum.map(items, & &1["name"]) == Enum.map(pairs, &elem(&1, 2))
  end

  test "a message with no deltas gives its text whole", %{bin: bin, work: work} do
    item = %{type: "agentMessage", id: "msg_1", text: "Whole."}
    fresh(bin, 1, tid(), [completed(tid(), item), turn_end(tid(), "completed")])

    assert [{:resume_id, stored_tid(), 0}, {:text_delta, "Whole."}, {:done, _}] =
             run_direct([Message.user("go")], work)
  end

  test "the replay keeps the newest messages within 400,000 bytes and never starts at a result",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), reply(tid(), "ok"))
    big = String.duplicate("x", 150_000)
    call = %Message.ToolCall{id: "c1", name: "read", arguments: %{}}

    history = [
      %Message{role: :user, content: [%Message.Text{text: "old " <> big}]},
      %Message{role: :assistant, content: [%Message.Text{text: big <> big}, call]},
      %Message{role: :tool_result, tool_call_id: "c1", content: [%Message.Text{text: big}]},
      %Message{role: :assistant, content: [%Message.Text{text: "tail"}]},
      Message.user("go")
    ]

    # The result and the tail fit; the assistant message with the call does
    # not, so the replay starts after the result, at the tail.
    assert [{:resume_id, stored_tid(), 3} | _] = run_direct(history, work)

    assert %{"params" => %{"items" => [%{"content" => [%{"text" => "tail"}]}]}} =
             request(bin, 1, "thread/inject_items")
  end
end
