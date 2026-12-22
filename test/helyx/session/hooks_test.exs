defmodule Helyx.Session.HooksTest do
  # The chain of `before_tool` and `after_tool` hooks around a Helyx tool
  # call (ADR 0013, docs/features/hooks.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2, snapshot: 1, wait_until: 1]
  import Helyx.Test.SessionCase, only: [mailbox: 1, start_core: 2, stop_session: 2]

  alias Helyx.{Message, Session}
  alias Helyx.Test.Hook

  @tools [Helyx.Test.Tool.Upcase, Helyx.Test.Tool.Ask]

  # Margin for waiting on a message that must not arrive even on a loaded machine.
  @load_ms 300

  # Hooks report to a proxy so the test process stays free for `Gate.open/0`.
  defp core(hooks, tools \\ @tools, opts \\ []) do
    core = start_core([Helyx.Test.Provider | tools ++ hooks], opts)
    Hook.proxy(core, self())
    core
  end

  defp run(core, model, opts \\ []) do
    {:ok, session} = Session.start(core, [model: "test/#{model}"] ++ opts)
    {:ok, _snapshot, ref} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    {session, ref}
  end

  defp stop(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  defp run_turn(core, model, opts \\ []) do
    {session, ref} = run(core, model, opts)
    events = collect_until(:turn_end)
    stop(session, ref)
    {session.id, events}
  end

  defp await_event(type), do: of_type(collect_until(type), type)

  defp results(events) do
    for %{message: m} <- of_type(events, :tool_execution_end),
        do: {m.tool_call_id, m.is_error, Message.text(m)}
  end

  defp hook_record(point, call_id, outcome, pid \\ nil),
    do: %{point: point, call_id: call_id, hook: Hook.A, outcome: outcome, call: nil, pid: pid}

  defp script_ask(core, module, point) do
    test = self()

    Hook.script(core, module, point, fn _ ->
      send(test, {:asking, self()})
      Helyx.Hook.ask(%{"q" => 1})
    end)
  end

  defp script_hold_block(core, module, point, tag) do
    test = self()

    Hook.script(core, module, point, fn _ ->
      :ok = Helyx.Tool.hold({test, :handle})
      send(test, {tag, self()})
      Process.sleep(:infinity)
    end)
  end

  defp start_suspended_at_before(core, module, model) do
    test = self()

    Hook.script(core, module, :before_tool, fn _ ->
      send(test, {:before, self()})
      receive do: (:go -> :allow)
    end)

    {session, ref} = run(core, model)
    pid = Session.pid(session)
    assert_receive {:before, before}
    :ok = :sys.suspend(pid)
    send(before, :go)
    {session, ref, pid}
  end

  defp after_record(pid) do
    Enum.find_value(mailbox(pid), fn
      {:asker, _turn_id, hook, {:hook, "c1"}} -> hook
      _other -> nil
    end)
  end

  defp mailbox_index(pid, fun), do: Enum.find_index(mailbox(pid), fun)

  defp hook_entries(dir) do
    case Helyx.Store.with_db(dir, &Helyx.Store.list_entries/1) do
      {:ok, {:ok, rows}} -> for %{type: "hook", payload: entry} <- rows, do: entry
      _ -> []
    end
  end

  describe "before_tool" do
    @tag :tmp_dir
    test "allows with full then compact entries; denies short-circuit and cut long reasons",
         %{tmp_dir: dir} do
      core = core([Hook.A, Hook.B], @tools, sessions_dir: dir)
      Hook.script(core, Hook.B, :before_tool, fn _ -> {:allow, "fine"} end)
      {sid1, events} = run_turn(core, "loop", sessions_dir: dir)
      tid = List.last(events).turn_id

      assert [{"c1", false, "HI"}, {"c2", true, "unknown tool: nope"}] = results(events)
      assert_receive {:hook, Hook.A, :before_tool, input}
      assert_receive {:hook, Hook.B, :before_tool, %{session_id: ^sid1}}

      assert %{
               tool: "upcase",
               arguments: %{"text" => "hi"},
               call_id: "c1",
               turn_id: ^tid,
               provider: nil,
               session_id: ^sid1,
               cwd: cwd
             } = input

      assert is_binary(cwd)
      base = %{"type" => "hook", "point" => "before_tool", "turn_id" => tid, "call_id" => "c1"}
      assert [first, second | _] = hook_entries(dir)

      assert first ==
               Map.merge(base, %{
                 "hook" => "Helyx.Test.Hook.A",
                 "answer" => "allow",
                 "reason" => nil,
                 "tool" => "upcase",
                 "arguments" => ~s({"text":"hi"}),
                 "arguments_cut" => false
               })

      # Later entries of the chain hold the call id only.
      b_entry = %{"hook" => "Helyx.Test.Hook.B", "answer" => "allow", "reason" => "fine"}
      assert second == Map.merge(base, b_entry)

      # A deny wins: the call does not run, and no later hook or after_tool is asked.
      Hook.script(core, Hook.A, :before_tool, fn %{tool: tool} -> {:deny, "no #{tool}"} end)
      {sid2, events2} = run_turn(core, "loop", sessions_dir: dir)
      turn2 = List.last(events2).turn_id

      assert [{"c1", true, "the hook Helyx.Test.Hook.A denied the call: no upcase"} | _] =
               results(events2)

      refute_received {:hook, Hook.B, :before_tool, %{session_id: ^sid2}}
      refute_received {:hook, _, :after_tool, %{session_id: ^sid2, call_id: "c1"}}

      assert [%{"answer" => "deny", "reason" => "no upcase", "call_id" => "c1"}] =
               for(%{"turn_id" => ^turn2} = e <- hook_entries(dir), do: e)

      # A deny reason over the result bound is cut as a result.
      reason = String.duplicate("é", 40_000)
      Hook.script(core, Hook.A, :before_tool, fn _ -> {:deny, reason} end)
      {_sid, events3} = run_turn(core, "loop")

      assert [{"c1", true, text} | _] = results(events3)
      assert byte_size(text) <= Message.max_result_bytes() and String.valid?(text)
      assert text =~ "[cut to"
    end

    @tag :tmp_dir
    test "failed or timed-out hooks fail closed, skip later hooks, and record entries",
         %{tmp_dir: dir} do
      core = core([Hook.A, Hook.B])
      bad_contract = "it returned a value outside its contract"

      for {answer, how} <- [
            {fn _ -> raise "boom" end, "boom"},
            {fn _ -> exit(:gone) end, "exit"},
            {fn _ -> :yes end, bad_contract},
            {fn _ -> {:deny, <<255>>} end, bad_contract},
            {fn _ -> {:allow, :atom} end, bad_contract}
          ] do
        Hook.script(core, Hook.A, :before_tool, answer)
        {sid, events} = run_turn(core, "loop")

        assert [{"c1", true, text} | _] = results(events)
        assert text =~ "the hook Helyx.Test.Hook.A failed: "
        assert text =~ how
        assert text =~ "; the call was not run"
        refute_received {:hook, Hook.B, :before_tool, %{session_id: ^sid, call_id: "c1"}}
      end

      short = core([Hook.Short, Hook.B], @tools, sessions_dir: dir)
      Hook.script(short, Hook.Short, :before_tool, fn _ -> Process.sleep(:infinity) end)
      {sid, events} = run_turn(short, "loop", sessions_dir: dir)

      assert [{"c1", true, text} | _] = results(events)

      assert text ==
               "the hook Helyx.Test.Hook.Short failed: it ran past its limit of 100 ms; " <>
                 "the call was not run"

      refute_received {:hook, Hook.B, :before_tool, %{session_id: ^sid, call_id: "c1"}}

      assert [%{"answer" => "failed", "reason" => "it ran past its limit of 100 ms"} | _] =
               hook_entries(dir)
    end
  end

  describe "the hook entry" do
    @tag :tmp_dir
    test "reason and arguments are cut at 4,096 bytes on a character boundary", %{tmp_dir: dir} do
      at_bound = String.duplicate("a", 4_096)
      assert Helyx.Session.HookEntry.cut(at_bound) == {at_bound, false}
      assert Helyx.Session.HookEntry.cut(at_bound <> "a") == {at_bound, true}
      assert Helyx.Session.HookEntry.cut(at_bound <> "é") == {at_bound, true}

      core = core([Hook.A], @tools, sessions_dir: dir)

      Hook.script(core, Hook.A, :before_tool, fn _ ->
        {:allow, "x" <> String.duplicate("é", 3_000)}
      end)

      run_turn(core, "big_args", sessions_dir: dir)

      assert [%{"reason" => reason, "arguments" => arguments, "arguments_cut" => true}] =
               hook_entries(dir)

      # "x" and 2,047 "é" fill 4,095 bytes: the next "é" does not fit.
      assert reason == "x" <> String.duplicate("é", 2_047)
      # `{"text":"` is 9 bytes, then 2,043 "é" fill 4,095 bytes.
      assert arguments == ~s({"text":") <> String.duplicate("é", 2_043)
    end

    @tag :tmp_dir
    @tag :capture_log
    test "a resume reads no hook entry, and drops a bad one", %{tmp_dir: dir} do
      core = core([Hook.A], @tools, sessions_dir: dir)
      {session, ref} = run(core, "loop", sessions_dir: dir)
      collect_until(:turn_end)
      transcript = snapshot(session).messages
      stop(session, ref)

      bad = %{"type" => "hook", "point" => 1}
      :ok = Helyx.Store.append_entry(Helyx.Core.store(core), session.id, "hook", bad)

      {messages, log} =
        ExUnit.CaptureLog.with_log(fn ->
          {:ok, resumed, _} = Session.resume(core, id: session.id, sessions_dir: dir)
          snapshot(resumed).messages
        end)

      assert Enum.map(messages, & &1.id) == Enum.map(transcript, & &1.id)
      assert log =~ "a hook entry of the session store is not valid"
    end
  end

  describe "abort and late answer" do
    @tag :tmp_dir
    test "abort cancel-releases hook without entry, and a late answer writes with no notice",
         %{tmp_dir: dir} do
      core = core([Hook.A, Hook.B], @tools, sessions_dir: dir)
      test = self()
      Hook.script(core, Hook.A, :before_tool, fn _ -> {:allow, "first"} end)
      script_hold_block(core, Hook.B, :before_tool, :holding)

      {session, _ref} = run(core, "loop", sessions_dir: dir)
      assert_receive {:holding, _hook}
      :ok = Session.abort(session)
      assert_receive {:released, Hook.B, [{^test, :handle}], :cancel}
      assert %{data: %{outcome: :aborted}} = List.last(collect_until(:turn_end))
      assert [%{"hook" => "Helyx.Test.Hook.A", "reason" => "first"}] = hook_entries(dir)

      # As the hands send it after an abort raced it.
      record = hook_record(:after_tool, "c9", {:failed, "late"})
      send(Session.pid(session), {:hook_answer, "ended-turn", record})
      _ = snapshot(session)

      assert %{"turn_id" => "ended-turn", "answer" => "failed", "reason" => "late"} =
               List.last(hook_entries(dir))

      refute_received {:helyx_event, %{type: :notice}}
    end
  end

  describe "after_tool" do
    @tag :tmp_dir
    test "chains results, omits keeps, recovers from failure with notice, and cuts long results",
         %{tmp_dir: dir} do
      core = core([Hook.A, Hook.B], @tools, sessions_dir: dir)

      Hook.script(core, Hook.A, :after_tool, fn
        %{result: {:ok, text}} -> {:replace, {:error, text <> "!"}}
        _other -> :keep
      end)

      {sid1, events1} = run_turn(core, "loop", sessions_dir: dir)
      assert [{"c1", true, "HI!"}, {"c2", true, "unknown tool: nope"}] = results(events1)

      assert_receive {:hook, Hook.A, :after_tool,
                      %{session_id: ^sid1, call_id: "c1", result: {:ok, "HI"}}}

      assert_receive {:hook, Hook.B, :after_tool,
                      %{session_id: ^sid1, call_id: "c1", result: {:error, "HI!"}}}

      assert [
               %{
                 "hook" => "Helyx.Test.Hook.A",
                 "answer" => "replace",
                 "reason" => nil,
                 "call_id" => "c1",
                 "tool" => "upcase"
               }
             ] = for(%{"point" => "after_tool"} = e <- hook_entries(dir), do: e)

      # A failed hook keeps the result, emits a notice, and the next hook still runs.
      Hook.script(core, Hook.A, :after_tool, fn _ -> throw(:nope) end)

      Hook.script(core, Hook.B, :after_tool, fn %{result: {s, t}} ->
        {:replace, {s, t <> "+"}}
      end)

      {_sid, events2} = run_turn(core, "loop")
      assert [{"c1", false, "HI+"} | _] = results(events2)

      assert Enum.any?(of_type(events2, :notice), fn %{text: text} ->
               text =~ "the hook Helyx.Test.Hook.A failed after the call c1: "
             end)

      # A replaced result over the result bound is cut.
      big = String.duplicate("a", 100_000)
      Hook.script(core, Hook.A, :after_tool, fn _ -> {:replace, {:ok, big}} end)
      Hook.script(core, Hook.B, :after_tool, fn _ -> :keep end)
      {_sid, events3} = run_turn(core, "loop")
      assert [{"c1", false, text} | _] = results(events3)
      assert text =~ "[cut to "
      assert text =~ "aaaa"
      assert byte_size(text) > 1_000 and byte_size(text) <= Message.max_result_bytes()
    end

    test "runs once on a background start answer and preserves its status" do
      core = core([Hook.A], [Helyx.Test.Gate, Helyx.Test.Tool.Background])

      Hook.script(core, Hook.A, :after_tool, fn %{result: {:ok, text}} ->
        {:replace, {:error, "hooked " <> text}}
      end)

      run(core, "bg." <> Helyx.Test.Gate.open())
      assert_receive {:waiting, bg_run}

      assert [{"1", true, text}] = results(collect_until(:turn_end))
      assert text =~ ~r/\A<background id="\S+" status="started">\nhooked started /
      assert_receive {:hook, Hook.A, :after_tool, %{call_id: "1"}}

      send(bg_run, :go)
      collect_until(:turn_end)
      refute_received {:hook, Hook.A, :after_tool, _}
    end
  end

  describe "hook Tasks" do
    test "hook Task holds/releases handles and enforces tool-only and cross-process boundaries" do
      core = core([Hook.A], @tools ++ [Helyx.Test.Tool.HookAsk, Helyx.Test.Tool.NoPlace])
      test = self()

      # A call Task calling Helyx.Hook.ask/1 gets :not_running.
      {_sid, events1} = run_turn(core, "call.hook_ask")
      assert [{"c1", false, "not_running"}] = results(events1)

      # A start answer with no place skips after_tool on it; the error result gets them.
      {sid2, events2} = run_turn(core, "call.no_place")
      assert [{"c1", true, "started/1 needs a place from background/0"}] = results(events2)
      assert_receive {:hook, Hook.A, :after_tool, %{session_id: ^sid2, result: {:error, _}}}
      refute_received {:hook, Hook.A, :after_tool, %{session_id: ^sid2, result: {:ok, "phantom"}}}

      # Hook releases held handles before call, rejects tool-only APIs, and child has no hands.
      Hook.script(core, Hook.A, :before_tool, fn _ ->
        :ok = Helyx.Tool.hold({test, :handle})

        send(
          test,
          {:hook_checks, catch_error(Helyx.Tool.started("x")), Helyx.Tool.background(),
           Helyx.Tool.ask(%{"q" => 1})}
        )

        :allow
      end)

      Hook.script(core, Hook.A, :after_tool, fn _ ->
        context = Helyx.Tool.context()

        spawned =
          Task.async(fn ->
            Process.put(:helyx_call, context)
            Helyx.Hook.ask(%{"q" => 1})
          end)

        send(test, {:spawned, Task.await(spawned)})
        :keep
      end)

      {_sid, events3} = run_turn(core, "loop")

      assert_receive {:hook_checks, %ArgumentError{},
                      {:error, "only a tool call can run in the background"},
                      {:error, :not_running}}

      assert_receive {:released, Hook.A, [{^test, :handle}], :deliver}
      assert_receive {:spawned, {:error, :not_running}}
      assert [{"c1", false, "HI"} | _] = results(events3)
    end

    test "an unconfirmed release fails its hook and refuses the next hook start" do
      core = core([Hook.A, Hook.B])
      test = self()

      Hook.script(core, Hook.A, :after_tool, fn _ ->
        :ok = Helyx.Tool.hold({test, :stuck})
        {:replace, {:ok, "replaced"}}
      end)

      {_sid, events} = run_turn(core, "loop")

      # A's answer does not count: its handle is unconfirmed. B is refused.
      assert [{"c1", false, "HI"}, {"c2", true, text2}] = results(events)
      assert text2 =~ "could not be released; the call was not run"
      notices = for %{text: text} <- of_type(events, :notice), do: text

      assert Enum.any?(
               notices,
               &(&1 =~ "Hook.A failed after the call c1: a resource of the hook")
             )

      assert Enum.any?(notices, &(&1 =~ "Hook.B failed after the call c1: a resource from an"))
      refute_received {:hook, Hook.B, :after_tool, _}
    end
  end

  describe "the hands" do
    # The limit counts the wait of the hook for its go (hooks.md): a hook
    # that must hold before its kill has the 2,000 ms limit of Hook.A, the
    # margin for load, and waiting for that kill makes the test slow.
    @tag :slow
    test "timer server kills hook at its limit while hands are busy, with a cancel release" do
      core = core([Hook.A])
      test = self()
      script_hold_block(core, Hook.A, :before_tool, :hook_task)

      {session, _ref} = run(core, "loop")
      assert_receive {:hook_task, hook_task}
      hands = :sys.get_state(Session.pid(session)).hands
      ref = Process.monitor(hook_task)
      :erlang.suspend_process(hands)
      # The kill at 2,000 ms comes from the timer server, not from the hands.
      assert_receive {:DOWN, ^ref, :process, ^hook_task, :killed}, 5_000
      :erlang.resume_process(hands)

      assert_receive {:released, Hook.A, [{^test, :handle}], :cancel}
      assert [{"c1", true, text} | _] = results(collect_until(:turn_end))
      assert text =~ "past its limit of 2000 ms"
    end

    test "non-call hook request is ignored, and dying call Task kills and releases its hook" do
      core = core([Hook.A])
      test = self()
      script_hold_block(core, Hook.A, :after_tool, :hook_task)

      {session, _ref} = run(core, "loop")
      assert_receive {:hook_task, hook_task}
      hands = :sys.get_state(Session.pid(session)).hands

      # A request from a process that is not a call Task gets no answer, and hands live.
      request = %{
        module: Hook.A,
        ms: 100,
        point: :before_tool,
        input: %{},
        record: nil,
        context: %{}
      }

      assert catch_exit(GenServer.call(hands, {:hook, request}, 200))
      assert Process.alive?(hands)

      %{tasks: tasks} = :sys.get_state(hands)
      [call_task] = for {_ref, %{task: task, kind: {:call, "c1"}}} <- tasks, do: task.pid
      ref = Process.monitor(hook_task)
      Process.exit(call_task, :kill)

      assert_receive {:DOWN, ^ref, :process, ^hook_task, _reason}
      assert_receive {:released, Hook.A, [{^test, :handle}], :cancel}
      assert [{"c1", true, "tool crashed: :killed"} | _] = results(collect_until(:turn_end))
    end
  end

  describe "asks" do
    test "hook asks deliver answers and hook_answer closes an open ask before :DOWN" do
      core = core([Hook.A])

      Hook.script(core, Hook.A, :before_tool, fn
        %{tool: "ask"} ->
          {:ok, %{"ok" => ok}} = Helyx.Hook.ask(%{"allow?" => true})
          if ok, do: :allow, else: {:deny, "the user said no"}

        _other ->
          :allow
      end)

      {s1, ref1} = run(core, "ask")

      [%{ask_id: id, call_id: "a1", tool: "ask", request: %{"allow?" => true}}] =
        await_event(:ask)

      assert Session.answer(s1, id, %{"ok" => false}) == :ok
      assert [{"a1", true, text}] = results(collect_until(:turn_end))
      assert text == "the hook Helyx.Test.Hook.A denied the call: the user said no"
      stop(s1, ref1)

      script_ask(core, Hook.A, :before_tool)
      {s2, _ref2} = run(core, "ask")
      assert_receive {:asking, hook}
      assert %{data: %{ask_id: id2}, turn_id: turn_id} = List.last(collect_until(:ask))

      # Hands answer while the hook Task still lives, so no :DOWN can end the ask.
      record = hook_record(:before_tool, "a1", {:failed, "x"}, hook)
      send(Session.pid(s2), {:hook_answer, turn_id, record})

      assert [%{ask_id: ^id2, outcome: :ended}] = await_event(:ask_end)
      assert Process.alive?(hook)
      assert snapshot(s2).asks == []
      :ok = Session.abort(s2)
      collect_until(:turn_end)
    end

    # Kills the hook while it asks: a 100 ms hook could hit its limit before
    # asking, since the limit counts its wait for its go.
    @tag :capture_log
    test "killing an asking hook ends its ask and sends hook_answer before the next asker" do
      core = core([Hook.B, Hook.A])
      script_ask(core, Hook.B, :before_tool)

      {s1, ref1} = run(core, "ask")
      assert_receive {:asking, hook1}
      [%{ask_id: id}] = await_event(:ask)
      Process.exit(hook1, :kill)

      assert [%{ask_id: ^id, outcome: :ended}] = await_event(:ask_end)
      assert Session.answer(s1, id, %{}) == {:error, :not_waiting}
      assert [{"a1", true, text}] = results(collect_until(:turn_end))
      assert text =~ "the hook Helyx.Test.Hook.B failed"
      assert snapshot(s1).asks == []
      stop(s1, ref1)

      # The after_tool chain goes on past a failed hook; the answer with its pid
      # arrives before the next hook's asker record.
      Hook.script(core, Hook.B, :before_tool, fn _ -> :allow end)
      script_ask(core, Hook.B, :after_tool)

      {s2, _ref2} = run(core, "loop")
      pid = Session.pid(s2)
      assert_receive {:asking, hook2}
      collect_until(:ask)
      :ok = :sys.suspend(pid)
      Process.exit(hook2, :kill)

      next = &match?({:asker, _, _, {:hook, "c1"}}, &1)
      wait_until(fn -> mailbox_index(pid, next) != nil end)
      next_idx = mailbox_index(pid, next)
      answer_idx = mailbox_index(pid, &match?({:hook_answer, _, %{pid: ^hook2}}, &1))
      assert is_integer(answer_idx) and is_integer(next_idx) and answer_idx < next_idx

      :ok = :sys.resume(pid)
      collect_until(:turn_end)
    end

    test "hook Task and background run wait for session acknowledgement before proceeding" do
      test = self()
      core1 = core([Hook.A])

      Hook.script(core1, Hook.A, :after_tool, fn _ ->
        send(test, :after_ran)
        :keep
      end)

      {s1, ref1, pid1} = start_suspended_at_before(core1, Hook.A, "loop")

      # Hands started the after_tool hook and sent its record; it waits for the session.
      wait_until(fn -> after_record(pid1) != nil end)
      assert Process.alive?(after_record(pid1))
      refute_receive :after_ran, @load_ms

      :ok = :sys.resume(pid1)
      assert_receive :after_ran
      assert [{"c1", false, "HI"} | _] = results(collect_until(:turn_end))
      stop(s1, ref1)

      # Background run waits for its start answer to be taken and cannot ask as a later call "1".
      core2 = core([Hook.Before], [Helyx.Test.Tool.BgAsk, Helyx.Test.Tool.GateWait])
      gate = Helyx.Test.Gate.open()
      {_s2, _ref2, pid2} = start_suspended_at_before(core2, Hook.Before, "reuse." <> gate)

      wait_until(fn ->
        mailbox_index(pid2, &match?({:tool_result, _, "1", {:started, _, _}}, &1)) != nil
      end)

      refute_receive {:bg, _run}, @load_ms

      :ok = :sys.resume(pid2)
      assert_receive {:bg, bg_run}
      assert_receive {:before, second}
      send(second, :go)
      assert_receive {:call, call}
      send(bg_run, :go)
      assert_receive {:bg_ask, {:error, :not_running}}
      send(call, :go)
      collect_until(:turn_end)
    end

    test "an ask is taken at once while the hands release another Task" do
      core = core([], [Helyx.Test.Tool.SlowRelease, Helyx.Test.Tool.GateAsk])
      {session, _ref} = run(core, "release_ask." <> Helyx.Test.Gate.open())
      assert_receive {:ready, asker}
      # The hands are in the release of c1 until `releaser` gets :go.
      assert_receive {:releasing, releaser}
      send(asker, :go)

      assert [%{ask_id: id, call_id: "a1", request: %{"q" => "now"}}] = await_event(:ask)
      assert Session.answer(session, id, %{"ok" => true}) == :ok
      send(releaser, :go)

      assert Enum.sort(results(collect_until(:turn_end))) ==
               [{"a1", false, ~s({"ok":true})}, {"c1", false, "held"}]
    end
  end
end
