defmodule Helyx.Session.ProviderProcessTest do
  # The provider process of a connected provider (ADR 0007), driven through
  # the session with the fake connected provider, against the rules of
  # `docs/features/session-lifecycle.md`.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase, only: [await_down: 3, final_text: 1, mailbox: 1]

  alias Helyx.{Message, Session}
  alias Helyx.Session.Server.{Flow, Wait}
  alias Helyx.Test.{Connected, Released}

  @done {:done, %{stop_reason: :end_turn, usage: nil}}
  @bash_call %Message.ToolCall{id: "c", name: "bash", arguments: %{}}
  @upcase_req {:tool_request, "c1", "upcase", %{"text" => "hi"}}
  @bad_contexts Enum.flat_map(
                  [
                    model_context: ~w(
                      nil_build bad_build forged_build bad_system
                      raw_system bad_messages_build improper_build improper_tools_build
                    ),
                    compaction: ~w(
                      nil_compact bad_compact forged_compact bad_system_compact
                      raw_system_compact bad_messages improper_compact improper_tools_compact
                    )
                  ],
                  fn {kind, prompts} -> Enum.map(prompts, &{&1, kind}) end
                )
  @plugins [
    Connected,
    Helyx.Test.Provider,
    Helyx.Test.PrepareContext,
    Helyx.Test.PrepareCompaction,
    Helyx.Test.Tool.Upcase
  ]

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: @plugins, sessions_dir: dir})
    Process.register(self(), Connected.controller(core))
    %{core: core}
  end

  # Starts a session with bounds (`reply`, `close`, `idle`, `prepare`; `connect`
  # of hands), subscribes, and returns `{session, pid, hands}`.
  defp start(core, model, bounds \\ []) do
    {:ok, session} = Session.start(core, model: "conn/#{model}")
    pid = Session.pid(session)
    p_ms = Map.new(Keyword.take(bounds, [:reply, :close, :idle]))
    :sys.replace_state(pid, &put_bounds(&1, p_ms, bounds[:prepare]))
    hands = state(pid).hands
    if ms = bounds[:connect], do: :sys.replace_state(hands, &%{&1 | connect_ms: ms})
    {:ok, _, _} = Session.subscribe(session)
    {session, pid, hands}
  end

  defp put_bounds(s, p_ms, nil), do: %{s | provider_ms: Map.merge(s.provider_ms, p_ms)}

  defp put_bounds(s, p_ms, prep) do
    dl = %{s.deadline_ms | prepare: prep}
    %{s | provider_ms: Map.merge(s.provider_ms, p_ms), deadline_ms: dl}
  end

  defp after_turn(core, model, bounds \\ []) do
    {session, pid, hands} = start(core, model, bounds)
    turn(session, "one")
    assert_receive {:conn, :init, proc, _}
    {session, pid, hands, proc}
  end

  defp prompt_turn(core, model, bounds \\ []) do
    {session, pid, hands} = start(core, model, bounds)
    :ok = Session.prompt(session, "one")
    assert_receive {:conn, :init, proc, _}
    assert_receive {:conn, :turn, ^proc, {:turn, turn_id, _}}
    {session, pid, hands, proc, turn_id}
  end

  # A turn in `submitted`: its `:ok` came before its first delta.
  defp submitted(core, model, bounds \\ []) do
    {session, pid, _hands, proc, turn_id} = prompt_turn(core, model, bounds)
    collect_until(:message_update)
    {session, pid, proc, turn_id}
  end

  defp sending_turn(core) do
    {session, pid, _hands} = start(core, "late_turn")
    :ok = Session.prompt(session, "one")
    assert_receive {:conn, :turn, proc, {:turn, turn_id, _} = req}
    assert_receive {:held, from}
    {session, pid, proc, turn_id, from, req}
  end

  defp idle_stop(core) do
    {session, pid, hands, proc, turn_id} = prompt_turn(core, "stop")
    send(proc, {:finish, turn_id})
    collect_until(:turn_end)
    {session, pid, hands, proc}
  end

  defp stopped_idle(core) do
    {session, pid, hands, old} = idle_stop(core)
    :erlang.suspend_process(hands)
    stop_seen(pid, old)
    {session, pid, hands, old}
  end

  defp state(pid), do: :sys.get_state(pid)
  defp error(events), do: List.last(events).data[:error]
  defp outcome(events), do: List.last(events).data.outcome
  defp texts(messages), do: Enum.map(messages, &Message.text/1)
  defp last_text(messages), do: messages |> List.last() |> Message.text()
  defp label(events), do: Enum.find(events, &(&1.type == :resume_id)).data

  defp turn(session, text) do
    :ok = Session.prompt(session, text)
    collect_until(:turn_end)
  end

  # Stops `proc` and waits until `pid` holds it as `:ending`: the test's `:DOWN`
  # has no order with the session's own (#620). Hands must be suspended, or
  # `:provider_down` can drop `proc` between two polls.
  defp stop_seen(pid, proc) do
    ref = Process.monitor(proc)
    send(proc, :stop)
    assert_receive {:DOWN, ^ref, :process, _, _}
    wait_until(fn -> match?(%{phase: %{provider: %Flow.Dying{pid: ^proc}}}, state(pid)) end)
  end

  defp stop_after_finish(pid, proc, turn_id) do
    :erlang.suspend_process(pid)
    send(proc, {:finish, turn_id})
    send(proc, :stop)
    # Before its `:DOWN` of `proc`, the session could send the next turn to it.
    await_down(pid, proc, "the session to get the end of the old process")
    :erlang.resume_process(pid)
  end

  # Answers held turn request `from` like "echo": :ok, "echo:<sys>|<last>", done.
  defp echo(proc, from, {:turn, turn_id, context}) do
    text = "echo:#{context.system}|#{last_text(context.messages)}"
    events = [{:event, turn_id, {:text_delta, text}}, {:event, turn_id, @done}]
    send(proc, {:batch, [{:reply, from, :ok} | events]})
  end

  defp prepare_task(pid) do
    case state(pid).phase.turn do
      %Helyx.Session.Turn{prepare: {_ref, task, _messages}} -> task
      _no_task -> nil
    end
  end

  defp assert_core_stop(core, proc, hands) do
    ref = Process.monitor(proc)
    hands_ref = Process.monitor(hands)
    Process.flag(:trap_exit, true)
    :ok = stop_supervised(core)
    refute Process.alive?(proc)
    refute Process.alive?(hands)
    assert [{:deliver, [{:report, _}]}] = Released.take()
    assert_receive {:DOWN, ^ref, :process, _, {:shutdown, :closed}}
    assert_receive {:DOWN, ^hands_ref, :process, _, :shutdown}
  end

  defp assert_abort_in_wait(session, hands, text) do
    abort = Task.async(fn -> Session.abort(session) end)
    assert_receive {:helyx_event, %{type: :queue_dropped, turn_id: nil, data: %{messages: [m]}}}
    assert Message.text(m) == text
    # The call waits for the wait: the hands hold the provider_down / cleanup.
    assert Task.yield(abort, 0) == nil
    :erlang.resume_process(hands)
    assert :ok = Task.await(abort, wait_ms())
    refute_receive {:helyx_event, %{type: :turn_start}}, 100
  end

  defp assert_restarted_echo(old, model) do
    assert final_text(collect_until(:turn_end)) == "echo:prepared|two"
    assert_receive {:conn, :init, new, {^model, _, _}}
    assert new != old
  end

  # `error_turn`, `bad_action`, and `bad_event` run release synchronously inside
  # the provider process; the others deliver handles via the mailbox.
  defp assert_released(model) when model in ~w(error_turn bad_action bad_event) do
    assert [{:deliver, [{:report, _}]}] = Released.take()
  end

  defp assert_released(_model) do
    assert_receive {:release, :deliver, [{:report, _}]}
  end

  defp assert_error(text, %Regex{} = re, label) do
    assert text =~ re, "#{label}: #{inspect(text)}"
  end

  defp assert_error(text, expected, label) do
    assert text == expected, "#{label}: got #{inspect(text)}, expected #{inspect(expected)}"
  end

  describe "the provider process" do
    # The session owns the prepare Task (#386): a turn on a running provider
    # process needs nothing of the hands, so a held hands loop (e.g. a 20 s
    # release) does not hold the turn back.
    test "starts once with tool specs, runs while hands is held, and lives on", %{core: core} do
      {session, _pid, hands} = start(core, "echo")
      assert final_text(turn(session, "one")) == "echo:prepared|one"
      assert_receive {:conn, :init, proc, {"echo", [%{name: "upcase"}], opts}}
      assert opts[:cwd] == nil and opts[:resume_id] == nil
      assert_receive {:conn, :turn, ^proc, {:turn, _turn_id, _context}}

      :ok = :sys.suspend(hands)
      assert final_text(turn(session, "two")) == "echo:prepared|two"
      :ok = :sys.resume(hands)
      assert_receive {:conn, :turn, ^proc, _request}
      refute_received {:conn, :init, _, _}
      assert Process.alive?(proc)
    end

    # #750: Core merges session provider_opts after its own (so Core keys win);
    # attach requires matching options, and resume passes its own (not persisted).
    test "provider_opts merge after Core's, match on attach, reset on resume",
         %{core: core, tmp_dir: dir} do
      cwd = File.cwd!()
      base = [cwd: cwd, sessions_dir: dir]
      p_opts = [persist: false, cwd: "/elsewhere", other: {:any, "value"}]
      {:ok, session} = Session.start(core, [model: "conn/echo", provider_opts: p_opts] ++ base)
      {:ok, _, _} = Session.subscribe(session)
      assert final_text(turn(session, "one")) == "echo:prepared|one"
      assert_receive {:conn, :init, _proc, {"echo", _tools, opts}}
      assert opts[:cwd] == cwd and opts[:resume_id] == nil
      assert Keyword.take(opts, [:persist, :other]) == [persist: false, other: {:any, "value"}]

      resume = &Session.resume(core, [id: session.id, provider_opts: &1] ++ base)
      assert resume.(two: 2) == {:error, :provider_opts_differ}
      assert resume.([]) == {:error, :provider_opts_differ}
      assert resume.(p_opts) == {:ok, session, :attached}

      Helyx.Test.SessionCase.stop_session(session, &GenServer.stop/1)
      assert {:ok, resumed, :started} = resume.(two: 2)
      {:ok, _, _} = Session.subscribe(resumed)
      assert final_text(turn(resumed, "one")) == "echo:prepared|one"
      assert_receive {:conn, :init, _proc, {"echo", _tools, init_opts}}
      assert init_opts[:two] == 2 and init_opts[:other] == nil
    end

    test "a turn reply that comes late, within the bound, keeps the turn", %{core: core} do
      {_session, pid, proc, _tid, from, req} = sending_turn(core)
      assert %{phase: %Flow.Sending{}} = state(pid)
      echo(proc, from, req)
      assert final_text(collect_until(:turn_end)) == "echo:prepared|one"
    end

    # The hands release the closed provider process and end before the session
    # does, so no release runs after a Core stop took the task supervisor (#219).
    test "the session end closes it, releases it, and stops the hands first", %{core: core} do
      {_session, pid, hands, proc} = after_turn(core, "echo")
      hands_ref = Process.monitor(hands)
      GenServer.stop(pid)
      refute Process.alive?(proc)
      refute Process.alive?(hands)
      assert [{:deliver, [{:report, _}]}] = Released.take()
      assert_receive {:conn, :close, ^proc, :close}
      assert_receive {:DOWN, ^hands_ref, :process, _, :shutdown}
    end

    test "the session end during a turn stops the hands first", %{core: core} do
      {_session, pid, hands, proc, _tid} = prompt_turn(core, "hang")
      ref = Process.monitor(proc)
      hands_ref = Process.monitor(hands)
      GenServer.stop(pid)
      refute Process.alive?(hands)
      assert_receive {:DOWN, ^hands_ref, :process, _, :shutdown}
      assert_receive {:DOWN, ^ref, :process, _, _}
    end

    test "a model switch closes and releases it; next turn uses new model", %{core: core} do
      {session, _pid, _hands, proc} = after_turn(core, "echo")
      :ok = Session.set_model(session, "test/ok")
      assert_receive {:conn, :close, ^proc, :close}
      assert_receive {:release, :deliver, [{:report, _}]}
      assert final_text(turn(session, "two")) == "ok"
    end

    # #219: the switch close clears the current provider process; the wait still
    # holds it, and a session end closes and releases it.
    test "a Core stop during a switch close closes and releases the program", %{core: core} do
      {session, _pid, hands, proc} = after_turn(core, "late_close")
      :ok = Session.set_model(session, "test/ok")
      assert_receive {:conn, :close, ^proc, :close}
      assert_receive {:held, _from}
      assert_core_stop(core, proc, hands)
    end

    test "a close that blocks is killed at the bound; a prompt waits for it", %{core: core} do
      {session, _pid, _hands, old} = after_turn(core, "block_close", close: 200)
      ref = Process.monitor(old)
      :ok = Session.set_model(session, "conn/echo")
      :ok = Session.prompt(session, "two")
      assert_receive {:DOWN, ^ref, :process, _, :killed}
      assert_restarted_echo(old, "echo")
    end
  end

  describe "failures" do
    for {model, kind, bounds} <- [
          {"block_init", :init, [connect: 300]},
          {"block_turn", :turn, [reply: 300]}
        ] do
      test "#{model} is killed at bound while session and hands are suspended", %{core: core} do
        {session, pid, hands} = start(core, unquote(model), unquote(bounds))
        :ok = Session.prompt(session, "one")
        assert_receive {:conn, unquote(kind), proc, _}
        ref = Process.monitor(proc)
        :erlang.suspend_process(pid)
        :erlang.suspend_process(hands)
        assert_receive {:DOWN, ^ref, :process, _, :killed}
        :erlang.resume_process(hands)
        :erlang.resume_process(pid)
        assert error(collect_until(:turn_end)) == inspect(:provider_timeout)
        assert_receive {:release, :deliver, [{:report, _}]}
      end
    end

    # #760: exception errors surface their message; bad replies/handles leak no pids or handles.
    test "provider error shapes normalize cleanly without leaking handles", %{core: core} do
      for {model, expected} <- [
            {"keep_init", inspect({:error, "a resource of the call could not be released"})},
            {"text_error_turn", "fake: busy"},
            {"crash_init", "argument error"},
            {"bad_reply", ~r/^{:bad_action, {:reply, #Reference<[0-9.]+>, :maybe}}$/}
          ] do
        {session, pid, _hands} = start(core, model)
        events = turn(session, "one")
        text = error(events)
        assert_error(text, expected, model)
        refute handle?(events), model
        refute text =~ "#PID<", model
        GenServer.stop(pid)
      end
    end

    test "a failed connect fails the turn; next turn starts a new process", %{core: core} do
      {session, _pid, _hands} = start(core, "fail_init")
      assert error(turn(session, "one")) == inspect({:provider_init, :no_program})
      assert_receive {:conn, :init, first, _}
      assert error(turn(session, "two")) == inspect({:provider_init, :no_program})
      assert_receive {:conn, :init, second, _}
      assert first != second
    end

    test "a crash in a callback fails with text and logs its kind", %{core: core} do
      {session, _pid, _hands} = start(core, "crash_turn")
      {events, log} = ExUnit.CaptureLog.with_log(fn -> turn(session, "one") end)
      assert error(events) == "turn crashed"
      refute handle?(events)
      assert log =~ "turn failed: :task_exit\n"
      assert log =~ "provider process crashed: RuntimeError\n"
    end

    test "callback crash shapes end both end events with short message", %{core: core} do
      for {how, text} <- [
            {:badarg, "argument error"},
            {:throw, "Erlang error: {:nocatch, :boom}"},
            {:exit, "argument error"},
            {:call, "argument error"},
            {:stop, "argument error"}
          ] do
        {_s, pid, proc, _tid} = submitted(core, "hang")
        send(proc, {:crash, how})
        tail = collect_until(:turn_end) |> Enum.take(-2) |> Enum.map(&{&1.type, &1.data[:error]})
        assert tail == [{:message_end, text}, {:turn_end, text}], inspect(how)
        GenServer.stop(pid)
      end
    end

    test "a stop from info sends its actions first, in order (#457)", %{core: core} do
      {_s, _pid, _h, proc, tid} = prompt_turn(core, "stop")
      send(proc, {:stop, [{:event, tid, {:text_delta, "a"}}, {:event, tid, {:text_delta, "b"}}]})
      events = collect_until(:turn_end)
      assert final_text(events) == "so farab"
      assert error(events) == inspect({:provider_stop, :gone})
    end

    test "a bad action in a stop from info wins over the stop (#457)", %{core: core} do
      {_s, _pid, _h, proc, _tid} = prompt_turn(core, "stop")
      send(proc, {:stop, [:nope]})
      assert error(collect_until(:turn_end)) == inspect({:bad_action, :nope})
    end

    test "a prompt after an idle process ends waits for handle release", %{core: core} do
      {session, pid, hands, old} = stopped_idle(core)
      assert :ok = Session.prompt(session, "two")
      refute_received {:conn, :init, _, _}
      # The ended process stays the session's one provider process until
      # its `provider_down`, and no turn reuses it.
      assert %{phase: %Flow.Waiting{wait: %Wait{}, provider: %Flow.Dying{pid: ^old}}} = state(pid)
      :erlang.resume_process(hands)
      assert_receive {:release, :deliver, [{:report, _}]}
      assert_receive {:conn, :init, new, {"stop", _, _}}
      assert_receive {:conn, :turn, ^new, {:turn, _, context}}
      assert last_text(context.messages) == "two"
    end

    test "abort in wait for ended process drops queue at once, waits for end", %{core: core} do
      {session, pid, hands, _old} = stopped_idle(core)
      :ok = Session.prompt(session, "two")
      assert %{phase: %Flow.Waiting{}} = state(pid)
      assert_abort_in_wait(session, hands, "two")
    end

    test "abort in wait after failed turn drops queue at once, waits for end", %{core: core} do
      # The prepare Task dies without the hands, which then hold the
      # cleanup of the failed turn.
      {session, _pid, hands} = start(core, "echo")
      :ok = Session.prompt(session, "block_prepare")
      assert_receive {:preparing, task}
      :erlang.suspend_process(hands)
      Process.exit(task, :kill)
      assert error(collect_until(:turn_end)) == ":context_timeout"
      :ok = Session.follow_up(session, "two")
      assert_abort_in_wait(session, hands, "two")
    end

    test "earlier process ending while turn prepares runs turn on a new one", %{core: core} do
      {session, pid, _hands, old} = idle_stop(core)
      ref = Process.monitor(old)
      :ok = Session.prompt(session, "hold_prepare")
      assert %{phase: %Flow.Preparing{}} = state(pid)
      :ok = Session.steer(session, "kept")
      send(old, :stop)
      assert_receive {:DOWN, ^ref, :process, _, _}
      assert_receive {:release, :deliver, [{:report, _}]}
      # The session's `:DOWN` has no order with the context of the Task:
      # before it, the turn would go to the ended process (#620).
      wait_until(fn -> not match?(%{phase: %{provider: %Flow.Up{pid: ^old}}}, state(pid)) end)
      send(prepare_task(pid), :continue)
      # The queued steer stays, and goes out with the turn.
      assert_receive {:conn, :turn, new, {:turn, two, context}}
      assert new != old
      assert texts(Enum.take(context.messages, -2)) == ["hold_prepare", "kept"]
      send(new, {:finish, two})
      events = collect_until(:turn_end)
      assert List.last(events).data == %{outcome: :done}
      assert of_type(events, :queue_dropped) == []
    end

    test "process exiting right after terminal completes follow-up on new one", %{core: core} do
      {session, pid, _hands, old, one} = prompt_turn(core, "stop")
      :ok = Session.follow_up(session, "two")
      stop_after_finish(pid, old, one)
      assert_receive {:conn, :turn, new, {:turn, two, context}}
      assert new != old
      assert last_text(context.messages) == "two"
      send(new, {:finish, two})
      events = collect_until(:turn_end) ++ collect_until(:turn_end)
      assert [%{outcome: :done}, %{outcome: :done}] = of_type(events, :turn_end)
    end

    test "steer during wait for ended process opens first turn, prompt next", %{core: core} do
      {session, _pid, hands, old} = stopped_idle(core)
      :ok = Session.prompt(session, "A")
      :ok = Session.steer(session, "B")
      :erlang.resume_process(hands)
      assert_receive {:conn, :turn, new, {:turn, two, context}}
      assert new != old
      assert last_text(context.messages) == "B"
      send(new, {:finish, two})
      assert_receive {:conn, :turn, ^new, {:turn, _, context}}
      assert last_text(context.messages) == "A"
    end

    test "bad context from plugins fails turn and keeps provider process", %{core: core} do
      {session, _pid, _hands, proc} = after_turn(core, "echo")
      assert_receive {:conn, :turn, ^proc, _}

      for {text, kind} <- @bad_contexts do
        assert error(turn(session, text)) == inspect({:bad_context, kind}), text
        refute_received {:conn, :turn, ^proc, {:turn, _, _}}
        assert final_text(turn(session, "two")) == "echo:prepared|two", text
        assert_receive {:conn, :turn, ^proc, _}
      end
    end

    # The suspended hands answer the start after the turn ended (#726).
    test "a prepare that raises fails the turn and keeps the provider process", %{core: core} do
      {session, _pid, hands} = start(core, "echo")
      :erlang.suspend_process(hands)
      assert error(turn(session, "raise_prepare")) == "prepare failed"
      :erlang.resume_process(hands)
      assert_receive {:conn, :init, proc, _}
      assert final_text(turn(session, "two")) == "echo:prepared|two"
      assert_receive {:conn, :turn, ^proc, _}
      refute_received {:conn, :init, _, _}
    end

    # The bound also holds the prepare of the second turn, which ends in
    # milliseconds, so the bound is the margin for load.
    @load_prepare_ms 2_000

    @tag :slow
    test "a prepare that blocks is killed at the bound and keeps the process", %{core: core} do
      {session, _pid, _hands} = start(core, "echo", prepare: @load_prepare_ms)
      assert error(turn(session, "block_prepare")) == ":context_timeout"
      # The connect races the prepare Task, so the init message can come
      # after the turn ends. The wait is for a message that must come, not
      # an upper bound.
      assert_receive {:conn, :init, proc, _}
      assert final_text(turn(session, "two")) == "echo:prepared|two"
      assert_receive {:conn, :turn, ^proc, _}
    end

    test "a flood of events over the mailbox cap stops the provider process", %{core: core} do
      {_session, pid, proc, turn_id} = submitted(core, "flood")
      ref = Process.monitor(proc)
      :erlang.suspend_process(pid)
      send(proc, {:flood, turn_id})
      assert_receive {:DOWN, ^ref, :process, _, _}
      :erlang.resume_process(pid)
      assert error(collect_until(:turn_end)) =~ ~r/^{:session_behind, \d+, 10000}$/
    end
  end

  describe "steer (#202)" do
    defp held_steer(core) do
      {session, pid, proc, turn_id} = submitted(core, "steer_hold")
      :ok = Session.steer(session, "more")
      assert_receive {:held, from}
      {session, pid, proc, turn_id, from}
    end

    defp unconfirmed(events) do
      for %{type: :steer_unconfirmed, data: %{message: m}} <- events do
        assert %Message{role: :user, id: id, origin: %{kind: :user}} = m
        assert is_binary(id)
        Message.text(m)
      end
    end

    defp ends(events) do
      for %{type: :message_end, data: %{message: m}} <- events, do: {m.role, Message.text(m)}
    end

    test "on a submitted turn reaches provider and joins where it took it", %{core: core} do
      {session, _pid, proc, turn_id} = submitted(core, "steer_take")
      :ok = Session.steer(session, "more")
      assert_receive {:conn, :steer, ^proc, {:steer, ^turn_id, steer_id, "more"}}
      assert is_binary(steer_id)
      send(proc, {:finish, turn_id})
      events = collect_until(:turn_end)
      assert ends(events) == [{:assistant, "so far"}, {:user, "more"}, {:assistant, ""}]
      assert unconfirmed(events) == []
      refute Enum.any?(events, &(&1.type == :queue_update))
    end

    test "taken with a call in open message starts the call, then aborts it", %{core: core} do
      {session, _pid, proc, turn_id} = submitted(core, "steer_take")
      send(proc, {:batch, [{:event, turn_id, {:tool_call, @bash_call}}]})
      :ok = Session.steer(session, "more")
      send(proc, {:finish, turn_id})
      events = collect_until(:turn_end)
      types = for %{type: t} <- events, t in [:tool_execution_end, :message_end], do: t

      assert [:tool_execution_end, :message_end] =
               types |> Enum.drop_while(&(&1 != :tool_execution_end)) |> Enum.take(2)
    end

    test "abort with a call in open message keeps message and aborts call", %{core: core} do
      {session, pid, proc, turn_id} = submitted(core, "steer_take")
      send(proc, {:batch, [{:event, turn_id, {:tool_call, @bash_call}}]})
      collect_until(:message_update)
      :ok = Session.abort(session)
      assert [_one] = of_type(collect_until(:turn_end), :tool_execution_end)
      assert [_u, %{role: :assistant, stop_reason: :tool_use} = a, res] = state(pid).transcript
      assert [%Message.Text{text: "so far"}, %Message.ToolCall{id: "c"}] = a.content
      assert %{tool_call_id: "c", is_error: true} = res
      assert Message.text(res) == "aborted"
    end

    test "while preparing joins the prompt and is not sent as a steer", %{core: core} do
      {session, pid, _hands, _proc} = after_turn(core, "echo")
      assert_receive {:conn, :turn, _proc, _zero}
      :ok = Session.prompt(session, "hold_prepare")
      assert %{phase: %Flow.Preparing{}} = state(pid)
      :ok = Session.steer(session, "later")
      send(prepare_task(pid), :continue)
      assert final_text(collect_until(:turn_end)) == "echo:prepared|later"
      assert_receive {:conn, :turn, _proc, {:turn, _, context}}
      assert texts(Enum.take(context.messages, -2)) == ["hold_prepare", "later"]
      refute_received {:conn, :steer, _, _}
    end

    test "while submitting stays local and goes out as a steer after :ok", %{core: core} do
      {session, pid, proc, turn_id, from, req} = sending_turn(core)
      assert %{phase: %Flow.Sending{}} = state(pid)
      :ok = Session.steer(session, "more")
      assert %{data: %{steers: 1}} = List.last(collect_until(:queue_update))
      refute_received {:conn, :steer, _, _}
      echo(proc, from, req)
      assert_receive {:conn, :steer, ^proc, {:steer, ^turn_id, _, "more"}}
      # The answer ends the turn with its :ok, so the steer's answer (:ok with
      # no user message) comes after the terminal: a notice then.
      collect_until(:turn_end)
      assert unconfirmed(collect_until(:steer_unconfirmed)) == ["more"]
    end

    test "rejected after terminal queues steer and idle session starts it", %{core: core} do
      {_session, _pid, proc, turn_id, from} = held_steer(core)
      send(proc, {:finish, turn_id})
      assert unconfirmed(collect_until(:turn_end)) == []
      send(proc, {:answer, from, :rejected})
      assert_receive {:conn, :turn, ^proc, {:turn, _, context}}
      assert last_text(context.messages) == "more"
    end

    # The answer goes out before the program turn "p9", which opens only in an
    # idle session: no turn started from the answer.
    test "abort after turn notifies held steer; late :rejected is ignored", %{core: core} do
      {session, _pid, proc, turn_id, from} = held_steer(core)
      send(proc, {:finish, turn_id})
      collect_until(:turn_end)
      assert :ok = Session.abort(session)
      assert unconfirmed(collect_until(:steer_unconfirmed)) == ["more"]
      program = [{:event, "p9", :turn_start}, {:event, "p9", @done}]
      send(proc, {:batch, [{:reply, from, :rejected} | program]})
      assert %{type: :turn_start, turn_id: "p9"} = hd(collect_until(:turn_end))
    end

    test "taken before its answer: no notice and next turn does not wait", %{core: core} do
      {session, _pid, proc, turn_id} = submitted(core, "steer_early")
      :ok = Session.steer(session, "more")
      assert_receive {:held, from}
      send(proc, {:finish, turn_id})
      assert {:user, "more"} in ends(collect_until(:turn_end))
      :ok = Session.follow_up(session, "next")
      assert_receive {:conn, :turn, ^proc, {:turn, next, context}}
      assert last_text(context.messages) == "next"
      send(proc, {:batch, [{:reply, from, :ok}, {:event, next, @done}]})
      assert unconfirmed(collect_until(:turn_end)) == []
    end

    # #649: the rejected steer waits in the local queue and stays one message
    # (same id and origin) from the steer to the file.
    test "rejected during turn waits in local queue and keeps id and origin", %{core: core} do
      {session, _pid, proc, turn_id} = submitted(core, "steer_reject")
      :ok = Session.steer(session, "more", origin: %{kind: :product, id: "r1"})
      assert %{data: %{steers: 1}} = List.last(collect_until(:queue_update))
      send(proc, {:finish, turn_id})
      assert unconfirmed(collect_until(:turn_end)) == []
      assert_receive {:conn, :turn, ^proc, {:turn, next_id, context}}
      last = List.last(context.messages)
      assert %Message{id: id, origin: %{kind: :product, id: "r1"}} = last
      assert Message.text(last) == "more"
      send(proc, {:finish, next_id})
      collect_until(:turn_end)

      assert [%Message{origin: %{id: "r1"}}] =
               Enum.filter(snapshot(session).messages, &(&1.id == id))
    end

    for model <- ["hang", "steer_error"] do
      test "#{model}: unconfirmed steers notify with origin and are not resent", %{core: core} do
        {session, _pid, proc, turn_id} = submitted(core, unquote(model))
        :ok = Session.steer(session, "more")
        :ok = Session.steer(session, "prod", origin: %{kind: :product, id: "u1"})
        for _ <- 1..2, do: assert_receive({:conn, :steer, ^proc, _})
        send(proc, {:finish, turn_id})
        events = collect_until(:turn_end)

        notices =
          for %{message: m} <- of_type(events, :steer_unconfirmed),
              do: {m.role, is_binary(m.id), Message.text(m), m.origin}

        assert Enum.sort(notices) == [
                 {:user, true, "more", %{kind: :user, id: nil}},
                 {:user, true, "prod", %{kind: :product, id: "u1"}}
               ]

        assert Enum.find_index(events, &(&1.type == :steer_unconfirmed)) < length(events) - 1
        assert %{turn: nil, queue: %{steers: 0}} = snapshot(session)
        # No wait is left: follow-up starts at once with no queue update.
        :ok = Session.follow_up(session, "next")
        refute_received {:helyx_event, %{type: :queue_update}}
      end
    end

    test "an abort with a steer that has no answer gives a notice", %{core: core} do
      {session, _pid, proc, _tid, from} = held_steer(core)
      abort = Task.async(fn -> Session.abort(session) end)
      assert unconfirmed(collect_until(:turn_end)) == ["more"]
      send(proc, {:answer, from, :rejected})
      assert :ok = Task.await(abort, wait_ms())
      assert %{queue: %{steers: 0}} = snapshot(session)
    end

    test "failed turn with held steer notifies; late :rejected queues nothing", %{core: core} do
      {session, _pid, proc, turn_id, from} = held_steer(core)
      send(proc, {:fail, turn_id})
      events = collect_until(:turn_end)
      assert unconfirmed(events) == ["more"]
      assert error(events) == inspect(:failed)
      send(proc, {:answer, from, :rejected})
      :ok = Session.follow_up(session, "next")
      assert_receive {:conn, :turn, ^proc, {:turn, _, context}}
      refute "more" in texts(context.messages)
      assert last_text(context.messages) == "next"
      refute_received {:helyx_event, %{type: :steer_unconfirmed}}
    end

    test "provider_down in the wait after an abort ends open steer requests", %{core: core} do
      {session, pid, proc, _tid, _from} = held_steer(core)
      # The suspended hands hold the wait: their cleanup answer and their
      # `:provider_down` come only after the resume.
      hands = state(pid).hands
      :erlang.suspend_process(hands)
      abort = Task.async(fn -> Session.abort(session) end)
      assert unconfirmed(collect_until(:turn_end)) == ["more"]
      stop_seen(pid, proc)
      assert %{phase: %Flow.Waiting{}} = state(pid)
      :erlang.resume_process(hands)
      assert :ok = Task.await(abort, wait_ms())
      assert %{phase: %{provider: :none}} = state(pid)
      assert %{queue: %{steers: 0}} = snapshot(session)
      refute_received {:helyx_event, %{type: :steer_unconfirmed}}
    end

    test "blocking steer callback is killed at bound; turn fails with notice", %{core: core} do
      {session, _pid, proc, _tid} = submitted(core, "steer_block", reply: 100)
      ref = Process.monitor(proc)
      :ok = Session.steer(session, "more")
      assert_receive {:DOWN, ^ref, :process, _, :killed}
      events = collect_until(:turn_end)
      assert unconfirmed(events) == ["more"]
      assert error(events) == inspect(:provider_timeout)
    end

    # The 32 steers count the held ones; the end of the provider process ends
    # their requests, each with its notice.
    test "reconnecting while preparing notifies the dead process's open steer", %{core: core} do
      {session, pid, old, one, _from} = held_steer(core)
      :ok = Session.follow_up(session, "two")
      stop_after_finish(pid, old, one)
      assert unconfirmed(collect_until(:steer_unconfirmed)) == ["more"]
      assert_receive {:conn, :turn, new, {:turn, _, _}}
      assert new != old
      assert %{queue: %{steers: 0}} = snapshot(session)
    end

    test "sent steers count in the 32 until the end of the provider process", %{core: core} do
      {session, _pid, proc, turn_id} = submitted(core, "steer_hold")
      for n <- 1..32, do: :ok = Session.steer(session, "s#{n}")
      assert Session.steer(session, "s33") == {:error, :queue_full}
      for _ <- 1..32, do: assert_receive({:held, _from})
      send(proc, {:finish, turn_id})
      assert unconfirmed(collect_until(:turn_end)) == []
      send(proc, :stop)
      notices = for _ <- 1..32, do: hd(unconfirmed(collect_until(:steer_unconfirmed)))
      assert Enum.sort(notices) == Enum.sort(for n <- 1..32, do: "s#{n}")
    end
  end

  describe "abort" do
    defp queued_prepare(core, model) do
      {session, _pid, _hands} = start(core, model)
      :ok = Session.prompt(session, "block_prepare")
      assert_receive {:conn, :init, proc, _}
      :ok = Session.follow_up(session, "f")
      :ok = Session.steer(session, "s")
      {session, proc}
    end

    test "gives queued steer and follow-up back, steer first, before turn end", %{core: core} do
      {session, _proc} = queued_prepare(core, "echo")
      :ok = Session.abort(session)
      events = collect_until(:turn_end)

      assert [%{turn_id: tid, data: %{messages: msgs}}] =
               Enum.filter(events, &(&1.type == :queue_dropped))

      assert tid == hd(events).turn_id
      assert texts(msgs) == ["s", "f"]

      assert List.last(of_type(events, :queue_update)) ==
               %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0}

      refute_receive {:helyx_event, %{type: :turn_start}}, 100
    end

    test "a failed turn gives the queued texts back the same way", %{core: core} do
      {_session, proc} = queued_prepare(core, "stop")
      send(proc, :stop)
      events = collect_until(:turn_end)
      assert outcome(events) == :error
      assert [%{messages: messages}] = of_type(events, :queue_dropped)
      assert texts(messages) == ["s", "f"]
    end

    test "while preparing kills prepare Task and leaves provider process", %{core: core} do
      {session, _pid, _hands} = start(core, "echo")
      :ok = Session.prompt(session, "block_prepare")
      assert_receive {:conn, :init, proc, _}
      :ok = Session.abort(session)
      collect_until(:turn_end)
      refute_received {:conn, :interrupt, _, _}
      assert final_text(turn(session, "two")) == "echo:prepared|two"
      assert_receive {:conn, :turn, ^proc, _}
    end

    test "while submitting sends interrupt after turn and keeps process", %{core: core} do
      {session, pid, proc, turn_id, from, one} = sending_turn(core)
      :ok = Session.abort(session)
      assert_receive {:conn, :interrupt, ^proc, {:interrupt, ^turn_id}}
      assert Process.alive?(proc)
      collect_until(:turn_end)
      # Late reply and events of aborted turn arrive while next turn waits, and are dropped.
      :ok = Session.prompt(session, "two")
      assert_receive {:conn, :turn, ^proc, two}
      assert_receive {:held, two_from}
      assert %{phase: %Flow.Sending{}} = state(pid)
      echo(proc, from, one)
      echo(proc, two_from, two)
      events = collect_until(:turn_end)
      assert final_text(events) == "echo:prepared|two"
      refute Enum.any?(events, &(&1.data[:text_delta] == "echo:prepared|one"))
    end

    test "while submitted interrupts and keeps provider process for next turn", %{core: core} do
      {session, _pid, proc, turn_id} = submitted(core, "hang")
      :ok = Session.abort(session)
      assert_receive {:conn, :interrupt, ^proc, {:interrupt, ^turn_id}}
      :ok = Session.prompt(session, "two")
      assert_receive {:conn, :turn, ^proc, _}
      refute_received {:conn, :init, _, _}
    end

    test "interrupt answered late, within the bound, keeps provider process", %{core: core} do
      {session, pid, _hands, proc, _tid} = prompt_turn(core, "late_interrupt")
      abort = Task.async(fn -> Session.abort(session) end)
      assert_receive {:conn, :interrupt, ^proc, _}
      assert_receive {:held, from}
      # The wait holds the answer; the provider process is only in `conn`.
      assert %{phase: %Flow.Waiting{wait: wait, provider: %Flow.Up{pid: ^proc}}} = state(pid)
      refute proc in Map.values(Map.from_struct(wait))
      send(proc, {:answer, from, :ok})
      assert :ok = Task.await(abort, wait_ms())
      assert Process.alive?(proc)
    end

    for {model, bounds} <- [{"block_interrupt", [reply: 200]}, {"error_interrupt", []}] do
      test "#{model}: abort returns after process is stopped and released", %{core: core} do
        {session, _pid, _hands, proc, _tid} = prompt_turn(core, unquote(model), unquote(bounds))
        :ok = Session.abort(session)
        refute Process.alive?(proc)
        assert [{:deliver, [{:report, _}]}] = Released.take()
        :ok = Session.prompt(session, "two")
        assert_receive {:conn, :init, new, _}
        assert new != proc
      end
    end
  end

  describe "the context request (#299)" do
    test "gives fresh context with :turn_id and drops non-current need_context", %{core: core} do
      {_s, _pid, _h, proc, turn_id} = prompt_turn(core, "context")
      send(proc, {:batch, [{:need_context, "other"}]})
      send(proc, {:need_context, turn_id, "fresh"})
      assert_receive {:conn, :context, ^proc, {:context, ^turn_id, {:ok, context}}}
      assert context.system == "prepared for #{turn_id}"
      assert [%Message{role: :user}, %Message{role: :assistant} = last] = context.messages
      assert Message.text(last) == "fresh"
      assert outcome(collect_until(:turn_end)) == :done
      refute_received {:conn, :context, _, {:context, "other", _}}
      assert Process.alive?(proc)
    end

    # The context holds the messages that the plugins saw, not the transcript
    # at the reply (#728).
    test "steer joining during context build is not in context plugins kept", %{core: core} do
      {session, pid, _h, proc, turn_id} = prompt_turn(core, "context")
      send(proc, {:need_context, turn_id, "hold_prepare"})
      wait_until(fn -> prepare_task(pid) != nil end)
      :ok = Session.steer(session, "more")
      assert_receive {:conn, :steer, ^proc, {:steer, ^turn_id, steer_id, "more"}}
      send(proc, {:batch, [{:event, turn_id, {:user_message, steer_id}}]})
      wait_until(fn -> last_text(state(pid).transcript) == "more" end)
      send(prepare_task(pid), :continue)
      assert_receive {:conn, :context, ^proc, {:context, ^turn_id, {:ok, context}}}
      assert context.system == "prepared"
      assert last_text(context.messages) == "hold_prepare"
      assert outcome(collect_until(:turn_end)) == :done
    end

    # The session is suspended, so the reply of the old build comes after the
    # context request of a new turn with the same id (#728).
    test "late reply of ended turn's build is dropped by new turn with same id", %{core: core} do
      {_s, pid, _h, proc, turn_id} = prompt_turn(core, "context_hold")
      send(proc, {:need_context, turn_id, "hold_prepare"})
      wait_until(fn -> prepare_task(pid) != nil end)
      old = prepare_task(pid)
      :erlang.suspend_process(pid)
      next = [:turn_start, {:text_delta, "block_prepare"}, {:message_end, :end_turn, nil}]
      events = for event <- [@done | next], do: {:event, turn_id, event}
      send(proc, {:batch, events ++ [{:need_context, turn_id}]})
      wait_until(fn -> {:need_context, turn_id} in mailbox(pid) end)
      send(old, :continue)
      wait_until(fn -> Enum.any?(mailbox(pid), &match?({_ref, {:prepared, _}}, &1)) end)
      :erlang.resume_process(pid)
      assert_receive {:preparing, new}
      assert new != old and prepare_task(pid) == new
    end

    test "interrupt during context kills build; next turn asks again", %{core: core} do
      {session, pid, _h, proc, turn_id} = prompt_turn(core, "context")
      send(proc, {:need_context, turn_id, "block_prepare"})
      assert_receive {:preparing, task}
      assert prepare_task(pid) == task
      ref = Process.monitor(task)
      :ok = Session.abort(session)
      assert_receive {:conn, :interrupt, ^proc, {:interrupt, ^turn_id}}
      assert_receive {:DOWN, ^ref, :process, _, :killed}
      collect_until(:turn_end)

      :ok = Session.prompt(session, "two")
      assert_receive {:conn, :turn, ^proc, {:turn, next_id, _}}
      send(proc, {:need_context, next_id, "fresh"})
      assert outcome(collect_until(:turn_end)) == :done
      # A context of the first turn from `proc` would come before the one of the next (#592).
      assert_receive {:conn, :context, ^proc, {:context, ^next_id, {:ok, _}}}
      refute_received {:conn, :context, _, {:context, ^turn_id, _}}
    end

    test "second need_context with one open is a bad action and stops process", %{core: core} do
      {_s, _pid, _h, proc, turn_id} = prompt_turn(core, "context")
      send(proc, {:batch, [{:need_context, turn_id}, {:need_context, turn_id}]})
      assert error(collect_until(:turn_end)) == inspect({:bad_action, {:need_context, turn_id}})
      refute Process.alive?(proc)
    end

    # The kill of the context request is armed while `proc` is suspended: its
    # bound is the margin for load.
    @load_reply_ms 30_000

    # The suspends put the second request after the session sent the context of
    # the first, and before the provider got it (#811).
    test "a second need_context before the reply to the context is a bad action", %{core: core} do
      {_s, pid, _h, proc, turn_id} = prompt_turn(core, "context", reply: @load_reply_ms)
      ref = Process.monitor(proc)
      :erlang.suspend_process(pid)
      send(proc, {:batch, [{:need_context, turn_id}]})
      send(proc, {:ping, self()})
      assert_receive :pong
      :erlang.suspend_process(proc)
      send(proc, {:batch, [{:need_context, turn_id}]})
      :erlang.resume_process(pid)
      wait_until(fn -> Enum.any?(mailbox(proc), &match?({:provider_request, _, _, _}, &1)) end)
      :erlang.resume_process(proc)
      assert error(collect_until(:turn_end)) == inspect({:bad_action, {:need_context, turn_id}})
      assert_receive {:DOWN, ^ref, :process, _, _}
    end

    test "a need_context after the reply to the context is accepted", %{core: core} do
      {_s, _pid, _h, proc, turn_id} = prompt_turn(core, "context_hold")
      send(proc, {:batch, [{:need_context, turn_id}]})
      assert_receive {:held, from}
      send(proc, {:batch, [{:reply, from, :ok}, {:need_context, turn_id}]})
      assert_receive {:held, _from}
      send(proc, {:finish, turn_id})
      assert outcome(collect_until(:turn_end)) == :done
      assert Process.alive?(proc)
    end

    test "a context that fails ends the turn and keeps the provider process", %{core: core} do
      {session, _pid, _hands} = start(core, "context")
      :ok = Session.prompt(session, "one")
      assert_receive {:conn, :init, proc, _}

      for {text, tag, expected} <- [
            {"nil_build", :bad_context, "{:bad_context, :model_context}"},
            {"raise_prepare", :task_exit, "prepare failed"}
          ] do
        assert_receive {:conn, :turn, ^proc, {:turn, tid, _}}
        send(proc, {:need_context, tid, text})
        assert_receive {:conn, :context, ^proc, {:context, ^tid, {:error, reason}}}
        assert error(collect_until(:turn_end)) == expected, text
        assert elem(reason, 0) == tag, text
        assert Process.alive?(proc), text
        :ok = Session.prompt(session, "two")
      end

      assert_receive {:conn, :turn, ^proc, _}
      refute_received {:conn, :init, _, _}
      assert Process.alive?(proc)
    end

    test "a context with no answer at its bound stops the provider process", %{core: core} do
      {_s, _pid, _h, proc, turn_id} = prompt_turn(core, "context_hold", reply: 100)
      send(proc, {:need_context, turn_id, "fresh"})
      assert error(collect_until(:turn_end)) == inspect(:provider_timeout)
      refute Process.alive?(proc)
    end

    # `@load_prepare_ms` (above) is the bound and the margin for load: the first
    # prepare of the turn also runs under it.
    @tag :slow
    test "blocking context build is killed at bound and keeps the process", %{core: core} do
      {_s, _pid, _h, proc, turn_id} = prompt_turn(core, "context", prepare: @load_prepare_ms)
      send(proc, {:need_context, turn_id, "block_prepare"})
      assert_receive {:conn, :context, ^proc, {:context, ^turn_id, {:error, :context_timeout}}}
      assert error(collect_until(:turn_end)) == inspect(:context_timeout)
      assert Process.alive?(proc)
    end
  end

  # L1 in `docs/features/one-provider-path.md`: the provider process never ends
  # with `:normal`, so a process linked to it ends with it.
  describe "lifetime (#299)" do
    test "a close ends the provider process and the process linked to it", %{core: core} do
      {_session, pid, _hands, proc} = after_turn(core, "echo")
      assert_receive {:linked, ^proc, linked}
      ref = Process.monitor(proc)
      linked_ref = Process.monitor(linked)
      GenServer.stop(pid)
      refute Process.alive?(proc)
      assert_receive {:DOWN, ^ref, :process, _, {:shutdown, :closed}}
      assert_receive {:DOWN, ^linked_ref, :process, _, {:shutdown, :closed}}
    end

    for {model, message, bounds, reason} <- [
          {"bad_event", nil, [], {:bad_stream_event, {:text_delta, 42}}},
          {"error_turn", nil, [], {:provider_error, :turn, :refused}},
          {"bad_action", nil, [], {:bad_action, :bogus}},
          {"block_turn", nil, [reply: 300], :provider_timeout},
          {"exit_init", nil, [], {:exit, :normal}},
          {"exit_turn", nil, [], {:exit, :normal}},
          {"stop", :stop, [], {:provider_stop, :gone}},
          {"stop", :bad_return, [], {:bad_return, :nope}},
          {"stop", :exit_normal, [], {:exit, :normal}}
        ] do
      test "#{model} #{message} fails with #{inspect(reason)} and ends linked", %{core: core} do
        {session, _pid, _hands} = start(core, unquote(model), unquote(bounds))
        :ok = Session.prompt(session, "one")
        assert_receive {:linked, proc, linked}
        linked_ref = Process.monitor(linked)

        maybe_send_turn(proc, unquote(message))

        assert error(collect_until(:turn_end)) == inspect(unquote(Macro.escape(reason)))
        refute Process.alive?(proc)
        assert_released(unquote(model))
        assert_receive {:DOWN, ^linked_ref, :process, _, down}
        assert down != :normal
      end
    end

    defp maybe_send_turn(_proc, nil), do: :ok

    defp maybe_send_turn(proc, message) do
      assert_receive {:conn, :turn, ^proc, _}
      send(proc, message)
    end
  end

  describe "program turn (#240)" do
    test "opens with origin :provider, takes a steer, and handles abort", %{core: core} do
      {session, pid, _hands, proc} = after_turn(core, "echo")
      send(proc, {:batch, [{:event, "p1", :turn_start}, {:event, "p1", {:text_delta, "bg"}}]})
      send(proc, {:batch, [{:event, "p1", @done}]})
      events = collect_until(:turn_end)
      assert [:turn_start | _] = Enum.map(events, & &1.type)
      assert Enum.all?(events, &(&1.turn_id == "p1"))
      assert %{origin: :provider} = hd(events).data
      assert final_text(events) == "bg"
      assert [:user, :assistant, :assistant] = Enum.map(state(pid).transcript, & &1.role)

      send(proc, {:batch, [{:event, "p2", :turn_start}]})
      collect_until(:turn_start)
      :ok = Session.steer(session, "more")
      assert_receive {:conn, :steer, ^proc, {:steer, "p2", _steer_id, "more"}}
      :ok = Session.abort(session)
      assert_receive {:conn, :interrupt, ^proc, {:interrupt, "p2"}}
      assert Process.alive?(proc)
    end

    # #319: a program turn dropped during a turn drops all its events while
    # keeping the turn's tool request and context request.
    test "during a turn drops its events while keeping tool and context", %{core: core} do
      {_s, _pid, _h, proc, turn_id} = prompt_turn(core, "context")
      p1 = for e <- [:turn_start, {:text_delta, "bg"}, @done], do: {:event, "p1", e}
      send(proc, {:batch, [{:event, turn_id, @upcase_req} | p1]})
      assert_receive {:conn, :tool_result, ^proc, {:tool_result, ^turn_id, "c1", {:ok, "HI"}}}
      send(proc, {:need_context, turn_id, "fresh"})
      assert_receive {:conn, :context, ^proc, {:context, ^turn_id, {:ok, _}}}
      events = collect_until(:turn_end)
      assert outcome(events) == :done
      assert Enum.all?(events, &(&1.turn_id == turn_id))
      assert texts(messages(events)) == ["one", "fresh", ""]
      assert Process.alive?(proc)
    end

    # #339: the session drops a program turn that starts in its wait: each tool
    # request gets `aborted`, its context request gets nothing, and a later
    # program turn opens.
    test "dropped in a wait aborts tool requests and lets a later turn open", %{core: core} do
      {_session, pid, _hands, proc} = after_turn(core, "busy_turn")
      send(pid, {:timeout, state(pid).idle, :idle_close})
      assert_receive {:conn, :tool_result, ^proc, {:tool_result, "p1", "c1", {:error, "aborted"}}}
      send(proc, {:tool_request, "p1", "c2", "upcase", %{"text" => "hi"}})
      assert_receive {:conn, :tool_result, ^proc, {:tool_result, "p1", "c2", {:error, "aborted"}}}
      refute_received {:conn, :context, _, _}
      send(proc, {:batch, [{:event, "p2", :turn_start}, {:event, "p2", @done}]})

      assert %{type: :turn_start, turn_id: "p2", data: %{origin: :provider}} =
               hd(collect_until(:turn_end))
    end

    test "dropped in switch close wait aborts closing process's tool requests", %{core: core} do
      {session, _pid, _hands, proc} = after_turn(core, "late_close")
      :ok = Session.set_model(session, "test/ok")
      assert_receive {:conn, :close, ^proc, :close}
      assert_receive {:held, _from}
      send(proc, {:batch, [{:event, "p1", :turn_start}, {:event, "p1", @upcase_req}]})
      assert_receive {:conn, :tool_result, ^proc, {:tool_result, "p1", "c1", {:error, "aborted"}}}
    end

    test "with a turn id that is not a valid id stops the provider process", %{core: core} do
      {_session, _pid, _hands, proc} = after_turn(core, "echo")
      ref = Process.monitor(proc)
      send(proc, {:batch, [{:event, "", :turn_start}]})
      assert_receive {:DOWN, ^ref, :process, _, _}
    end
  end

  describe "idle close" do
    test "closes program after idle time; next turn starts a new one", %{core: core} do
      {session, _pid, _hands, proc} = after_turn(core, "echo", idle: 100)
      ref = Process.monitor(proc)
      assert_receive {:conn, :idle_close, ^proc, :idle_close}
      assert_receive {:DOWN, ^ref, :process, _, _}
      assert_receive {:release, :deliver, [{:report, _}]}
      :ok = Session.prompt(session, "two")
      assert_restarted_echo(proc, "echo")
    end

    @idle_ms 2_000

    # The test sees the end of the turn after it happens, so the check that the
    # idle time starts again leaves 1,000 ms of it as the margin for load.
    @load_idle_ms 1_000

    @tag :slow
    test "is never sent while a turn runs, and idle time restarts at its end", %{core: core} do
      {_s, _pid, _h, proc, turn_id} = prompt_turn(core, "hang", idle: @idle_ms)
      refute_receive {:conn, :idle_close, _, _}, @idle_ms + 1_000
      send(proc, {:finish, turn_id})
      collect_until(:turn_end)
      refute_receive {:conn, :idle_close, _, _}, @idle_ms - @load_idle_ms
      assert_receive {:conn, :idle_close, ^proc, :idle_close}
    end

    test "is 30 minutes by default", %{core: core} do
      {:ok, session} = Session.start(core, model: "conn/echo")
      assert state(Session.pid(session)).provider_ms.idle == 1_800_000
    end

    test "the end of an abort arms the timer again", %{core: core} do
      {session, _pid, _h, proc, _tid} = prompt_turn(core, "hang", idle: 100)
      refute_receive {:conn, :idle_close, _, _}, 200
      :ok = Session.abort(session)
      assert_receive {:conn, :interrupt, ^proc, _}
      assert_receive {:conn, :idle_close, ^proc, :idle_close}
    end

    test "a :busy answer keeps the program and arms the timer again", %{core: core} do
      {session, _pid, _hands, proc} = after_turn(core, "busy", idle: 100)
      assert_receive {:conn, :idle_close, ^proc, :idle_close}
      assert_receive {:conn, :idle_close, ^proc, :idle_close}
      assert Process.alive?(proc)
      assert final_text(turn(session, "two")) == "echo:prepared|two"
      assert_receive {:conn, :turn, ^proc, _}
      refute_received {:conn, :init, _, _}
    end

    test "a prompt during the idle close waits and runs on a new program", %{core: core} do
      {session, _pid, _hands, proc} = after_turn(core, "late_idle", idle: 100)
      assert_receive {:conn, :idle_close, ^proc, :idle_close}
      assert_receive {:held, from}
      :ok = Session.prompt(session, "two")
      send(proc, {:answer, from, :ok})
      assert_restarted_echo(proc, "late_idle")
      refute Process.alive?(proc)
    end

    # #219: a session end during a wait closes the provider process within the
    # close bound, and the hands release it before they stop.
    for model <- ["late_idle", "busy"] do
      test "#{model}: Core stop during idle close closes and releases program", %{core: core} do
        {_session, _pid, hands, proc} = after_turn(core, unquote(model), idle: 100)
        assert_receive {:conn, :idle_close, ^proc, :idle_close}
        assert_core_stop(core, proc, hands)
      end
    end

    test "Core stop during interrupt of abort closes and releases program", %{core: core} do
      {session, _pid, hands, proc, _tid} = prompt_turn(core, "late_interrupt")
      # The abort returns only after the interrupt answer, which is held.
      {:ok, _} = Task.start(fn -> Session.abort(session) end)
      assert_receive {:conn, :interrupt, ^proc, _}
      assert_receive {:held, _from}
      assert_core_stop(core, proc, hands)
    end

    test "an idle close that blocks is killed at the close bound", %{core: core} do
      {session, _pid, _hands, proc} = after_turn(core, "block_idle", idle: 100, close: 200)
      ref = Process.monitor(proc)
      assert_receive {:conn, :idle_close, ^proc, :idle_close}
      :ok = Session.prompt(session, "two")
      assert_receive {:DOWN, ^ref, :process, _, :killed}
      assert_restarted_echo(proc, "block_idle")
    end
  end

  # #227: a turn of a `Helyx.Provider.Loop` provider checks the context of each
  # plugin like a harness turn.
  describe "the context check of a Loop turn" do
    test "bad context from plugins fails a local turn, and next turn succeeds", %{core: core} do
      {:ok, session} = Session.start(core, model: "test/system")
      {:ok, _, _} = Session.subscribe(session)

      for {prompt, kind} <- @bad_contexts do
        assert error(turn(session, prompt)) == inspect({:bad_context, kind}), prompt
        assert final_text(turn(session, "two")) == "prepared", prompt
      end
    end
  end

  defp switch_from_label(core, model) do
    {session, pid, _hands} = start(core, "label")
    %{resume_id: id} = label(turn(session, "one"))
    :ok = Session.set_model(session, "conn/#{model}")
    :ok = Session.prompt(session, "two")
    assert_receive {:conn, :init, proc, {^model, _, opts}}
    assert opts[:resume_id] == id
    {session, pid, proc, id}
  end

  # #510: the resume id belongs to the provider process, not to the turn that
  # started it.
  test "resume id lost during aborted start is lost at the next turn", %{core: core} do
    {session, _pid, proc, id} = switch_from_label(core, "lost_label")
    :ok = Session.abort(session)
    assert outcome(collect_until(:turn_end)) == :aborted
    send(proc, :started)
    events = turn(session, "three")
    assert_receive {:conn, :turn, ^proc, _request}
    assert %{resume_id: fresh, lost: true} = label(events)
    assert fresh != id
  end

  # #518: only the live provider process of the session records its resume id
  # in the wait. A held interrupt answer holds the wait open.
  describe "a resume id in the wait after its turn" do
    test "after an abort is recorded, and the client gets lost: true at once", %{core: core} do
      {session, pid, proc, _id} = switch_from_label(core, "late_interrupt")
      assert_receive {:conn, :turn, ^proc, {:turn, turn_id, _}}
      abort = Task.async(fn -> Session.abort(session) end)
      assert_receive {:held, from}
      assert outcome(collect_until(:turn_end)) == :aborted

      # A message of another pid, or of another turn, records nothing.
      send(pid, {:resume_id, self(), turn_id, "other", 0})
      stale = {:event, "another turn", {:resume_id, "stale", 0}}
      fresh = {:event, turn_id, {:resume_id, "fresh", 0}}
      send(proc, {:batch, [stale, fresh, {:reply, from, :ok}]})
      assert :ok = Task.await(abort, wait_ms())
      assert_receive {:helyx_event, %Helyx.Event{type: :resume_id, turn_id: ^turn_id} = event}
      assert %{resume_id: "fresh", lost: true} = event.data
      refute_received {:helyx_event, %Helyx.Event{type: :resume_id}}
      assert %{"conn" => {"fresh", _count, nil}} = state(pid).resume_ids

      # After the wait, idle and in the next turn, a resume id of the aborted
      # turn records nothing.
      send(proc, {:batch, [{:event, turn_id, {:resume_id, "idle", 0}}]})
      :ok = Session.prompt(session, "three")
      assert_receive {:conn, :turn, ^proc, {:turn, next, _}}
      later = {:event, turn_id, {:resume_id, "later", 0}}
      send(proc, {:batch, [later, {:event, next, @done}]})
      refute Enum.any?(collect_until(:turn_end), &(&1.type == :resume_id))
      refute_received {:helyx_event, %Helyx.Event{type: :resume_id}}
      assert %{"conn" => {"fresh", _count, nil}} = state(pid).resume_ids
    end

    # A second context request is a bad action: the session stops the process,
    # which is `:ending` in the wait of its turn. The session is held until the
    # resume id after it is in its mailbox.
    test "of a provider process that ends is dropped", %{core: core} do
      {session, pid, _h, proc, turn_id} = prompt_turn(core, "late_interrupt")
      :ok = :sys.suspend(pid)
      need = {:need_context, turn_id}
      send(proc, {:batch, [need, need, {:event, turn_id, {:resume_id, "late", 0}}]})
      send(proc, {:ping, self()})
      assert_receive :pong
      :ok = :sys.resume(pid)
      assert outcome(collect_until(:turn_end)) == :error
      :ok = Session.abort(session)
      refute_received {:helyx_event, %Helyx.Event{type: :resume_id}}
      assert state(pid).resume_ids == %{}
    end
  end
end
