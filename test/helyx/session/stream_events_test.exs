defmodule Helyx.Session.StreamEventsTest do
  # How a provider stream ends a turn, harness events, and malformed or
  # oversized stream events.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Session}
  alias Helyx.Session.Server.Flow

  setup :start_core

  defp prompt_events(core, model) do
    {:ok, session} = Session.start(core, model: model)
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "hello")
    {session, collect_until(:turn_end)}
  end

  test "subscribe snapshots, concurrent prompt rejection, and thinking/text/tool_call assembly",
       %{core: core} do
    # Empty snapshot on a new session
    {:ok, empty} = Session.start(core, model: "test/ok")

    assert {:ok,
            %Helyx.Session.Snapshot{
              seq: 0,
              messages: [],
              turn: nil,
              model: "test/ok",
              queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0}
            }, _} = Session.subscribe(empty)

    # Snapshot during tool calls holds every call in its messages
    {:ok, session} = Session.start(core, model: "test/abort")
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")

    assert_receive {:helyx_event,
                    %Event{type: :message_end, seq: seq, data: %{message: %{role: :assistant}}}}

    test = self()
    pid = spawn(fn -> send(test, {:snapshot, self(), Session.subscribe(session)}) end)
    assert_receive {:snapshot, ^pid, {:ok, snap, _}}
    assert %{seq: ^seq, turn: %{partial: nil}} = snap

    assert [%Helyx.Message{role: :user}, %Helyx.Message{role: :assistant, content: calls}] =
             snap.messages

    assert Enum.map(calls, & &1.id) == ["1", "2", "3"]
    :ok = Session.abort(session)
    collect_until(:turn_end)

    # Thinking, text, and tool call events build one assistant message in order
    {_blocks_session, events} = prompt_events(core, "test/blocks")

    message =
      Enum.find_value(events, fn
        %{type: :message_end, data: %{message: %{role: :assistant} = m}} -> m
        _ -> nil
      end)

    assert message.content == [
             %Helyx.Message.Thinking{thinking: "hmm"},
             %Helyx.Message.Text{text: "Listing."},
             %Helyx.Message.ToolCall{id: "call_1", name: "bash", arguments: %{"command" => "ls"}}
           ]

    assert Helyx.Message.text(message) == "Listing."
    updates = for %{type: :message_update, data: data} <- events, do: data

    assert Enum.take(updates, 5) == [
             %{thinking_delta: "hm"},
             %{thinking_delta: "m"},
             %{text_delta: "Listing"},
             %{text_delta: "."},
             %{tool_call: List.last(message.content)}
           ]

    # A prompt during an active turn is rejected
    {:ok, gated} = Session.start(core, model: gated_model())
    {:ok, _, _} = Session.subscribe(gated)
    :ok = Session.prompt(gated, "hello")
    assert_receive {:waiting, stream}
    assert {:error, :turn_running} = Session.prompt(gated, "again")
    send(stream, :go)
    assert stop_reason(collect_until(:turn_end)) == :end_turn
  end

  test "stream termination, crashes after deltas, halt-on-error, and overrun handling",
       %{core: core} do
    # Empty stream without terminal event fails and session accepts next prompt
    {empty_s, empty_ev} = prompt_events(core, "test/empty")
    assert stop_reason(empty_ev) == :error
    assert List.last(empty_ev).data.error == ":stream_ended"
    :ok = Session.prompt(empty_s, "again")
    assert stop_reason(collect_until(:turn_end)) == :error

    # Task crash after deltas closes partial message with :error, leaves no handle, and recovers
    {crash_s, crash_ev} = prompt_events(core, "test/crash")
    assert stop_reason(crash_ev) == :error
    assert List.last(crash_ev).data.error == "boom"
    refute handle?(crash_ev)

    assert Enum.slice(Enum.map(crash_ev, & &1.type), -4..-1) == [
             :message_start,
             :message_update,
             :message_end,
             :turn_end
           ]

    message_end = Enum.at(crash_ev, -2)
    assert %Helyx.Message{role: :assistant, stop_reason: :error} = message_end.data.message
    assert Helyx.Message.text(message_end.data.message) == "so far"
    assert message_end.data.error == "boom"

    :ok = Session.prompt(crash_s, "again")
    assert stop_reason(collect_until(:turn_end)) == :error

    # Error event fails without pulling tail further (fixture raises on drain)
    {err_s, err_ev} = prompt_events(core, "test/error_tail")
    assert stop_reason(err_ev) == :error
    assert List.last(err_ev).data.error == ":overloaded"
    :ok = Session.prompt(err_s, "again")
    assert stop_reason(collect_until(:turn_end)) == :error

    # Consumption stops at first terminal event
    {_overrun_s, overrun_ev} = prompt_events(core, "test/overrun")
    assert stop_reason(overrun_ev) == :end_turn
    assert final_text(overrun_ev) == "kept"
    refute_receive {:helyx_event, _}, 100
  end

  test "error text of a failed turn respects ADR 0006 §2 byte, UTF-8, inspect, and crash bounds",
       %{core: core} do
    error_of = fn model ->
      {_s, ev} = prompt_events(core, "test/" <> model)
      List.last(ev).data.error
    end

    for {n, kept} <- [{3999, 3999}, {4000, 4000}, {4001, 4000}] do
      assert error_of.("error_bytes.#{n}") == String.duplicate("a", kept)
    end

    assert error_of.("long_error") == "a" <> String.duplicate("é", 1999)
    assert error_of.("exception_error") == "rate limited"

    {wide_err, log} = ExUnit.CaptureLog.with_log(fn -> error_of.("wide_error") end)
    assert wide_err == inspect(Enum.to_list(1..100), limit: 50)
    assert wide_err =~ "50, ...]"
    assert log =~ "turn failed: term\n"
    refute log =~ "1, 2, 3"

    for {how, text} <- [
          {"badarg", "argument error"},
          {"undef",
           "function :helyx_no_such_module.f/0 is undefined (module :helyx_no_such_module is not available)"},
          {"throw", "Erlang error: {:nocatch, :boom}"},
          {"exit_crash", "argument error"},
          {"exit_shutdown", "argument error"},
          {"catch", "argument error"}
        ] do
      {_s, ev} = prompt_events(core, "test/fail_after." <> how)

      assert [
               %{type: :message_end, data: %{error: ^text}},
               %{type: :turn_end, data: %{error: ^text}}
             ] = Enum.take(ev, -2),
             how
    end
  end

  describe "harness events (#10)" do
    defp harness_turn(core, model), do: elem(prompt_events(core, "conn/events.#{model}"), 1)
    defp stopped?(provider), do: provider == :none or match?(%Flow.Dying{}, provider)

    test "resume_id accepts valid ids/cuts and rejects invalid ones", %{core: core} do
      assert [%{resume_id: "a"}] =
               for(%Event{type: :resume_id, data: d} <- harness_turn(core, "id1"), do: d)

      ev256 = harness_turn(core, "id256")
      assert [%{resume_id: id}] = for(%Event{type: :resume_id, data: d} <- ev256, do: d)
      assert byte_size(id) == 256 and stop_reason(ev256) == :end_turn

      ev_cut = harness_turn(core, "max_cut")
      cut = Integer.pow(10, 100) - 1
      assert [%{cut: ^cut}] = for(%Event{type: :resume_id, data: d} <- ev_cut, do: d)
      assert stop_reason(ev_cut) == :end_turn

      for model <- ["id257", "id0", "raw_id", "big_cut", "neg_cut"] do
        assert List.last(harness_turn(core, model)).data.error =~
                 "{:bad_stream_event, {:resume_id, ",
               model
      end
    end

    test "harness tool results preserve <=64 KiB, repair/cut oversized/invalid UTF-8, and handle call ordering",
         %{core: core} do
      for bytes <- [65_535, 65_536] do
        ev = harness_turn(core, "result_#{bytes}")
        assert [%{message: res}] = of_type(ev, :tool_execution_end)
        assert Helyx.Message.text(res) == String.duplicate("x", bytes)
        assert stop_reason(ev) == :end_turn
      end

      # First result of a call in the open message closes it
      ev1 = harness_turn(core, "result_1")

      assert [:message_end, :message_end, :tool_execution_end, :message_end] =
               for(%Event{type: t} <- ev1, t in [:message_end, :tool_execution_end], do: t)

      assert [
               _user,
               %{content: [%Helyx.Message.ToolCall{id: "c1"}], stop_reason: :tool_use},
               _last
             ] = messages(ev1)

      # Invalid UTF-8 repaired and cut to <=65,536 bytes
      raw_ev = harness_turn(core, "result_raw")
      assert [%{message: raw_res}] = of_type(raw_ev, :tool_execution_end)
      raw_text = Helyx.Message.text(raw_res)
      assert String.valid?(raw_text) and byte_size(raw_text) <= 65_536

      assert raw_text =~
               ~r/^\[cut to \d+ of 180000 bytes, start and end kept\]\n\x{FFFD}+\n\[… cut …\]\n\x{FFFD}+$/u

      assert stop_reason(raw_ev) == :end_turn

      # Over 65,536 bytes keeps head and tail with notice
      for {model, bytes, ending} <- [
            {"result_200000", 200_000, "xx"},
            {"result_multibyte", 65_537, "xé"}
          ] do
        ev = harness_turn(core, model)
        assert [%{message: res}] = of_type(ev, :tool_execution_end)
        text = Helyx.Message.text(res)
        assert [notice, head, "[… cut …]", tail] = String.split(text, "\n")
        kept = byte_size(head) + byte_size(tail)
        assert notice == "[cut to #{kept} of #{bytes} bytes, start and end kept]"
        assert head == String.duplicate("x", byte_size(head))
        assert String.ends_with?(tail, ending)
        assert byte_size(text) <= 65_536
        assert stop_reason(ev) == :end_turn and List.last(ev).data.outcome == :done
      end

      # Duplicate id goes to first open call
      dup_ends =
        for %{message: m} <- of_type(harness_turn(core, "dup_id"), :tool_execution_end), do: m

      assert [{"read", "one"}, {"bash", "two"}] =
               Enum.map(dup_ends, &{&1.tool_name, Helyx.Message.text(&1)})

      # Open calls at done get aborted results before last message; new message aborts open calls & drops late result
      {open_s, _} = prompt_events(core, "conn/events.open_call")
      open_t = :sys.get_state(Session.pid(open_s)).transcript

      assert [:user, :assistant, :tool_result, :tool_result, :assistant] =
               Enum.map(open_t, & &1.role)

      assert [{"read", "one"}, {"bash", "aborted"}] =
               for(m <- Enum.slice(open_t, 2, 2), do: {m.tool_name, Helyx.Message.text(m)})

      {late_s, _} = prompt_events(core, "conn/events.late_result")
      late_t = :sys.get_state(Session.pid(late_s)).transcript

      assert [:user, :assistant, :tool_result, :assistant, :assistant] =
               Enum.map(late_t, & &1.role)

      assert Helyx.Message.text(Enum.at(late_t, 2)) == "aborted"

      # Orphan and invalid-UTF-8 result ids are dropped
      for model <- ["orphan", "raw_result_id"] do
        ev = harness_turn(core, model)
        assert of_type(ev, :tool_execution_end) == []
        assert final_text(ev) == "ok"
      end
    end

    test "open assistant message bounds (8 MiB, tool calls, 1,024 blocks) and empty deltas",
         %{core: core} do
      # At-bound 8 MiB resets on message_end; tool call at bound passes
      at_ev = harness_turn(core, "message_at_bound")
      assert stop_reason(at_ev) == :end_turn
      assert [_user, first, second] = messages(at_ev)
      assert byte_size(Helyx.Message.text(first)) == 4 * 1_048_576
      assert byte_size(Helyx.Message.text(second)) == 4 * 1_048_576

      call_at_ev = harness_turn(core, "call_at_bound")
      assert stop_reason(call_at_ev) == :end_turn
      assert [_user, call_first, _second] = messages(call_at_ev)
      assert %Helyx.Message.ToolCall{id: "c1"} = List.last(call_first.content)

      # Over-bound message, tool call, and 1,025th block stop provider and record :error message
      for {model, expected_error} <- [
            {"message_over_bound", inspect({:message_too_large, 8_388_609, 8_388_608})},
            {"call_over_bound", inspect({:message_too_large, 8_388_624, 8_388_608})},
            {"blocks_over_bound", inspect({:too_many_blocks, 1_025, 1_024})}
          ] do
        {s, ev} = prompt_events(core, "conn/events." <> model)
        assert List.last(ev).data.error == expected_error, model
        assert stop_reason(ev) == :error

        assert %{phase: %{provider: conn}, transcript: [%{role: :user}, %{stop_reason: :error}]} =
                 :sys.get_state(Session.pid(s))

        assert stopped?(conn)

        if model == "message_over_bound" do
          :ok = Session.set_model(s, "conn/events.id1")
          :ok = Session.prompt(s, "again")
          assert stop_reason(collect_until(:turn_end)) == :end_turn
        end
      end

      # First event over bound ends open message and stores no assistant reply
      {first_s, first_ev} = prompt_events(core, "conn/events.first_over_bound")
      assert stop_reason(first_ev) == :error

      assert [%{data: %{message: %{content: [], stop_reason: :error}, error: _}}] =
               for(
                 %Event{type: :message_end, data: %{message: %{role: :assistant}}} = e <-
                   first_ev,
                 do: e
               )

      assert %{phase: %{provider: conn}, transcript: [%{role: :user}]} =
               :sys.get_state(Session.pid(first_s))

      assert stopped?(conn)

      # Empty deltas emit no block or update
      eb_ev = harness_turn(core, "empty_between")
      assert [_user, %{content: [%Helyx.Message.Text{text: "abok"}]}] = messages(eb_ev)

      assert of_type(eb_ev, :message_update) == [
               %{text_delta: "a"},
               %{text_delta: "b"},
               %{text_delta: "ok"}
             ]

      eo_ev = harness_turn(core, "empty_only")
      assert stop_reason(eo_ev) == :end_turn
      assert of_type(eo_ev, :message_update) == []
    end
  end

  test "malformed stream events fail the turn with {:bad_stream_event, ...} and keep the session alive",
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
      error = List.last(ev).data.error
      assert error =~ "{:bad_stream_event, ", model
      assert error =~ part, model

      :ok = Session.prompt(session, "again")
      assert stop_reason(collect_until(:turn_end)) == :error
    end
  end
end
