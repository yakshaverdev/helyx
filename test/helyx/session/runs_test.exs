defmodule Helyx.Session.RunsTest do
  # Session-owned tool/provider Task execution, handle bookkeeping, async
  # release deadlines, background runs, and stop reports driven through a real
  # `Helyx.Session.Server` and `Helyx.Test.Connected`.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]
  import Helyx.Test.Events, only: [collect_until: 1, wait_ms: 0, wait_until: 1]

  alias Helyx.{Event, Message, Session, Sessions}
  alias Helyx.Test.{Connected, Gate, Tool}

  defmodule ConcurrentHold do
    @moduledoc false
    use Helyx.Test.Tool, name: "chold", description: "Concurrent hold."
    @impl true
    def concurrent?, do: true
    @impl true
    defdelegate run(args, cwd), to: Helyx.Test.Tool.Hold
    @impl true
    defdelegate release(handles, mode, deadline), to: Helyx.Test.Tool.Hold
  end

  defmodule ConcurrentHoldTwo do
    @moduledoc false
    use Helyx.Test.Tool, name: "chold_two", description: "Second concurrent hold."
    @impl true
    def concurrent?, do: true
    @impl true
    defdelegate run(args, cwd), to: Helyx.Test.Tool.Hold
    @impl true
    defdelegate release(handles, mode, deadline), to: Helyx.Test.Tool.Hold
  end

  @plugins [
    Connected,
    Helyx.Test.Provider,
    ConcurrentHold,
    ConcurrentHoldTwo,
    Tool.Background,
    Tool.Context,
    Tool.Hold,
    Tool.HoldBare,
    Tool.Odd,
    Tool.Raise,
    Tool.Transcript,
    Tool.Upcase
  ]

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: @plugins})
    test = self()
    proxy = spawn_link(fn -> forward(test) end)
    Process.register(proxy, Connected.controller(core))
    report = :"report_#{System.unique_integer([:positive])}"
    Process.register(spawn_link(fn -> forward(test) end), report)
    %{core: core, report: Atom.to_string(report)}
  end

  defp forward(pid) do
    receive do: (msg -> send(pid, msg))
    forward(pid)
  end

  defp start_session(core, opts \\ []) do
    {:ok, session} = Session.start(core, [model: "conn/tools"] ++ opts)
    pid = Session.pid(session)

    if ms = opts[:release_ms],
      do: :sys.replace_state(pid, &put_in(&1.runs.release_ms, ms))

    if dir = opts[:background_dir],
      do: :sys.replace_state(pid, &%{&1 | background_dir: dir})

    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    assert_receive {:conn, :init, proc, _}
    assert_receive {:conn, :turn, ^proc, {:turn, turn_id, _}}
    %{session: session, pid: pid, proc: proc, turn_id: turn_id}
  end

  defp req(%{proc: proc, turn_id: turn_id}, id, name, args) do
    send(proc, {:tool_request, turn_id, id, name, args})
  end

  defp exec(ctx, id, name, args \\ %{}) do
    req(ctx, id, name, args)
    assert_receive {:conn, :tool_result, _, {:tool_result, _, ^id, _, result}}, wait_ms()
    result
  end

  defp upcase(ctx, id), do: exec(ctx, id, "upcase", %{"text" => "hi"})

  defp run_error(ctx, name, args) do
    with_log(fn ->
      {:error, result} = exec(ctx, "c1", name, args)
      result
    end)
  end

  defp await_held(pid, n) do
    wait_until(fn ->
      :sys.get_state(pid).runs.tasks
      |> Map.values()
      |> Enum.sum_by(&length(&1.handles)) >= n
    end)
  end

  test "call context, transcript, unhold, and release-less hold", %{core: core, report: report} do
    ctx = start_session(core)

    assert {:ok, text} = exec(ctx, "c1", "context")
    {:ok, specs} = Helyx.Tool.specs(core)
    names = Enum.map_join(specs, ",", fn {_tool, spec} -> spec.name end)
    assert text == "#{core} #{ctx.session.id} #{names} c1 conn/tools"

    assert {:ok, "1 messages"} = exec(ctx, "c2", "transcript")

    args = %{"handles" => [%{"report" => report}, "keep"], "unhold" => ["keep", "never_held"]}
    assert {:ok, "held"} = exec(ctx, "c3", "hold", args)
    assert_receive {:release, :deliver, [{:report, _pid}]}, wait_ms()

    assert {:error, err} = exec(ctx, "c4", "hold_bare")
    assert err =~ "release/3"
    assert upcase(ctx, "c5") == {:ok, "HI"}
  end

  test "tool helpers raise or exit outside a session" do
    assert_raise ArgumentError, "context/0 runs only in a tool call", &Helyx.Tool.context/0
    assert {:noproc, _} = catch_exit(Helyx.Tool.transcript())
    assert {:noproc, _} = catch_exit(Helyx.Tool.background())
    assert {:noproc, _} = catch_exit(Helyx.Tool.started("no session"))
  end

  test "unconfirmed handles refuse later calls and provider starts, and bad releases fail",
       %{core: core, report: report} do
    ctx = start_session(core)

    {text, log} = run_error(ctx, "hold", %{"handles" => ["keep", %{"report" => report}]})
    assert text == "a resource of the call could not be released"
    assert log =~ ~s("keep")
    assert_receive {:release, :deliver, _handles}, wait_ms()

    refusal = "a resource from an earlier call could not be released; the call was not run"
    assert upcase(ctx, "c2") == {:error, refusal}
    assert upcase(ctx, "c3") == {:error, refusal}
    refute_received {:release, _, _}

    # Switching model forces a new provider start, which is also refused cleanly.
    send(ctx.proc, {:finish, ctx.turn_id})
    collect_until(:turn_end)
    :ok = Session.set_model(ctx.session, "test/ok")
    :ok = Session.prompt(ctx.session, "next")
    assert List.last(collect_until(:turn_end)).data == %{outcome: :error, error: refusal}

    for handle <- ["raise", "exit", "bad"] do
      bad_ctx = start_session(core)
      assert {:error, err} = exec(bad_ctx, "c1", "hold", %{"handles" => [handle]})
      assert err =~ "could not be released"
      assert {:error, refused} = upcase(bad_ctx, "c2")
      assert refused =~ "earlier call"
    end
  end

  test "abort releases with :cancel, emits notice on unconfirmed handle, and refuses later calls",
       %{core: core, report: report} do
    ctx = start_session(core)
    args = %{"handles" => ["keep", %{"report" => report}], "ms" => 60_000}
    req(ctx, "c1", "hold", args)
    # Provider holds 1 report handle + tool holds 2 handles.
    await_held(ctx.pid, 3)

    {:ok, log} = with_log(fn -> Session.abort(ctx.session) end)
    assert log =~ ~s("keep")
    assert_receive {:release, :cancel, _handles}, wait_ms()

    assert_receive {:helyx_event,
                    %Event{type: :notice, data: %{text: "abort cleanup failed" <> _}}}

    :ok = Session.prompt(ctx.session, "next")
    assert_receive {:conn, :turn, _, {:turn, turn2, _}}
    ctx2 = %{ctx | turn_id: turn2}
    assert {:error, text} = upcase(ctx2, "c2")
    assert text =~ "earlier call"
  end

  test "release deadline confirms in-time releases and kills overdue ones", %{core: core} do
    in_time = start_session(core, release_ms: 2_000)
    assert {:ok, "held"} = exec(in_time, "c1", "hold", %{"handles" => [%{"slow" => 250}]})
    assert upcase(in_time, "c2") == {:ok, "HI"}

    overdue = start_session(core, release_ms: 300)
    assert {:error, text} = exec(overdue, "c1", "hold", %{"handles" => [%{"slow" => 60_000}]})
    assert text =~ "could not be released"
    assert :sys.get_state(overdue.pid).runs.releases == %{}
  end

  test "an abort releases the handles of each tool in parallel", %{core: core} do
    ctx = start_session(core)
    args = %{"handles" => [%{"gate" => Gate.open()}], "ms" => 60_000}
    req(ctx, "c1", "chold", args)
    req(ctx, "c2", "chold_two", args)
    # Provider holds 1 handle + 1 for c1 + 1 for c2.
    await_held(ctx.pid, 3)

    abort = Task.async(fn -> Session.abort(ctx.session) end)
    assert_receive {:waiting, first}
    assert_receive {:waiting, second}
    send(first, :go)
    send(second, :go)
    assert Task.await(abort, wait_ms()) == :ok
  end

  @max_result_bytes 65_536

  test "an unknown tool with a 100 KB name gets a bounded result and no Task", %{core: core} do
    ctx = start_session(core)
    supervisor = GenServer.whereis(Helyx.Core.task_supervisor(core))
    :erlang.trace(supervisor, true, [:procs])

    assert {:error, result} = exec(ctx, "c1", String.duplicate("n", 100_000))
    assert result =~ "unknown tool: nnn"
    assert byte_size(result) <= @max_result_bytes

    ref = :erlang.trace_delivered(supervisor)
    assert_receive {:trace_delivered, _, ^ref}
    refute_received {:trace, ^supervisor, :spawn, _, _}
  end

  test "tool raises, crashes, throws, exits, and bad returns are sanitized", %{core: core} do
    ctx = start_session(core)

    for {bytes, expected} <- [
          {10, String.duplicate("x", 10)},
          {200_000, String.duplicate("x", 4000)}
        ] do
      {result, log} = run_error(ctx, "raise", %{"bytes" => bytes})
      assert result == expected
      assert log =~ "tool raise failed: RuntimeError\n"
      refute log =~ String.duplicate("x", 10)
    end

    assert {"tool crashed: linked crash", log} = run_error(ctx, "odd", %{"do" => "link_crash"})
    assert log =~ "tool crashed: RuntimeError\n"

    assert {"the tool returned a value outside its contract", log} =
             run_error(ctx, "odd", %{"do" => "weird"})

    assert log =~ "tool odd returned a value outside its contract: :weird\n"

    for kind <- ["throw", "exit"] do
      {result, log} = run_error(ctx, "odd", %{"do" => kind})
      assert result =~ ~r/^\{:#{kind}, \{:#{kind}\w*, #PID<[\d.]+>\}\}$/
      assert log =~ "tool odd failed: :#{kind}\n"
    end
  end

  describe "background runs" do
    @describetag :tmp_dir

    setup %{core: core, tmp_dir: tmp_dir} do
      dir = Path.join(tmp_dir, "background")
      ctx = start_session(core, background_dir: dir)
      %{dir: dir, gate: Gate.open(), ctx: ctx}
    end

    defp start_bg(ctx, id, gate, extra \\ %{}) do
      args = Map.put(extra, "gate", gate)
      assert {:ok, start} = exec(ctx, id, "background", args)
      assert_receive {:waiting, pid}
      [run_id] = Regex.run(~r/\A<background id="(.{12})"/, start, capture: :all_but_first)
      {run_id, start, pid}
    end

    test "start answer, dir mode, cancel immunity, and normal end delivery",
         %{dir: dir, gate: gate, ctx: ctx, report: report} do
      {id, start, pid} = start_bg(ctx, "c1", gate, %{"handles" => [%{"report" => report}]})

      assert start ==
               ~s(<background id="#{id}" status="started">\n) <>
                 "started #{Path.join(dir, id)}\n</background>"

      assert File.stat!(dir).access == :read_write
      assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700

      # Normal turn end cancels foreground work but keeps the background run alive.
      send(ctx.proc, {:finish, ctx.turn_id})
      collect_until(:turn_end)
      assert Process.alive?(pid)
      refute_received {:release, _mode, _handles}

      send(pid, :go)
      assert_receive {:release, :deliver, _handles}
      assert_receive {:conn, :turn, _, {:turn, _, context}}
      last = List.last(context.messages)
      assert last.origin == %{kind: :background, id: id}
      assert Message.text(last) == ~s(<background id="#{id}" status="done">\ndone\n</background>)
    end

    test "abort revokes turn background run, releases handles, and frees place",
         %{gate: gate, ctx: ctx, report: report} do
      {_id, _start, pid} = start_bg(ctx, "c1", gate, %{"handles" => [%{"report" => report}]})
      ref = Process.monitor(pid)

      assert :ok = Session.abort(ctx.session)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      assert_receive {:release, :cancel, [{:report, _pid}]}, wait_ms()

      assert :sys.get_state(ctx.pid).runs.tasks
             |> Map.values()
             |> Enum.count(&match?(%{kind: {:run, _}}, &1)) == 0
    end

    test "a crash of the run ends it with an error", %{gate: gate, ctx: ctx} do
      {_id, _start, pid} = start_bg(ctx, "c1", gate)
      send(ctx.proc, {:finish, ctx.turn_id})
      collect_until(:turn_end)

      {_, log} =
        with_log(fn ->
          Process.exit(pid, :kill)
          assert_receive {:conn, :turn, _, {:turn, _, context}}
          last = List.last(context.messages)

          assert Message.text(last) =~
                   ~r/\A<background id=".{12}" status="error">\ntool crashed: /
        end)

      assert log =~ "tool crashed"
    end

    test "16-run limit spans live runs and unplaced/bad dir/bounded UTF-8 start answers",
         %{core: core, gate: gate, ctx: ctx, tmp_dir: tmp_dir} do
      {text, _log} = run_error(ctx, "background", %{"unplaced" => true})
      assert text =~ "started/1 needs a place from background/0"

      file = Path.join(tmp_dir, "file")
      File.write!(file, "")
      bad_ctx = start_session(core, background_dir: Path.join(file, "sub"))

      assert {:error, "the background folder could not be made: " <> _} =
               exec(bad_ctx, "c1", "background", %{"gate" => gate})

      for {extra, body} <- [
            {%{"start" => String.duplicate("a", 4095) <> "é"},
             String.duplicate("a", 4095) <> "\uFFFD"},
            {%{"invalid_start" => 5000}, String.duplicate("\uFFFD", 4096)}
          ] do
        {id, answer, _pid} =
          start_bg(ctx, "b_#{System.unique_integer([:positive])}", gate, extra)

        assert answer == ~s(<background id="#{id}" status="started">\n#{body}\n</background>)
        assert byte_size(body) <= 12_288
      end

      # Fill remaining 14 places up to 16; 17th is refused.
      for n <- 3..16, do: start_bg(ctx, "c#{n}", gate)

      limit =
        "16 background runs are live or have an end that no turn took; " <>
          "a turn must take an end before another run starts"

      assert exec(ctx, "c17", "background", %{"gate" => gate}) == {:error, limit}
    end

    test "session stop releases Tasks and returns all unconfirmed handles",
         %{gate: gate, ctx: ctx, report: report} do
      {_id, _start, _pid} =
        start_bg(ctx, "c2", gate, %{"handles" => [%{"report" => report}, "run"]})

      # A delivered call leaves its handle unconfirmed before stop.
      {_text, deliver_log} = run_error(ctx, "hold", %{"handles" => ["keep"]})
      assert deliver_log =~ ~s("keep")

      assert {:error, {:not_released, ["keep"]}} = Sessions.stop(ctx.session)
      assert_receive {:release, :cancel, _handles}, wait_ms()
    end

    test "releasing background runs hold slots, block idle stop, and drop delivery on revoke",
         %{gate: gate, ctx: ctx} do
      # Start 16 background runs whose releases wait on a separate release gate.
      rel_gate = :"rel_#{System.unique_integer([:positive])}"
      test = self()
      Process.register(spawn_link(fn -> forward(test) end), rel_gate)
      rel_name = Atom.to_string(rel_gate)

      pids =
        for n <- 1..16 do
          {_id, _start, pid} =
            start_bg(ctx, "r#{n}", gate, %{"handles" => [%{"gate" => rel_name}]})

          pid
        end

      # Finish run 1 so it enters async release; slot must stay occupied during release.
      send(hd(pids), :go)
      assert_receive {:waiting, rel1}, wait_ms()

      assert {:error, "16 background runs are live" <> _} =
               exec(ctx, "r17", "background", %{"gate" => gate})

      # Aborting revokes both the releasing run and the 15 live runs; wait for revoke
      # to mark the in-flight release before letting it complete.
      abort = Task.async(fn -> Session.abort(ctx.session) end)

      wait_until(fn ->
        Enum.any?(Map.values(:sys.get_state(ctx.pid).runs.releases), & &1.revoked?)
      end)

      # Serialized batches: the 15 killed runs stay queued until rel1 completes.
      refute_receive {:waiting, _}, 50
      send(rel1, :go)

      for _ <- 2..16 do
        assert_receive {:waiting, rel}, wait_ms()
        send(rel, :go)
      end

      assert :ok = Task.await(abort, wait_ms())
      assert :sys.get_state(ctx.pid).runs.background.waiting == []
      assert :sys.get_state(ctx.pid).runs.releases == %{}
      assert :sys.get_state(ctx.pid).runs.release_queue == []

      :ok = Session.prompt(ctx.session, "after_revoke")
      assert_receive {:conn, :turn, _, {:turn, _, context}}, wait_ms()
      refute Enum.any?(context.messages, &match?(%{kind: :background}, &1.origin))
    end

    test "idle stop waits for in-flight source release and rearms once release finishes",
         %{tmp_dir: dir} do
      idle_core = :"core_idle_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Helyx.Core,
         name: idle_core,
         plugins: [Helyx.Test.Provider, Helyx.Test.Source],
         sessions_dir: dir,
         idle_stop_ms: 120}
      )

      test = self()
      Helyx.Test.SourceCase.observe(idle_core)

      {:ok, session} = Sessions.start(idle_core, model: "test/ok")
      pid = Session.pid(session)
      mon = Process.monitor(pid)
      assert_receive {:source_up, src, _info}, wait_ms()

      # Launch a source server Task with a gated release, then kill it so release runs while Idle.
      send(
        src,
        {:do, test,
         fn ->
           Helyx.Tool.launch(fn ->
             Helyx.Tool.hold({:block, test, :idle_rel})
             send(test, {:srv_held, self()})
             Process.sleep(:infinity)
           end)
         end}
      )

      assert_receive {:srv_held, srv}, wait_ms()
      Process.exit(srv, :kill)
      assert_receive {:releasing, :idle_rel, rel}, wait_ms()

      # Idle timer fires during release and clears itself; session (and its source) must stay alive.
      refute_receive {:DOWN, ^mon, :process, ^pid, _}, 260
      assert Process.alive?(pid)
      assert Process.alive?(src)

      # Once release finishes, release_done rearms IdleStop and the session unloads cleanly.
      send(rel, :go)
      assert_receive {:released, :idle_rel, :deliver}, wait_ms()
      assert_receive {:DOWN, ^mon, :process, ^pid, {:shutdown, :idle}}, wait_ms()
    end
  end
end
