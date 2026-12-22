defmodule Helyx.Provider.ClaudeCode.ProgramTurnTest do
  # Program turns, which the program starts by itself when a background task ends.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.Events
  import Helyx.Test.HarnessDriver

  alias Helyx.{Message, Session}
  alias Helyx.Provider.ClaudeCode
  alias Helyx.Provider.ClaudeCode.Turn

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  test "program turns emit a UUID turn id, events, terminal, and session :provider origin",
       %{bin: bin, work: work} = ctx do
    program_lines = [note(), init(), delta("program"), program_result("program")]
    turn(bin, 1, 1, reply("first") ++ program_lines)
    {_from, actions, state} = request(harness(work), {:turn, "t1", ctx_msgs(["a"])})
    two_ends? = &(Enum.count(&1, fn a -> ended?([a]) end) == 2)
    {actions, state} = pump(ClaudeCode, state, actions, two_ends?)

    assert [
             {:event, id, :turn_start},
             {:event, id, {:text_delta, "program"}},
             {:event, id, {:done, _}}
           ] = Enum.drop_while(actions, &(not match?({:event, _, :turn_start}, &1)))

    assert id =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
    assert %{turn: %Turn{phase: :idle}, notified?: false} = state

    program = [delta("done"), assistant(%{type: "text", text: "done"}), program_result("done")]
    turn(bin, 2, 1, reply("first") ++ [note(), init() | program])
    session = start(ctx)
    prompt(session, "a")
    events = collect_until(:turn_end)

    assert [%{origin: :provider}] = of_type(events, :turn_start)
    assert [%Message{role: :assistant, content: [%Message.Text{text: "done"}]}] = messages(events)

    assert [:user, :assistant, :assistant] =
             Enum.map(:sys.get_state(Session.pid(session)).transcript, & &1.role)
  end

  test "a Helyx turn during a program turn replaces it and gets only its own answer",
       %{bin: bin, work: work} do
    [_queued | mine] = reply("mine")

    # Observed order: the line is queued at once, the program turn ends,
    # then the line starts as a turn of its own. The program turn's `init`
    # came before the line; the tool call in it was not observed.
    turn(bin, 1, 1, reply("first"))
    tool = [tool_use("p1", %{command: "ls"}), tool_result("p1", "out")]
    pre = [lifecycle("queued"), init(), delta("program") | tool] ++ [program_result("program")]
    turn(bin, 1, 2, pre ++ mine)
    {_actions, state} = run_turn(harness(work), "t1", ["a"])
    {actions, state} = run_turn(state, "t2", ["a", "b"])
    assert [{:text_delta, "mine"}, {:done, _}] = events_of(actions)
    :ok = closed(state)

    # Active program turn replaced mid-stream: its text is lost and no more events use its id.
    {id, state} = program_turn(bin, work, 2, [delta("program")])
    turn(bin, 2, 2, [lifecycle("queued"), delta(" more"), program_result("program") | mine])
    {actions, _state} = run_turn(state, "t2", ["a", "b"])
    assert [{:text_delta, "mine"}, {:done, _}] = events_of(actions)
    refute Enum.any?(actions, &match?({:event, ^id, _}, &1))
  end

  test "a running program turn refuses idle_close, finishes on EOF close, and routes interrupts",
       %{bin: bin, work: work} do
    # The session was in its idle close wait when the program turn started,
    # so it dropped it; the program turn keeps the program.
    {id, state} = program_turn(bin, work, 1, [delta("program")])
    assert {_from, [{:reply, _, :busy}], state} = request(state, :idle_close)

    script(bin, "eof.1", [program_result("program")])
    {from, [], state} = request(state, :close)
    {actions, _state} = pump(ClaudeCode, state, [], replied?(from))
    assert [{:event, ^id, {:done, _}}, {:reply, ^from, :ok}] = actions

    {id, state} = program_turn(bin, work, 2, [delta("program")])
    script(bin, "ctl.2", [interrupted(), program_result("")])
    {from, [], state} = request(state, {:interrupt, id})
    {actions, _state} = pump(ClaudeCode, state, [], replied?(from))
    assert {:reply, ^from, :ok} = List.last(actions)
    assert %{"request_id" => "interrupt_" <> ^id} = List.last(stdin(bin, 2))
  end

  # #240: an `init` with no Helyx turn starts a program turn.
  defp note,
    do: j(%{type: "system", subtype: "task_notification", task_id: "b1", status: "completed"})

  defp ctx_msgs(texts), do: %Helyx.Context{messages: Enum.map(texts, &Message.user/1)}

  defp run_turn(state, id, texts) do
    {_from, actions, state} = request(state, {:turn, id, ctx_msgs(texts)})
    pump(ClaudeCode, state, actions, &ended?/1)
  end

  defp saw?(event), do: &Enum.any?(&1, fn action -> match?({:event, _, ^event}, action) end)

  # One turn, then a program turn that the program starts by itself and
  # that is still open after `lines`.
  defp program_turn(bin, work, n, lines) do
    turn(bin, n, 1, reply("first") ++ [note(), init() | lines])
    {_from, actions, state} = request(harness(work), {:turn, "t1", ctx_msgs(["a"])})
    {actions, state} = pump(ClaudeCode, state, actions, saw?(:turn_start))
    {actions, state} = pump(ClaudeCode, state, actions, saw?({:text_delta, "program"}))
    [id] = for {:event, id, :turn_start} <- actions, do: id
    {id, state}
  end
end
