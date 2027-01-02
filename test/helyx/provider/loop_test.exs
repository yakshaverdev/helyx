defmodule Helyx.Provider.LoopTest do
  # `Helyx.Provider.Loop`: callbacks driven directly, plus session supervision checks.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Context, Message, Session}
  alias Helyx.Provider.Loop

  defp turn(model, context \\ %Context{}) do
    state = Loop.new(Helyx.Test.Provider, model, session_id: "s", resume_id: nil)
    next_turn(state, model, context)
  end

  defp next_turn(state, model, context \\ %Context{}) do
    {:ok, [], state} = request({:turn, "t1", context}, %{state | model: model})
    state
  end

  defp request(req, state) do
    from = make_ref()
    assert {:ok, [{:reply, ^from, reply} | actions], state} = Loop.request(req, from, state)
    {reply, actions, state}
  end

  defp pump(state, acc \\ []) do
    receive do
      :filler ->
        pump(state, acc)

      msg ->
        {:ok, actions, state} = Loop.info(msg, state)
        acc = acc ++ actions
        if stop?(List.last(acc)), do: {acc, state}, else: pump(state, acc)
    after
      wait_ms() -> flunk("no end of the model call")
    end
  end

  defp stop?({:event, _, {tag, _}}) when tag in [:done, :error], do: true
  defp stop?({:event, _, {:tool_request, _, _, _}}), do: true
  defp stop?({:need_context, _}), do: true
  defp stop?(_action), do: false

  defp events(actions), do: for({:event, "t1", event} <- actions, do: event)

  test "streams deltas/calls in order and joins out-of-order tool results in call order" do
    {actions, state} = pump(turn("blocks"))

    assert [
             {:thinking_delta, "hm"},
             {:thinking_delta, "m"},
             {:text_delta, "Listing"},
             {:text_delta, "."},
             {:tool_call, %Message.ToolCall{id: "call_1"}},
             {:message_end, :end_turn, nil},
             {:tool_request, "call_1", "bash", %{"command" => "ls"}}
           ] = events(actions)

    assert %{phase: {:results, "t1", [{%{id: "call_1"}, nil}]}} = state

    {actions, state} = pump(turn("serial"))

    assert [{"slow", "1", id1}, {"slow", "2", id2}, {"slow", "3", id3}] =
             for({:tool_request, id, name, %{"text" => t}} <- events(actions), do: {name, t, id})

    {:ok, [], state} = request({:tool_result, "t1", id3, nil, {:ok, "3"}}, state)
    {:ok, [], state} = request({:tool_result, "t1", id2, nil, {:ok, "2"}}, state)
    {:ok, actions, state} = request({:tool_result, "t1", id1, nil, {:ok, "1"}}, state)

    expected =
      for(i <- ~w(1 2 3), do: {:event, "t1", {:tool_result, i, {:ok, i}}}) ++
        [{:need_context, "t1"}]

    assert actions == expected and match?(%{phase: {:context, "t1"}}, state)
  end

  test "max_tokens skips tool requests and emits cut errors in call order" do
    {actions, state} = pump(turn("cut"))
    cut = {:error, "tool call not run: the reply was cut at the token limit"}

    assert [
             {:text_delta, "Trying"},
             {:tool_call, %Message.ToolCall{id: "c1"}},
             {:tool_call, %Message.ToolCall{id: "c2"}},
             {:message_end, :max_tokens, nil},
             {:tool_result, "c1", ^cut},
             {:tool_result, "c2", ^cut}
           ] = events(actions)

    assert List.last(actions) == {:need_context, "t1"}
    assert %{phase: {:context, "t1"}} = state
  end

  test "flushes steers in calling/context phases, ends on context error, and rejects idle" do
    state = turn("ok")
    assert {:ok, [], state} = request({:steer, "t1", "s1", "more"}, state)
    {actions, state} = pump(state)

    assert events(actions) == [
             {:text_delta, "ok"},
             {:message_end, :end_turn, nil},
             {:user_message, "s1"}
           ]

    assert List.last(actions) == {:need_context, "t1"}
    assert %{phase: {:context, "t1"}, steers: []} = state

    # Steer queued during context build flushes before starting the next model call.
    assert {:ok, [], state} = request({:steer, "t1", "s2", "again"}, state)

    assert {:ok, [{:event, "t1", {:user_message, "s2"}}, {:need_context, "t1"}], state} =
             request({:context, "t1", {:ok, %Context{}}}, state)

    assert {:ok, [{:event, "t1", {:error, :bad}}], state} =
             request({:context, "t1", {:error, :bad}}, state)

    assert %{phase: :idle} = state
    assert {:rejected, [], _state} = request({:steer, "t1", "s3", "late"}, state)
  end

  test "carries empty-message usage across steers and passes invalid usage through" do
    state = turn("usage_only")
    assert {:ok, [], state} = request({:steer, "t1", "s1", "more"}, state)
    {actions, state} = pump(state)
    assert events(actions) == [{:user_message, "s1"}]
    assert %{usage: %Helyx.Usage{input: 1, output: 2}} = state

    {:ok, [], state} = request({:context, "t1", {:ok, %Context{}}}, state)
    {actions, state} = pump(state)
    expected = %Helyx.Usage{input: 2, output: 4}
    assert events(actions) == [{:done, %{stop_reason: :end_turn, usage: expected}}]
    assert state.usage == nil

    bad_state = turn("bad_usage_only")
    assert {:ok, [], bad_state} = request({:steer, "t1", "s1", "more"}, bad_state)
    {bad_actions, _state} = pump(bad_state)
    assert events(bad_actions) == [{:done, %{stop_reason: :end_turn, usage: %{input: 1}}}]
  end

  test "clears cost on the next usage after an aborted or failed call, not an idle interrupt" do
    priced = %Helyx.Usage{input: 1, cost: 0.5, cost_kind: :list}

    for model <- ["hang", "crash", "long_error", "empty", "refuse_int"] do
      state = turn(model)

      state =
        if model == "hang",
          do: elem(request({:interrupt, "t1"}, state), 2),
          else: elem(pump(state), 1)

      {actions, state} = pump(next_turn(state, "priced"))
      assert {:done, %{usage: usage}} = List.last(events(actions))
      assert usage == %{priced | cost: nil, cost_kind: nil}, "#{model}: first usage unpriced"

      {actions, _state} = pump(next_turn(state, "priced"))

      assert List.last(events(actions)) == {:done, %{stop_reason: :end_turn, usage: priced}},
             "#{model}: second usage priced"
    end

    {_actions, state} = pump(turn("ok"))
    {:ok, [], state} = request({:interrupt, "t1"}, state)
    {actions, _state} = pump(next_turn(state, "priced"))
    assert {:done, %{usage: ^priced}} = List.last(events(actions))
  end

  test "maps stream crashes, throws, exits, and empty streams to error terminals" do
    cases = [
      {"crash", &match?({:task_exit, {%RuntimeError{message: "boom"}, [_ | _]}}, &1)},
      {"throw", &match?({:task_exit, {{:nocatch, :boom}, [_ | _]}}, &1)},
      {"exit", &(&1 == {:task_exit, :boom})},
      {"exit_normal", &(&1 == {:task_exit, :normal})},
      {"empty", &(&1 == :stream_ended)}
    ]

    for {model, check?} <- cases do
      {actions, state} = pump(turn(model))
      assert %{phase: :idle} = state
      assert {:error, error} = List.last(events(actions))
      assert check?.(error), "#{model}: got #{inspect(error)}"
    end
  end

  test "interrupt kills the model task, ignores late messages, and ends turns during tool runs" do
    state = turn("hang")
    {:calling, "t1", %Task{pid: pid, ref: ref}, false, []} = state.phase
    {:ok, [], state} = request({:interrupt, "t1"}, state)
    refute Process.alive?(pid)
    assert %{phase: :idle} = state
    assert {:ok, [], ^state} = Loop.info({Loop, pid, {:text_delta, "late"}}, state)
    done = {:done, %{stop_reason: :end_turn, usage: nil}}
    assert {:ok, [], ^state} = Loop.info({ref, done}, state)

    {actions, tool_state} = pump(turn("serial"))

    tool_state =
      for {:tool_request, id, _, _} <- events(actions), reduce: tool_state do
        acc ->
          assert {:ok, _actions, next} =
                   request({:tool_result, "t1", id, nil, {:error, "aborted"}}, acc)

          next
      end

    {:ok, [], tool_state} = request({:interrupt, "t1"}, tool_state)
    assert %{phase: :idle} = tool_state
    refute_received _
  end

  test "guards against mailbox overflow, bad stream events, and repeated tool call ids" do
    for _ <- 1..10_000, do: send(self(), :filler)
    state = turn("blocks")
    {:calling, "t1", %Task{pid: pid}, _, _} = state.phase
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, _, _}
    {actions, _state} = pump(state)

    assert [{:thinking_delta, "hm"}, {:error, {:provider_behind, 10_001, 10_000}}] =
             events(actions)

    for model <- ["harness_event", "repeat_id"] do
      state = turn(model)
      assert {:shutdown, {:bad_stream_event, event}} = catch_exit(pump(state))
      assert elem(event, 0) in [:message_end, :tool_call], model
      if model == "repeat_id", do: assert(match?({:tool_call, %{arguments: %{}}}, event), model)
      {:calling, "t1", task, _, _} = state.phase
      Task.shutdown(task, :brutal_kill)
    end
  end

  describe "in a session" do
    setup :start_core

    defp start_and_prompt(core, model) do
      {:ok, session} = Session.start(core, model: model)
      {:ok, _, _} = Session.subscribe(session)
      :ok = Session.prompt(session, "hello")
      session
    end

    test "a bad event ends the provider process and its model Task", %{core: core} do
      session = start_and_prompt(core, "test/bad_event." <> Helyx.Test.Gate.open())
      assert_receive {:waiting, task}
      provider = :sys.get_state(Session.pid(session)).phase.provider.pid
      refs = for pid <- [task, provider], do: Process.monitor(pid)
      send(task, :go)
      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _})

      assert List.last(collect_until(:turn_end)).data.error ==
               inspect({:bad_stream_event, {:message_end, :end_turn, nil}})
    end

    test "after a failed model call the provider process takes the next turn", %{core: core} do
      session = start_and_prompt(core, "test/crash")
      assert List.last(collect_until(:turn_end)).data.error == "boom"
      provider = :sys.get_state(Session.pid(session)).phase.provider.pid

      :ok = Session.prompt(session, "again")
      assert stop_reason(collect_until(:turn_end)) == :error
      assert :sys.get_state(Session.pid(session)).phase.provider.pid == provider
    end
  end
end
