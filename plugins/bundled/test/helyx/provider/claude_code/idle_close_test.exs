defmodule Helyx.Provider.ClaudeCode.IdleCloseTest do
  # The idle close between turns, and a program that exits.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.Events
  import Helyx.Test.HarnessDriver

  alias Helyx.{Message, Session}
  alias Helyx.Provider.ClaudeCode

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  test "idle close stays :busy for live, malformed, notified, or sub-agent tasks and closes idle",
       %{bin: bin, work: work} do
    # Program 1: live background task answers :busy and keeps the program; empty tasks closes.
    task = %{task_id: "bm9v5qfnr", task_type: "local_bash", description: "sleep 12"}
    go = Path.join(bin, "go")
    File.write!(Path.join(bin, "out.rest"), tasks_line(%{tasks: []}) <> "\n")
    gate = ~s(while [ ! -e "#{go}" ]; do sleep 0.05; done; out out.rest\n)
    state = idle(bin, work, 1, [tasks_line(%{tasks: [task]})], gate, &(&1.tasks != []))
    assert {_from, [{:reply, _, :busy}], state} = request(state, :idle_close)
    assert programs(bin) == "1"
    File.write!(go, "")
    state = settle(ClaudeCode, state, &(&1.tasks == []))
    {from, [], state} = request(state, :idle_close)
    assert {[{:reply, ^from, :ok}], _state} = pump(ClaudeCode, state, [], replied?(from))
    assert programs(bin) == "1"

    # Program 2 (#240): a program turn starts 100 to 150 ms after the notification.
    note = j(%{type: "system", subtype: "task_notification", task_id: "b1", status: "completed"})
    state = idle(bin, work, 2, [tasks_line(%{tasks: []}), note], "", & &1.notified?)
    assert {_from, [{:reply, _, :busy}], state} = request(state, :idle_close)
    {from, [], state} = request(state, :idle_close)
    assert {[{:reply, ^from, :ok}], _state} = pump(ClaudeCode, state, [], replied?(from))

    # Programs 3..6: malformed tasks payloads conservatively answer :busy.
    for {fields, n} <- Enum.with_index([%{tasks: nil}, %{}, %{tasks: "[]"}, %{tasks: %{}}], 3) do
      state = idle(bin, work, n, [tasks_line(fields)], "", &(&1.tasks != []))
      assert match?({_, [{:reply, _, :busy}], _}, request(state, :idle_close)), inspect(fields)
    end

    # Program 7 (#224): a sub-agent's lines carry `parent_tool_use_id`, and a
    # background sub-agent is in the set of background tasks (research
    # note, "Sub-agents at the end of a turn").
    sub = &String.replace(&1, ~s("parent_tool_use_id":null), ~s("parent_tool_use_id":"toolu_a"))
    own = [tool_use("toolu_s", %{command: "sleep 40"}), tool_result("toolu_s", "x"), delta("s")]
    agent = %{task_id: "a1", task_type: "local_agent", description: "research"}
    text = [delta("ok"), assistant(%{type: "text", text: "ok"}), result("ok")]
    turn(bin, 7, 1, begin() ++ Enum.map(own, sub) ++ text ++ [tasks_line(%{tasks: [agent]})])
    {actions, state} = run_turn(work)

    assert [{:resume_id, _, 0}, {:text_delta, "ok"}, {:done, _}] =
             for({:event, "t1", event} <- actions, do: event)

    state = settle(ClaudeCode, state, &(&1.tasks != []))
    assert {_from, [{:reply, _, :busy}], _state} = request(state, :idle_close)
  end

  test "a program exit fails an active turn or ends the provider between turns and resumes",
       %{bin: bin} = ctx do
    turn(bin, 1, 1, reply("Hi."), "exit 3\n")
    turn(bin, 2, 1, reply("Back."))
    turn(bin, 3, 1, begin(), "exit 3\n")

    session = start(ctx)
    pid = Session.pid(session)
    :erlang.trace(pid, true, [:receive])
    [%{resume_id: id}] = of_type(prompt(session, "hello"), :resume_id)
    # A turn that starts before the session saw the end runs on the old
    # provider process and fails (`docs/features/session-lifecycle.md`,
    # "Current limits"). A later call returns after the session handled it.
    assert_receive {:trace, ^pid, :receive, {:provider_down, _, _}}
    :erlang.trace(pid, false, [:receive])
    assert :sys.get_state(pid).phase.provider == :none
    assert [%{outcome: :done}] = of_type(prompt(session, "again"), :turn_end)
    assert "--resume=#{bare(id)}" in args(bin, 2)

    assert [%{outcome: :error, error: "{:provider_stop, {:claude_code_exit, 3}}"}] =
             of_type(prompt(start(ctx), "go"), :turn_end)
  end

  # The line of the program at each change of its live background tasks
  # (`claude` 2.1.284); `tasks` is the whole set.
  defp tasks_line(fields),
    do: j(Map.merge(%{type: "system", subtype: "background_tasks_changed", uuid: "u9"}, fields))

  defp run_turn(work) do
    ctx = %Helyx.Context{messages: [Message.user("hi")]}
    {_from, actions, state} = request(harness(work), {:turn, "t1", ctx})
    pump(ClaudeCode, state, actions, &ended?/1)
  end

  # One turn whose program sends `lines` after its result, between turns.
  defp idle(bin, work, n, lines, tail, done?) do
    turn(bin, n, 1, reply("ok") ++ lines, tail)
    {_actions, state} = run_turn(work)
    settle(ClaudeCode, state, done?)
  end
end
