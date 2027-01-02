defmodule Helyx.Session.HooksTest do
  # The chain of `before_tool` and `after_tool` hooks around a Helyx tool
  # call.
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2, snapshot: 1]
  import Helyx.Test.SessionCase, only: [start_core: 2, stop_session: 2]

  alias Helyx.{Message, Session}
  alias Helyx.Test.Hook

  @tools [Helyx.Test.Tool.Upcase, Helyx.Test.Tool.Ask]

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
               execution_id: exec_id,
               message_id: msg_id,
               turn_id: ^tid,
               provider: nil,
               session_id: ^sid1,
               cwd: cwd
             } = input

      assert is_binary(msg_id) and exec_id == "#{msg_id}:0"
      assert is_nil(cwd)

      base = %{
        "type" => "hook",
        "point" => "before_tool",
        "turn_id" => tid,
        "call_id" => "c1",
        "execution_id" => exec_id,
        "message_id" => msg_id
      }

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

      # :pass abstains without persisting an entry; the next deciding hook gets full tool/args,
      # and an all-:pass chain still runs a Helyx-owned tool with zero entries recorded.
      Hook.script(core, Hook.A, :before_tool, fn _ -> :pass end)
      Hook.script(core, Hook.B, :before_tool, fn _ -> {:allow, "decided"} end)
      {_sid4, events4} = run_turn(core, "loop", sessions_dir: dir)
      turn4 = List.last(events4).turn_id
      assert [{"c1", false, "HI"}, {"c2", true, "unknown tool: nope"}] = results(events4)

      assert [
               %{
                 "hook" => "Helyx.Test.Hook.B",
                 "answer" => "allow",
                 "reason" => "decided",
                 "tool" => "upcase",
                 "arguments" => ~s({"text":"hi"})
               }
             ] = for(%{"turn_id" => ^turn4} = e <- hook_entries(dir), do: e)

      Hook.script(core, Hook.B, :before_tool, fn _ -> :pass end)
      {_sid5, events5} = run_turn(core, "loop", sessions_dir: dir)
      turn5 = List.last(events5).turn_id
      assert [{"c1", false, "HI"}, {"c2", true, "unknown tool: nope"}] = results(events5)
      assert [] == for(%{"turn_id" => ^turn5} = e <- hook_entries(dir), do: e)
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
    test "a resume ignores hook entries in the store", %{tmp_dir: dir} do
      core = core([Hook.A], @tools, sessions_dir: dir)
      {session, ref} = run(core, "loop", sessions_dir: dir)
      collect_until(:turn_end)
      transcript = snapshot(session).messages
      stop(session, ref)

      {:ok, resumed, _} = Session.resume(core, id: session.id, sessions_dir: dir)
      assert Enum.map(snapshot(resumed).messages, & &1.id) == Enum.map(transcript, & &1.id)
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

  describe "hook task lifecycle" do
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

    @tag :slow
    test "timer server kills hook at its limit while session is suspended, with a cancel release" do
      core = core([Hook.A])
      test = self()
      script_hold_block(core, Hook.A, :before_tool, :hook_task)

      {session, _ref} = run(core, "loop")
      assert_receive {:hook_task, hook_task}
      pid = Session.pid(session)
      ref = Process.monitor(hook_task)
      :erlang.suspend_process(pid)
      # The kill at 2,000 ms comes from the timer server, not from the session.
      assert_receive {:DOWN, ^ref, :process, ^hook_task, :killed}, 5_000
      :erlang.resume_process(pid)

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
      pid = Session.pid(session)

      # A request from a process that is not a call Task gets no answer, and session lives.
      request = %{
        module: Hook.A,
        ms: 100,
        point: :before_tool,
        input: %{},
        record: nil,
        context: %{}
      }

      assert catch_exit(GenServer.call(pid, {:hook, request}, 200))
      assert Process.alive?(pid)

      %{tasks: tasks} = :sys.get_state(pid).runs
      [call_task] = for {_ref, %{task: task, kind: {:call, "c1"}}} <- tasks, do: task.pid
      ref = Process.monitor(hook_task)
      Process.exit(call_task, :kill)

      assert_receive {:DOWN, ^ref, :process, ^hook_task, _reason}
      assert_receive {:released, Hook.A, [{^test, :handle}], :cancel}
      assert [{"c1", true, "tool crashed: :killed"} | _] = results(collect_until(:turn_end))
    end
  end

  describe "asks" do
    test "hook asks deliver answers and background runs cannot ask as a later call" do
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

      # A backgrounded run cannot ask as a later call that reuses its call_id ("1").
      core2 = core([Hook.Before], [Helyx.Test.Tool.BgAsk, Helyx.Test.Tool.GateWait])
      test = self()

      Hook.script(core2, Hook.Before, :before_tool, fn _ ->
        send(test, {:before, self()})
        receive do: (:go -> :allow)
      end)

      gate = Helyx.Test.Gate.open()
      {_s2, _ref2} = run(core2, "reuse." <> gate)
      assert_receive {:before, first}
      send(first, :go)
      assert_receive {:bg, bg_run}
      assert_receive {:before, second}
      send(second, :go)
      assert_receive {:call, call}
      send(bg_run, :go)
      assert_receive {:bg_ask, {:error, :not_running}}
      send(call, :go)
      collect_until(:turn_end)
    end

    @tag :capture_log
    test "killing an asking hook ends its ask and continues after_tool chain" do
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

      # The after_tool chain goes on past a failed hook and ends its ask before the next hook runs.
      test = self()
      Hook.script(core, Hook.B, :before_tool, fn _ -> :allow end)
      script_ask(core, Hook.B, :after_tool)

      Hook.script(core, Hook.A, :after_tool, fn _ ->
        send(test, :after_a_ran)
        :keep
      end)

      {s2, _ref2} = run(core, "loop")
      assert_receive {:asking, hook2}
      [%{ask_id: id2}] = await_event(:ask)
      Process.exit(hook2, :kill)

      assert [%{ask_id: ^id2, outcome: :ended}] = await_event(:ask_end)
      assert_receive :after_a_ran
      collect_until(:turn_end)
      assert snapshot(s2).asks == []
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
