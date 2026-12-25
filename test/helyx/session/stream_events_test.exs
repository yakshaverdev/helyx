defmodule Helyx.Session.StreamEventsTest do
  # How a provider stream ends a turn, harness events, and malformed or
  # oversized stream events.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Message, Session}
  alias Helyx.Message.{Text, Thinking, ToolCall}
  alias Helyx.Session.Server.Flow
  alias Helyx.Session.Snapshot

  setup :start_core

  defp start_subscribed(core, model) do
    {:ok, session} = Session.start(core, model: model)
    {:ok, _, _} = Session.subscribe(session)
    session
  end

  defp prompt_events(core, model) do
    session = start_subscribed(core, model)
    :ok = Session.prompt(session, "hello")
    {session, collect_until(:turn_end)}
  end

  defp test_events(core, model), do: elem(prompt_events(core, "test/" <> model), 1)
  defp harness_turn(core, model), do: elem(prompt_events(core, "conn/events." <> model), 1)
  defp turn_error(events), do: List.last(events).data.error
  defp tool_results(events), do: Enum.map(of_type(events, :tool_execution_end), & &1.message)
  defp tool_pairs(msgs), do: Enum.map(msgs, &{&1.tool_name, Message.text(&1)})
  defp roles(msgs), do: Enum.map(msgs, & &1.role)
  defp state(session), do: :sys.get_state(Session.pid(session))

  defp stopped?(provider),
    do: provider == :none or match?(%Flow.Provider{status: :dying}, provider)

  defp single_tool_text(events) do
    assert [res] = tool_results(events)
    Message.text(res)
  end

  defp cut_parts(events) do
    text = single_tool_text(events)
    assert byte_size(text) <= 65_536
    assert stop_reason(events) == :end_turn
    assert [notice, head, "[… cut …]", tail] = String.split(text, "\n")
    {text, notice, head, tail}
  end

  test "subscribe snapshots, concurrent prompt rejection, and block assembly", %{core: core} do
    {:ok, empty} = Session.start(core, model: "test/ok")

    assert {:ok, %Snapshot{seq: 0, messages: [], turn: nil, model: "test/ok"} = snap, _} =
             Session.subscribe(empty)

    assert snap.queue == %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0}

    session = start_subscribed(core, "test/abort")
    :ok = Session.prompt(session, "go")

    assert_receive {:helyx_event,
                    %Event{type: :message_end, seq: seq, data: %{message: %{role: :assistant}}}}

    test = self()
    pid = spawn(fn -> send(test, {:snapshot, self(), Session.subscribe(session)}) end)
    assert_receive {:snapshot, ^pid, {:ok, %{seq: ^seq, turn: %{partial: nil}} = snap, _}}
    assert [%Message{role: :user}, %Message{role: :assistant, content: calls}] = snap.messages
    assert Enum.map(calls, & &1.id) == ["1", "2", "3"]
    :ok = Session.abort(session)
    collect_until(:turn_end)

    events = test_events(core, "blocks")
    msg = Enum.find(messages(events), &(&1.role == :assistant))
    call = %ToolCall{id: "call_1", name: "bash", arguments: %{"command" => "ls"}}
    assert msg.content == [%Thinking{thinking: "hmm"}, %Text{text: "Listing."}, call]
    assert Message.text(msg) == "Listing."

    assert Enum.take(of_type(events, :message_update), 5) == [
             %{thinking_delta: "hm"},
             %{thinking_delta: "m"},
             %{text_delta: "Listing"},
             %{text_delta: "."},
             %{tool_call: call}
           ]

    gated = start_subscribed(core, gated_model())
    :ok = Session.prompt(gated, "hello")
    assert_receive {:waiting, stream}
    assert Session.prompt(gated, "again") == {:error, :turn_running}
    send(stream, :go)
    assert stop_reason(collect_until(:turn_end)) == :end_turn
  end

  test "stream termination, crashes after deltas, halt-on-error, and overrun", %{core: core} do
    # Empty stream without terminal and error_tail (raises on drain) fail and recover.
    for {model, err} <- [{"test/empty", ":stream_ended"}, {"test/error_tail", ":overloaded"}] do
      {session, ev} = prompt_events(core, model)
      assert {stop_reason(ev), turn_error(ev)} == {:error, err}, "#{model}: #{inspect(ev)}"
      :ok = Session.prompt(session, "again")
      assert stop_reason(collect_until(:turn_end)) == :error, "#{model} recovery"
    end

    # Task crash after deltas closes partial message with :error, leaves no handle, and recovers.
    {crash_s, ev} = prompt_events(core, "test/crash")
    assert {stop_reason(ev), turn_error(ev), handle?(ev)} == {:error, "boom", false}
    types = Enum.map(ev, & &1.type)
    assert Enum.slice(types, -4..-1) == [:message_start, :message_update, :message_end, :turn_end]
    %{data: %{message: partial, error: err}} = Enum.at(ev, -2)
    assert %Message{role: :assistant, stop_reason: :error} = partial
    assert {err, Message.text(partial)} == {"boom", "so far"}
    :ok = Session.prompt(crash_s, "again")
    assert stop_reason(collect_until(:turn_end)) == :error

    # Consumption stops at first terminal event.
    overrun_ev = test_events(core, "overrun")
    assert {stop_reason(overrun_ev), final_text(overrun_ev)} == {:end_turn, "kept"}
    refute_receive {:helyx_event, _}, 100
  end

  test "failed turn error text respects ADR 0006 §2 byte, UTF-8, inspect, and crash bounds",
       %{core: core} do
    for {model, expected} <- [
          {"error_bytes.3999", String.duplicate("a", 3999)},
          {"error_bytes.4000", String.duplicate("a", 4000)},
          {"error_bytes.4001", String.duplicate("a", 4000)},
          {"long_error", "a" <> String.duplicate("é", 1999)},
          {"exception_error", "rate limited"}
        ] do
      actual = turn_error(test_events(core, model))
      assert actual == expected, "#{model}: #{inspect(actual)}"
    end

    {wide_err, log} =
      ExUnit.CaptureLog.with_log(fn -> turn_error(test_events(core, "wide_error")) end)

    assert wide_err == inspect(Enum.to_list(1..100), limit: 50)
    assert wide_err =~ "50, ...]"
    assert log =~ "turn failed: term\n"
    refute log =~ "1, 2, 3"

    undef =
      "function :helyx_no_such_module.f/0 is undefined " <>
        "(module :helyx_no_such_module is not available)"

    for {how, text} <- [
          {"badarg", "argument error"},
          {"undef", undef},
          {"throw", "Erlang error: {:nocatch, :boom}"},
          {"exit_crash", "argument error"},
          {"exit_shutdown", "argument error"},
          {"catch", "argument error"}
        ] do
      tail = Enum.take(test_events(core, "fail_after." <> how), -2)
      pair = Enum.map(tail, &{&1.type, &1.data.error})
      assert pair == [{:message_end, text}, {:turn_end, text}], "#{how}: #{inspect(pair)}"
    end
  end

  test "harness (#10): resume_id validates ids and cuts", %{core: core} do
    assert [%{resume_id: "a"}] = of_type(harness_turn(core, "id1"), :resume_id)

    ev256 = harness_turn(core, "id256")
    assert [%{resume_id: id}] = of_type(ev256, :resume_id)
    assert {byte_size(id), stop_reason(ev256)} == {256, :end_turn}

    ev_cut = harness_turn(core, "max_cut")
    cut = 10 ** 100 - 1
    assert [%{cut: ^cut}] = of_type(ev_cut, :resume_id)
    assert stop_reason(ev_cut) == :end_turn

    for model <- ["id257", "id0", "raw_id", "neg_cut"] do
      err = turn_error(harness_turn(core, model))
      assert err =~ "{:bad_stream_event, {:resume_id, ", "#{model}: #{inspect(err)}"
    end
  end

  test "harness (#10): tool results preserve <=64 KiB, repair/cut UTF-8, and order calls",
       %{core: core} do
    for bytes <- [65_535, 65_536] do
      ev = harness_turn(core, "result_#{bytes}")
      assert single_tool_text(ev) == String.duplicate("x", bytes), "result_#{bytes}"
      assert stop_reason(ev) == :end_turn
    end

    ev1 = harness_turn(core, "result_1")
    types = Enum.filter(Enum.map(ev1, & &1.type), &(&1 in [:message_end, :tool_execution_end]))
    assert types == [:message_end, :message_end, :tool_execution_end, :message_end]
    assert [_, %{content: [%ToolCall{id: "c1"}], stop_reason: :tool_use}, _] = messages(ev1)

    {raw_text, notice, head, tail} = cut_parts(harness_turn(core, "result_raw"))
    assert String.valid?(raw_text)
    assert notice =~ ~r/^\[cut to \d+ of 180000 bytes, start and end kept\]$/
    assert Enum.all?([head, tail], &(&1 =~ ~r/^\x{FFFD}+$/u))

    for {model, bytes, ending} <- [
          {"result_200000", 200_000, "xx"},
          {"result_multibyte", 65_537, "xé"}
        ] do
      ev = harness_turn(core, model)
      {_text, notice, head, tail} = cut_parts(ev)
      kept = byte_size(head) + byte_size(tail)
      assert notice == "[cut to #{kept} of #{bytes} bytes, start and end kept]", model
      assert head == String.duplicate("x", byte_size(head)), model
      assert String.ends_with?(tail, ending), "#{model}: #{inspect(tail)}"
      assert List.last(ev).data.outcome == :done, model
    end

    assert tool_pairs(tool_results(harness_turn(core, "dup_id"))) ==
             [{"read", "one"}, {"bash", "two"}]

    open_t = state(elem(prompt_events(core, "conn/events.open_call"), 0)).transcript
    assert roles(open_t) == [:user, :assistant, :tool_result, :tool_result, :assistant]
    assert tool_pairs(Enum.slice(open_t, 2, 2)) == [{"read", "one"}, {"bash", "aborted"}]

    late_t = state(elem(prompt_events(core, "conn/events.late_result"), 0)).transcript
    assert roles(late_t) == [:user, :assistant, :tool_result, :assistant, :assistant]
    assert Message.text(Enum.at(late_t, 2)) == "aborted"

    for model <- ["orphan", "raw_result_id"] do
      ev = harness_turn(core, model)
      assert {tool_results(ev), final_text(ev)} == {[], "ok"}, "#{model}: #{inspect(ev)}"
    end
  end

  test "harness (#10): open message bounds (8 MiB, calls, 1,024 blocks) and empty deltas",
       %{core: core} do
    at_ev = harness_turn(core, "message_at_bound")
    assert [_, first, second] = messages(at_ev)
    assert stop_reason(at_ev) == :end_turn
    assert Enum.map([first, second], &byte_size(Message.text(&1))) == [4_194_304, 4_194_304]

    call_at_ev = harness_turn(core, "call_at_bound")
    assert [_, call_first, _] = messages(call_at_ev)
    assert stop_reason(call_at_ev) == :end_turn
    assert %ToolCall{id: "c1"} = List.last(call_first.content)

    [over_s | _] =
      for {model, expected} <- [
            {"message_over_bound", inspect({:message_too_large, 8_388_609, 8_388_608})},
            {"call_over_bound", inspect({:message_too_large, 8_388_624, 8_388_608})},
            {"blocks_over_bound", inspect({:too_many_blocks, 1_025, 1_024})}
          ] do
        {s, ev} = prompt_events(core, "conn/events." <> model)
        assert {stop_reason(ev), turn_error(ev)} == {:error, expected}, model
        st = state(s)
        assert match?([%{role: :user}, %{stop_reason: :error}], st.transcript), model
        assert stopped?(st.phase.provider), model
        s
      end

    :ok = Session.set_model(over_s, "conn/events.id1")
    :ok = Session.prompt(over_s, "again")
    assert stop_reason(collect_until(:turn_end)) == :end_turn

    # First event over bound ends open message and stores no assistant reply.
    {first_s, first_ev} = prompt_events(core, "conn/events.first_over_bound")
    assert stop_reason(first_ev) == :error
    ends = Enum.filter(of_type(first_ev, :message_end), &(&1.message.role == :assistant))
    assert [%{message: %{content: [], stop_reason: :error}, error: _}] = ends
    assert %{phase: %{provider: conn}, transcript: [%{role: :user}]} = state(first_s)
    assert stopped?(conn)

    eb_ev = harness_turn(core, "empty_between")
    assert [_, %{content: [%Text{text: "abok"}]}] = messages(eb_ev)

    assert of_type(eb_ev, :message_update) ==
             [%{text_delta: "a"}, %{text_delta: "b"}, %{text_delta: "ok"}]

    eo_ev = harness_turn(core, "empty_only")
    assert {stop_reason(eo_ev), of_type(eo_ev, :message_update)} == {:end_turn, []}
  end

  test "malformed stream events fail with {:bad_stream_event, ...} and keep session alive",
       %{core: core} do
    for {model, part} <- [
          {"garbage", "{:text_delta, 42}}"},
          {"wide", ~s({:text_delta, "hello", :extra}})},
          {"raw_bytes", ~S({:text_delta, "hi\xFF"}})},
          {"raw_call", ~S(name: "bash\xFF")},
          {"empty_id", ~s({:tool_call, %Helyx.Message.ToolCall{id: "", )},
          {"raw_args", ~s(%Helyx.Message.ToolCall{id: "c", name: "bash", arguments: %{}})},
          {"bad_call", "name: %{}"},
          {"bad_args", ~s(%{"text" => {1, 2}})},
          {"bad_stop", "stop_reason: :banana"},
          {"aborted_stop", "stop_reason: :aborted"},
          {"error_stop", "stop_reason: :error"},
          {"harness_event", "{:message_end, :end_turn, nil}}"}
        ] do
      {session, ev} = prompt_events(core, "test/" <> model)
      error = turn_error(ev)
      assert error =~ "{:bad_stream_event, ", "#{model}: #{inspect(error)}"
      assert error =~ part, "#{model}: #{inspect(error)}"
      :ok = Session.prompt(session, "again")
      assert stop_reason(collect_until(:turn_end)) == :error, "#{model} recovery"
    end
  end
end
