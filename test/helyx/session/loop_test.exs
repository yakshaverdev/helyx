defmodule Helyx.Session.LoopTest do
  # The turn loop: the provider context, tool calls, abort, the ownership
  # chain, and steers and follow-ups.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Core, Event, Message, Session, Store}
  alias Helyx.Test.{Compaction, Gate, ModelContext, Provider, SessionFile, Tool}

  setup :start_core

  @zero_queue %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0}

  defp start_subscribed(core, opts) do
    {:ok, session} = Session.start(core, opts)
    {:ok, _, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp close_session(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  defp prompt_turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  defp run_turn(core, model) do
    {session, ref} = start_subscribed(core, model: model)
    events = prompt_turn(session, "hello")
    close_session(session, ref)
    events
  end

  defp start_abort_turn(core) do
    {session, ref} = start_subscribed(core, model: "test/abort")
    :ok = Session.prompt(session, "hello")

    assert_receive {:helyx_event,
                    %Event{type: :message_end, data: %{message: %{role: :assistant}}} = started}

    {session, ref, started}
  end

  defp tool_ends(events),
    do: for(%{type: :tool_execution_end, data: %{message: m}} <- events, do: m)

  defp assistant_ends(events),
    do: for(%{type: :message_end, data: %{message: %{role: :assistant}} = d} <- events, do: d)

  # The session replies before the provider process takes the steer; wait
  # until the provider has taken each steer before releasing the gate.
  defp steer_acked(session, texts) do
    pid = Session.pid(session)
    :erlang.trace(pid, true, [:receive])

    try do
      for text <- texts, do: :ok = Session.steer(session, text)

      for _ <- texts,
          do: assert_receive({:trace, ^pid, :receive, {:provider_reply, _, :steer, :ok}})
    after
      :erlang.trace(pid, false, [:receive])
    end
  end

  test "provider context pipeline, defaults, tools, and duplicate rejection", %{core: core} do
    pipeline_core = start_core([Provider, ModelContext, Compaction])

    for {label, target_core, model, expected} <- [
          {"pipeline", pipeline_core, "test/system", "built for #{File.cwd!()}, compacted"},
          {"no context plugins", core, "test/system", "no system"},
          {"registered tools", core, "test/tools", "binary,hold,kill,slow,upcase"}
        ] do
      actual = final_text(run_turn(target_core, model))
      assert actual == expected, "#{label}: expected #{inspect(expected)}, got #{inspect(actual)}"
    end

    dup = start_core([Provider, Tool.Upcase, Tool.UpcaseTwin])
    assert Session.start(dup, model: "test/ok") == {:error, {:duplicate_tool_name, "upcase"}}
  end

  test "tool loop runs serially, reports unknown tools, and survives crashes", %{core: core} do
    events = run_turn(core, "test/loop")
    assert final_text(events) == "HI|unknown tool: nope"
    assert Enum.map(events, & &1.seq) == Enum.to_list(1..length(events))

    counts = Enum.frequencies_by(events, & &1.type)
    assert {counts[:turn_start], counts[:turn_end], counts[:tool_execution_end]} == {1, 1, 2}

    by_id = Map.new(tool_ends(events), &{&1.tool_call_id, &1})
    assert %Message{role: :tool_result, tool_name: "upcase", is_error: false} = by_id["c1"]
    assert %Message{role: :tool_result, tool_name: "nope", is_error: true} = by_id["c2"]
    assert Message.text(by_id["c1"]) == "HI"

    # Tool calls run one at a time, in call order.
    serial = run_turn(core, "test/serial")
    assert final_text(serial) == "1|2|3"
    assert Enum.map(tool_ends(serial), & &1.tool_call_id) == ["1", "2", "3"]

    # A tool Task that dies gives an error result and the loop continues.
    killed = run_turn(core, "test/kill")
    assert {stop_reason(killed), final_text(killed)} == {:end_turn, "tool crashed: :killed"}
  end

  # One encode of the 400,000 digits took 5.8 s alone on 2026-10-02. The
  # right code sends each event in milliseconds, so 3 s for each event is
  # the margin for load, and a slow encode fails the test.
  @load_event_ms 3_000

  @tag :tmp_dir
  test "tool call integers over the digit limit are rejected", %{core: core, tmp_dir: dir} do
    {session, _ref} = start_subscribed(core, model: "test/big_int", sessions_dir: dir)
    :ok = Session.prompt(session, "hello")
    events = collect_until(:turn_end, @load_event_ms)

    rejected = "tool call not run: an integer in the arguments has more than 100 digits"
    assert final_text(events) == "#{rejected}|TWO|THREE|FOUR|#{rejected}|#{rejected}"
    assert %{input: 2, output: 3} = final_message(events).usage

    [c1, _, c3, _, c5, c6] =
      for %{message: m} <- assistant_ends(events), %Message.ToolCall{} = c <- m.content, do: c

    assert {c1.arguments, c3.arguments["n"], c5.arguments, c6.arguments} ==
             {%{}, 10 ** 100 - 1, %{}, %{}}

    assert [%Message{tool_call_id: "c1", is_error: true} | _] = tool_ends(events)

    # No event, and thus no later encode, holds the large integer.
    refute Enum.any?(events, &(:erlang.external_size(&1) > 10_000))
    {:ok, rows} = Store.list_entries(Core.store(core), session_id: session.id)
    assert Enum.sum(Enum.map(rows, &byte_size(JSON.encode!(&1.payload)))) < 10_000
    assert Enum.map(events, & &1.seq) == Enum.to_list(1..length(events))
  end

  @tag :tmp_dir
  test "cut replies, invalid UTF-8 results, and bad turns recover", %{core: core, tmp_dir: dir} do
    # The good call "c1" does not run when the reply is cut at the token limit.
    cut_events = run_turn(core, "test/cut")
    cut = "tool call not run: the reply was cut at the token limit"
    assert final_text(cut_events) == "#{cut}|#{cut}"
    assert [%{message: %{stop_reason: :max_tokens}} | _] = assistant_ends(cut_events)
    ends = tool_ends(cut_events)
    assert [%{tool_call_id: "c1", is_error: true}, %{tool_call_id: "c2", is_error: true}] = ends
    assert Enum.map(ends, &Message.text/1) == [cut, cut]

    # Invalid tool bytes are repaired and remain valid in the transcript on turn 2.
    repaired = "a\uFFFDb"
    {binary, b_ref} = start_subscribed(core, model: "test/binary")
    first_bin = prompt_turn(binary, "hello")
    assert [%{is_error: false} = r1 | _] = tool_ends(first_bin)
    assert {final_text(first_bin), Message.text(r1)} == {repaired, repaired}
    second_bin = prompt_turn(binary, "again")

    assert {stop_reason(second_bin), Message.text(hd(tool_ends(second_bin)))} ==
             {:end_turn, repaired}

    close_session(binary, b_ref)

    # A terminal the file cannot hold fails the turn and leaves persistence on.
    {recover, r_ref} = start_subscribed(core, model: "test/recover", sessions_dir: dir)
    assert List.last(prompt_turn(recover, "hello")).data.error =~ ~s(usage: %{"in" => {1, 2}})
    prompt_turn(recover, "again")
    close_session(recover, r_ref)
    {:ok, restored} = SessionFile.resume(core, File.cwd!())
    assert "recovered" in Enum.map(restored.messages, &Message.text/1)
  end

  # Each abort kills a model Task in the provider process. The session
  # keeps no record of it, and no signal stays in its mailbox (#261).
  test "abort is a no-op when idle, closes a partial stream, and stays bounded", %{core: core} do
    {session, _ref} = start_subscribed(core, model: "test/hang")
    pid = Session.pid(session)
    assert :ok = Session.abort(session)
    refute_received {:helyx_event, _}

    abort_stream = fn ->
      :ok = Session.prompt(session, "hello")
      assert_receive {:helyx_event, %Event{type: :message_update}}
      :ok = Session.abort(session)
      events = collect_until(:turn_end)
      assert stop_reason(events) == :aborted
      state = :sys.get_state(pid)
      assert Process.info(pid, :message_queue_len) == {:message_queue_len, 0}
      # The transcript and the replay ring grow up to their own bounds.
      {events, :erts_debug.flat_size(%{state | transcript: [], ring: %Helyx.Session.Ring{}})}
    end

    {first_events, size} = abort_stream.()
    assert [first_end | _] = assistant_ends(first_events)
    assert {Message.text(first_end.message), first_end.error} == {"so far", :aborted}
    for _ <- 1..20, do: assert(elem(abort_stream.(), 1) == size)
  end

  test "abort during tools answers calls, drops late results and follow-ups", %{core: core} do
    {session, _ref, started} = start_abort_turn(core)
    :ok = Session.steer(session, "s")
    :ok = Session.follow_up(session, "f")
    # The steer went to the provider; only the follow-up is queued.
    assert_receive {:helyx_event, %Event{type: :queue_update, data: %{steers: 0, follow_ups: 1}}}

    :ok = Session.abort(session)
    events = collect_until(:turn_end)
    assert stop_reason(events) == :aborted
    results = tool_ends(events)
    assert length(results) == 3
    assert Enum.all?(results, &(&1.is_error and Message.text(&1) == "aborted"))
    assert [%{messages: [%Message{} = dropped]}] = of_type(events, :queue_dropped)
    assert Message.text(dropped) == "f"
    assert List.last(queue_counts(events)) == @zero_queue
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 100

    # A late result for the aborted turn is dropped.
    [{pid, _}] = Registry.lookup(Core.sessions_registry(core), session.id)
    send(pid, {:tool_result, started.turn_id, "1", {:ok, "late"}})
    after_events = prompt_turn(session, "again")
    assert final_text(after_events) == "aborted|aborted|aborted"
    refute Enum.any?(after_events, &(inspect(&1.data) =~ "late"))
  end

  # A crash of a linked process other than the provider (e.g. the sessions
  # Registry) must stop the session, and the ADR 0004 ownership chain ensures
  # an untrappable `:kill` takes down the provider, hands, and tool Tasks
  # (`Helyx.Provider.Loop` links the model Task to the provider).
  test "ownership chain stops session on exit and kills workers", %{core: core} do
    {:ok, linked} = Session.start(core, model: "test/ok")
    linked_pid = Session.pid(linked)
    linked_ref = Process.monitor(linked_pid)
    Process.exit(linked_pid, {:shutdown, :registry_gone})
    assert_receive {:DOWN, ^linked_ref, :process, ^linked_pid, {:shutdown, :registry_gone}}

    {hang, hang_sub} = start_subscribed(core, model: "test/hang")
    :ok = Session.prompt(hang, "hello")
    assert_receive {:helyx_event, %Event{type: :message_update}}
    [provider_task] = Task.Supervisor.children(Core.task_supervisor(core))
    provider_ref = Process.monitor(provider_task)
    Process.demonitor(hang_sub, [:flush])
    Process.exit(Session.pid(hang), :kill)
    assert_receive {:DOWN, ^provider_ref, :process, _, _}
    await(fn -> Task.Supervisor.children(Core.task_supervisor(core)) == [] end, "task cleanup")

    {abort_sess, _ref} = start_subscribed(core, model: "test/abort")
    pid = Session.pid(abort_sess)
    hands = :sys.get_state(pid).hands
    :erlang.trace(hands, true, [:receive])
    :ok = Session.prompt(abort_sess, "go")
    # `Hands.run/4` is a cast; hands start the Task before answering the next call.
    assert_receive {:trace, ^hands, :receive, {:"$gen_cast", {:run, _, _, _}}}
    :erlang.trace(hands, false, [:receive])
    :sys.get_state(hands)
    provider = :sys.get_state(pid).phase.provider.pid

    # The provider process is a Task of the hands too.
    [tool_task] =
      for task <- Task.Supervisor.children(Core.task_supervisor(core)),
          task != provider,
          {:dictionary, dict} = Process.info(task, :dictionary),
          Keyword.has_key?(dict, :helyx_hands),
          do: task

    {hands_ref, task_ref} = {Process.monitor(hands), Process.monitor(tool_task)}
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^hands_ref, :process, _, _}
    assert_receive {:DOWN, ^task_ref, :process, _, _}
  end

  test "steers reach next call after tools, continue turns, and start idle", %{core: core} do
    gate = Gate.open()
    gate_core = start_core([Provider, Gate])
    {gated, g_ref} = start_subscribed(gate_core, model: "test/steer." <> gate)
    :ok = Session.prompt(gated, "hello")
    assert_receive {:waiting, tool}
    # The gate holds the tool, so the steers have no timer to beat.
    steer_acked(gated, ["s1", "s2"])
    send(tool, :go)
    events = collect_until(:turn_end)
    assert final_text(events) == "hello|s1|s2"
    result_at = Enum.find_index(events, &(&1.type == :tool_execution_end))
    steer_at = Enum.find_index(events, &(user_texts([&1]) == ["s1"]))
    assert is_integer(result_at) and is_integer(steer_at) and result_at < steer_at
    # A steer of a running turn goes to the provider, not to the queue.
    assert queue_counts(events) == []
    close_session(gated, g_ref)

    # A steer in the last model call continues the same turn.
    {last_call, l_ref} = start_subscribed(core, model: "test/gate." <> gate)
    :ok = Session.prompt(last_call, "hello")
    assert_receive {:waiting, stream}
    steer_acked(last_call, ["later"])
    send(stream, :go)
    assert_receive {:waiting, stream}
    send(stream, :go)
    continued = collect_until(:turn_end)
    assert user_texts(continued) == ["hello", "later"]
    assert Enum.count(continued, &(&1.type == :turn_start)) == 1
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 100
    close_session(last_call, l_ref)

    # A steer or follow-up with no turn running starts a turn at once.
    {idle, i_ref} = start_subscribed(core, model: "test/ok")
    :ok = Session.follow_up(idle, "go")
    go_events = collect_until(:turn_end)
    assert {user_texts(go_events), stop_reason(go_events)} == {["go"], :end_turn}
    :ok = Session.steer(idle, "again")
    assert user_texts(collect_until(:turn_end)) == ["again"]
    close_session(idle, i_ref)
  end

  test "queued follow-ups each open a new turn in order after turn_end", %{core: core} do
    {session, _ref} = start_subscribed(core, model: gated_model())
    :ok = Session.prompt(session, "hello")
    assert_receive {:waiting, stream}
    for text <- ["a", "b", "c"], do: :ok = Session.follow_up(session, text)
    send(stream, :go)
    first = collect_until(:turn_end)
    assert user_texts(first) == ["hello"]
    assert queue_counts(first) == for(n <- 1..3, do: %{@zero_queue | follow_ups: n})

    turns =
      for left <- [2, 1, 0] do
        assert_receive {:waiting, stream}
        send(stream, :go)
        events = collect_until(:turn_end)
        assert [:queue_update, :turn_start | _] = Enum.map(events, & &1.type)
        assert hd(events).turn_id == nil
        assert queue_counts(events) == [%{@zero_queue | follow_ups: left}]
        user_texts(events)
      end

    assert turns == [["a"], ["b"], ["c"]]
    refute_receive {:waiting, _stream}, 100
  end

  test "a full queue rejects the next steer or follow-up", %{core: core} do
    {session, _ref, _started} = start_abort_turn(core)
    # One under the limit, then at the limit, with multibyte text.
    for n <- 1..31, do: :ok = Session.steer(session, "stér #{n}")
    :ok = Session.steer(session, "stér 32 🚀")
    for n <- 1..32, do: :ok = Session.follow_up(session, "折り返し #{n}")

    # The steers went to the provider and count in the limit until their
    # `user_message`; each queued follow-up emits a queue_update.
    for _ <- 1..31, do: assert_receive({:helyx_event, %Event{type: :queue_update}})
    assert_receive {:helyx_event, %Event{type: :queue_update, data: last_count}}
    assert last_count == %{@zero_queue | follow_ups: 32}

    # One over the limit is rejected, changes nothing, and emits no event.
    assert Session.steer(session, "s33") == {:error, :queue_full}
    assert Session.follow_up(session, "f33") == {:error, :queue_full}
    refute_received {:helyx_event, %Event{type: :queue_update}}
    :ok = Session.abort(session)
  end
end
