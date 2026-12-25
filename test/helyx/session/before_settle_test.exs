defmodule Helyx.Session.BeforeSettleTest do
  # The `before_settle` chain and the continue turn (ADR 0013,
  # docs/features/before-settle.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events,
    only: [collect_until: 1, messages: 1, of_type: 2, snapshot: 1, wait_until: 1]

  import Helyx.Test.SessionCase, only: [start_core: 2, stop_session: 2]

  alias Helyx.{Message, Session}
  alias Helyx.Test.Hook

  @conn_plugins [
    Helyx.Test.Connected,
    Helyx.Test.Gate,
    Helyx.Test.Tool.Background,
    Helyx.Test.Tool.SlowRelease
  ]

  # Margin for waiting on a message that must not arrive even on a loaded machine.
  @load_ms 300

  defp core(hooks, opts \\ []) do
    core = start_core([Helyx.Test.Provider | hooks], opts)
    Hook.proxy(core, self())
    core
  end

  defp proxy_register(name) do
    test = self()
    Process.register(spawn_link(fn -> forward(test) end), name)
  end

  defp forward(pid) do
    receive do: (msg -> send(pid, msg))
    forward(pid)
  end

  defp start_prompt(core, model, opts \\ []) do
    {:ok, session} = Session.start(core, [model: model] ++ opts)
    {:ok, _snapshot, ref} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    {session, ref}
  end

  defp run(core, model, opts \\ []), do: start_prompt(core, "test/#{model}", opts)

  defp stop(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  # A proxy gate so one test can open more than one (`Gate.open/0` names `self()`).
  defp gate do
    gate = :"gate_#{System.unique_integer([:positive])}"
    proxy_register(gate)
    Atom.to_string(gate)
  end

  defp connected(hooks) do
    core = core(@conn_plugins ++ hooks)
    proxy_register(Helyx.Test.Connected.controller(core))
    core
  end

  defp connect(core, model) do
    {session, ref} = start_prompt(core, "conn/#{model}")
    assert_receive {:conn, :turn, proc, {:turn, turn_id, _}}
    {session, proc, turn_id, ref}
  end

  defp background(proc, turn_id, gate, handles) do
    args = %{"gate" => gate, "handles" => handles}
    send(proc, {:tool_request, turn_id, "bg", "background", args})
    assert_receive {:waiting, run}
    assert_receive {:conn, :tool_result, ^proc, {:tool_result, ^turn_id, "bg", {:ok, start}}}
    [_, id] = Regex.run(~r/\A<background id="(\S+)"/, start)
    {run, id}
  end

  defp slow_release(proc, turn_id, gate) do
    send(proc, {:tool_request, turn_id, "slow", "slow_release", %{"gate" => gate}})
    assert_receive {:releasing, release}
    release
  end

  defp block_settle(core, hold \\ nil) do
    proxy = Hook.test_name(core)

    Hook.script(core, Hook.SettleA, :before_settle, fn _ ->
      if hold, do: :ok = Helyx.Tool.hold(hold)
      send(proxy, {:blocked, self()})
      receive do: (reply -> reply)
    end)
  end

  # `module` answers each of `answers` in turn, then settles.
  defp answers(core, module, answers) do
    {:ok, agent} = Agent.start_link(fn -> answers end)

    Hook.script(core, module, :before_settle, fn _input ->
      Agent.get_and_update(agent, fn
        [next | rest] -> {next, rest}
        [] -> {:settle, []}
      end)
    end)
  end

  defp await_event(type), do: of_type(collect_until(type), type)
  defp state(session), do: :sys.get_state(Session.pid(session))
  defp wait_state(session, pred), do: wait_until(fn -> pred.(state(session)) end)
  defp held_ends(session), do: Helyx.Session.Queue.counts(state(session).queue).held
  defp status(session), do: GenServer.call(Session.pid(session), :live).status
  defp idle(session), do: wait_until(fn -> status(session) == :idle end)
  defp users(events), do: for(%Message{role: :user} = m <- messages(events), do: m)

  defp has_origin?(msgs, id),
    do: Enum.any?(msgs, &match?(%Message{role: :user, origin: %{id: ^id}}, &1))

  defp due_chain_behind_hands(session) do
    wait_state(
      session,
      &match?(
        %{phase: %{wait: %{cleanup: cleanup, settle: {:due, _, _}}}} when cleanup != nil,
        &1
      )
    )
  end

  defp hook_entries(dir) do
    case Helyx.Store.with_db(dir, &Helyx.Store.list_entries/1) do
      {:ok, {:ok, rows}} -> for %{type: "hook", payload: entry} <- rows, do: entry
      _ -> []
    end
  end

  describe "the continue" do
    @tag :tmp_dir
    test "starts next turn, short-circuits later hooks, rejects ask, records entry, and resumes",
         %{tmp_dir: dir} do
      core = core([Hook.SettleA, Hook.SettleB], sessions_dir: dir)
      test = self()
      answers(core, Hook.SettleA, [{:continue, "the tests fail"}])

      Hook.script(core, Hook.SettleB, :before_settle, fn _ ->
        send(test, {:ask, Helyx.Hook.ask(%{"q" => 1}), Helyx.Tool.context()})
        :settle
      end)

      cwd = Path.join(dir, "work")
      File.mkdir_p!(cwd)
      {session, ref} = run(core, "ok", sessions_dir: dir, cwd: cwd)
      sid = session.id

      turn_id = List.last(collect_until(:turn_end)).turn_id
      assert_receive {:hook, Hook.SettleA, :before_settle, input}

      assert input == %{
               session_id: sid,
               turn_id: turn_id,
               last_user_id: turn_id,
               stop_reason: :end_turn,
               cwd: cwd
             }

      second = collect_until(:turn_end)
      assert [%{origin: %{kind: :hook, id: "Helyx.Test.Hook.SettleA"}} = user] = users(second)
      assert Message.text(user) == "the tests fail"
      second_id = List.last(second).turn_id
      assert second_id != turn_id

      # First continue ended turn 1's chain; turn 2 settles at A and runs B.
      assert_receive {:hook, Hook.SettleA, :before_settle, %{turn_id: ^second_id}}
      assert_receive {:hook, Hook.SettleB, :before_settle, %{turn_id: ^second_id}}
      refute_received {:hook, Hook.SettleB, :before_settle, %{turn_id: ^turn_id}}
      assert_receive {:ask, {:error, :not_running}, context}

      assert %{
               core: ^core,
               session_id: ^sid,
               tools: [],
               tool: nil,
               call_id: nil,
               model: "test/ok",
               provider_opts: [],
               model_context: nil
             } = context

      idle(session)
      refute_receive {:helyx_event, %{type: :turn_start}}, @load_ms

      # One entry: the continue; a settle is not written.
      assert hook_entries(dir) == [
               %{
                 "type" => "hook",
                 "point" => "before_settle",
                 "turn_id" => turn_id,
                 "call_id" => nil,
                 "hook" => "Helyx.Test.Hook.SettleA",
                 "answer" => "continue",
                 "reason" => nil
               }
             ]

      # The message of the continue reads back with its origin.
      stop(session, ref)
      {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, cwd: cwd)

      assert [_go, %{origin: %{kind: :hook, id: "Helyx.Test.Hook.SettleA"}}] =
               for(%Message{role: :user} = m <- snapshot(resumed).messages, do: m)
    end

    test "joins steers, runs ahead of queued follow-ups, and waits behind queued compaction" do
      core = core([Hook.SettleA])
      block_settle(core)
      {session, _ref} = run(core, "ok")
      collect_until(:turn_end)
      assert_receive {:blocked, hook}

      # Wait lasts while chain runs: prompt queues as follow-up, steer joins continue.
      assert status(session) == :running
      :ok = Session.prompt(session, "later")
      :ok = Session.steer(session, "now")
      send(hook, {:continue, "again"})

      assert [%{origin: %{kind: :hook}}, steer] = users(collect_until(:turn_end))
      assert Message.text(steer) == "now"
      assert state(session).queue.hook_turns == 1
      assert_receive {:blocked, hook}
      send(hook, :settle)

      # The follow-up, a client message, resets the hook_turns count.
      assert [%{origin: %{kind: :user}} = user] = users(collect_until(:turn_end))
      assert Message.text(user) == "later"
      assert state(session).queue.hook_turns == 0

      # A compaction queued while the chain runs starts before the continue turn.
      assert_receive {:blocked, hook}
      :ok = Session.compact(session)
      send(hook, {:continue, "again"})

      assert [%{origin: :compaction}] = await_event(:turn_start)
      collect_until(:turn_end)
      assert [%{origin: %{kind: :hook}}] = users(collect_until(:turn_end))
      assert_receive {:blocked, hook}
      send(hook, :settle)
      idle(session)
    end

    @tag :tmp_dir
    test "at most 8 turns in a row start from a continue; a client message resets it",
         %{tmp_dir: dir} do
      core = core([Hook.SettleA], sessions_dir: dir)
      Hook.script(core, Hook.SettleA, :before_settle, fn _ -> {:continue, "more"} end)
      {session, _ref} = run(core, "ok", sessions_dir: dir)

      events = for _ <- 1..9, e <- collect_until(:turn_end), do: e
      assert length(of_type(events, :turn_start)) == 9
      assert length(for %{origin: %{kind: :hook}} <- users(events), do: true) == 8

      idle(session)
      refute_receive {:helyx_event, %{type: :turn_start}}, @load_ms
      assert_receive {:helyx_event, %{type: :notice, turn_id: nil, data: %{text: text}}}

      assert text ==
               "the hook Helyx.Test.Hook.SettleA asked for one more turn past the limit " <>
                 "of 8 turns in a row that hooks start; the session settled"

      # The continue past the count is written too: a log of answers.
      assert length(hook_entries(dir)) == 9

      # A client message resets the count: 8 more.
      :ok = Session.prompt(session, "go on")
      events = for _ <- 1..9, e <- collect_until(:turn_end), do: e
      assert length(for %{origin: %{kind: :hook}} <- users(events), do: true) == 8
      idle(session)
    end
  end

  describe "a failed hook" do
    @tag :tmp_dir
    test "fails open with notice, records entries, and enforces max_text_bytes boundary",
         %{tmp_dir: dir} do
      core = core([Hook.SettleA, Hook.SettleB], sessions_dir: dir)
      max = Session.Input.max_text_bytes()
      at_bound = String.duplicate("a", max)
      bad_contract = "it returned a value outside its contract"

      for {answer, how} <- [
            {fn _ -> raise "boom" end, "boom"},
            {fn _ -> :yes end, bad_contract},
            {fn _ -> {:continue, <<255>>} end, bad_contract},
            {fn _ -> {:continue, at_bound <> "a"} end, bad_contract}
          ] do
        Hook.script(core, Hook.SettleA, :before_settle, answer)
        {session, ref} = run(core, "ok", sessions_dir: dir)
        sid = session.id
        collect_until(:turn_end)

        assert_receive {:hook, Hook.SettleB, :before_settle, %{session_id: ^sid}}
        idle(session)
        assert_receive {:helyx_event, %{type: :notice, turn_id: nil, data: %{text: notice}}}
        refute_received {:helyx_event, %{type: :notice}}
        refute_received {:helyx_event, %{type: :turn_start}}
        assert notice =~ "the hook Helyx.Test.Hook.SettleA failed before the session settled: "
        assert notice =~ how
        stop(session, ref)
      end

      entries = hook_entries(dir)
      assert length(entries) == 4

      assert Enum.all?(
               entries,
               &match?(%{"point" => "before_settle", "answer" => "failed", "call_id" => nil}, &1)
             )

      # A continue text at the exact client bound starts a turn.
      answers(core, Hook.SettleA, [{:continue, at_bound}])
      {session, _ref} = run(core, "ok")
      collect_until(:turn_end)
      assert [%{origin: %{kind: :hook}} = user] = users(collect_until(:turn_end))
      assert byte_size(Message.text(user)) == max
      idle(session)
    end

    # The limit counts the wait of the hook for its go (hooks.md): a hook
    # that must hold before its kill has the 2,000 ms limit of SettleA, the
    # margin for load, and waiting for that kill makes the test slow.
    @tag :slow
    test "a hook past its limit fails, its handles are released, and the session settles" do
      core = core([Hook.SettleA])
      test = self()

      Hook.script(core, Hook.SettleA, :before_settle, fn _ ->
        :ok = Helyx.Tool.hold({test, :held})
        Process.sleep(:infinity)
      end)

      {session, _ref} = run(core, "ok")
      collect_until(:turn_end)

      assert_receive {:released, Hook.SettleA, [{^test, :held}], :cancel}
      assert_receive {:helyx_event, %{type: :notice, turn_id: nil, data: %{text: notice}}}
      assert notice =~ "it ran past its limit of 2000 ms"
      idle(session)
    end
  end

  describe "the chain does not run" do
    test "after an abort, a failure, or a compaction turn" do
      core = core([Hook.SettleA])
      {session, _ref} = run(core, "hang")
      assert_receive {:helyx_event, %{type: :message_update}}
      :ok = Session.abort(session)
      collect_until(:turn_end)

      :ok = Session.set_model(session, "test/crash")
      :ok = Session.prompt(session, "again")
      assert [%{outcome: :error}] = await_event(:turn_end)

      :ok = Session.set_model(session, "test/ok")
      :ok = Session.compact(session)
      assert [%{origin: :compaction}] = await_event(:turn_start)
      collect_until(:turn_end)

      idle(session)
      refute_receive {:hook, Hook.SettleA, :before_settle, _}, @load_ms
    end
  end

  describe "an abort with background runs" do
    test "while the chain runs ends the hook, releases handles, and revokes the background run" do
      core = connected([Hook.SettleA])
      test = self()
      block_settle(core, {test, :held})

      {session, proc, turn_id, _ref} = connect(core, "tools")
      {bg_run, id} = background(proc, turn_id, gate(), [%{"gate" => gate()}])
      send(proc, {:finish, turn_id})
      collect_until(:turn_end)
      assert_receive {:blocked, hook}
      hook_ref = Process.monitor(hook)
      run_ref = Process.monitor(bg_run)

      abort = Task.async(fn -> Session.abort(session) end)
      assert_receive {:released, Hook.SettleA, [{^test, :held}], :cancel}
      assert_receive {:DOWN, ^hook_ref, :process, ^hook, _reason}
      assert_receive {:waiting, releaser}
      send(releaser, :go)
      assert :ok = Task.await(abort)

      assert_receive {:DOWN, ^run_ref, :process, ^bg_run, _reason}
      assert status(session) == :idle
      refute_receive {:helyx_event, %{type: :turn_start}}, @load_ms
      refute has_origin?(snapshot(session).messages, id)
    end

    test "with a due chain behind hands revokes after cancel and drops behind a dying provider" do
      core = connected([Hook.SettleA])
      proxy = Hook.test_name(core)

      Hook.script(core, Hook.SettleA, :before_settle, fn _ ->
        send(proxy, {:hook_called, self()})
        :settle
      end)

      # With a cancel pending, revoke waits for both the cancel and the run's release.
      {s1, proc1, turn1, ref1} = connect(core, "tools")
      {bg_run, _id} = background(proc1, turn1, gate(), [%{"gate" => gate()}])
      release1 = slow_release(proc1, turn1, gate())

      send(proc1, {:finish, turn1})
      due_chain_behind_hands(s1)
      run_ref = Process.monitor(bg_run)
      abort1 = Task.async(fn -> Session.abort(s1) end)
      wait_state(s1, &match?(%{phase: %{wait: %{settle: :revoke}}}, &1))

      assert Task.yield(abort1, 0) == nil
      send(release1, :go)
      assert_receive {:waiting, releaser}
      assert Task.yield(abort1, 0) == nil
      send(releaser, :go)

      assert_receive {:DOWN, ^run_ref, :process, ^bg_run, _reason}
      assert :ok = Task.await(abort1)
      idle(s1)
      stop(s1, ref1)

      # An abort also drops a due chain held behind a dying provider process.
      {s2, proc2, turn2, _ref2} = connect(core, "stop")
      release2 = slow_release(proc2, turn2, gate())
      send(proc2, {:finish, turn2})
      due_chain_behind_hands(s2)
      send(proc2, :stop)

      wait_state(
        s2,
        &match?(%{phase: %{provider: %Helyx.Session.Server.Flow.Provider{status: :dying}}}, &1)
      )

      abort2 = Task.async(fn -> Session.abort(s2) end)
      wait_state(s2, &match?(%{phase: %{wait: %{callers: [_ | _]}}}, &1))
      send(release2, :go)
      assert :ok = Task.await(abort2)
      idle(s2)
      refute_received {:hook_called, _hook}
    end

    test "without a chain, failure revokes the background run while abort after done keeps it" do
      core = connected([])

      # A turn that fails revokes the run of its turn.
      {s1, proc1, turn1, ref1} = connect(core, "tools")
      {run1, id1} = background(proc1, turn1, gate(), [%{"gate" => gate()}])
      mon1 = Process.monitor(run1)

      send(proc1, {:fail, turn1})
      assert [%{outcome: :error}] = await_event(:turn_end)
      assert_receive {:waiting, releaser}
      send(releaser, :go)
      assert_receive {:DOWN, ^mon1, :process, ^run1, _reason}
      refute has_origin?(snapshot(s1).messages, id1)
      idle(s1)
      stop(s1, ref1)

      # Without a settle chain, aborting a done turn keeps its background run.
      {s2, proc2, turn2, _ref2} = connect(core, "tools")
      {run2, id2} = background(proc2, turn2, gate(), [])
      release = slow_release(proc2, turn2, gate())

      send(proc2, {:finish, turn2})
      wait_state(s2, &match?(%{phase: %{wait: %{cleanup: cleanup}}} when cleanup != nil, &1))
      abort = Task.async(fn -> Session.abort(s2) end)
      wait_state(s2, &match?(%{phase: %{wait: %{callers: [_ | _]}}}, &1))
      send(release, :go)
      assert :ok = Task.await(abort)
      collect_until(:turn_end)

      # The done turn's run is not revoked: its end waits for the next turn.
      assert Process.alive?(run2)
      :ok = Session.set_model(s2, "test/ok")
      send(run2, :go)
      wait_until(fn -> held_ends(s2) == 1 end)
      :ok = Session.prompt(s2, "next")
      events = collect_until(:turn_end)

      assert Enum.any?(
               messages(events),
               &match?(%Message{role: :user, origin: %{kind: :background, id: ^id2}}, &1)
             )

      idle(s2)
    end
  end

  describe "with a connected provider" do
    @done {:done, %{stop_reason: :end_turn, usage: nil}}

    test "provider-initiated turn runs chain, and abort drops continue on provider close" do
      core = connected([Hook.SettleA])

      # A turn that the provider started by itself runs the chain.
      {s1, ref1} = start_prompt(core, "conn/echo")
      collect_until(:turn_end)
      assert_receive {:conn, :init, proc1, _}
      assert_receive {:hook, Hook.SettleA, :before_settle, _input}
      idle(s1)

      send(proc1, {:batch, [{:event, "p2", :turn_start}, {:event, "p2", @done}]})
      assert [%{origin: :provider}] = of_type(collect_until(:turn_end), :turn_start)
      assert_receive {:hook, Hook.SettleA, :before_settle, %{turn_id: "p2"}}
      idle(s1)
      stop(s1, ref1)

      # An abort while a continue waits for a switched provider's close drops it.
      block_settle(core)
      {s2, _ref2} = start_prompt(core, "conn/late_close")
      collect_until(:turn_end)
      assert_receive {:conn, :init, proc2, _}
      assert_receive {:blocked, hook}
      :ok = Session.set_model(s2, "test/ok")
      send(hook, {:continue, "never"})

      # The continue waits for the close of the old model's process.
      assert_receive {:conn, :close, ^proc2, :close}
      assert_receive {:held, from}
      assert %Message{} = state(s2).queue.continue

      abort = Task.async(fn -> Session.abort(s2) end)
      wait_state(s2, &(&1.queue.continue == nil))
      send(proc2, {:answer, from, :ok})
      assert :ok = Task.await(abort)
      refute_receive {:helyx_event, %{type: :turn_start}}, @load_ms
    end
  end
end
