defmodule Helyx.Session.HandsTest do
  # The hands' handle bookkeeping, driven directly with the test process as
  # the session. The hold test tools release, keep, or fail on the handles
  # they get, so no OS resource is needed.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]
  import Helyx.Test.Events, only: [wait_ms: 0]

  alias Helyx.Message
  alias Helyx.Message.ToolCall
  alias Helyx.Session.Hands
  alias Helyx.Test.Gate
  alias Helyx.Test.Released
  alias Helyx.Test.Tool

  @plugins [
    Helyx.Test.Provider,
    Tool.Background,
    Tool.Context,
    Tool.Hold,
    Tool.HoldBare,
    Tool.HoldTwo,
    Tool.Odd,
    Tool.Raise,
    Tool.Transcript,
    Tool.Upcase
  ]

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: @plugins})
    %{core: core}
  end

  # A call of a turn of the model "test/ok" in the session "hands0000000".
  defp run(hands, turn_id, call),
    do: Hands.run(hands, turn_id, call, %{session_id: "hands0000000", model: "test/ok"})

  defp start_hands(core, opts \\ []) do
    {:ok, tools} = Helyx.Tool.specs(core)
    dir = Path.join(System.tmp_dir!(), "helyx-hands-#{System.unique_integer([:positive])}")

    opts =
      [
        core: core,
        cwd: File.cwd!(),
        background_dir: dir,
        session: Helyx.Test.FakeSession.start(),
        tools: Map.new(tools, fn {tool, spec} -> {spec.name, tool} end)
      ] ++ opts

    {:ok, hands} = Hands.start_link(opts)
    # `await_held/2` waits for the hold calls that the trace shows.
    :erlang.trace(hands, true, [:receive])
    hands
  end

  defp call(id, name, arguments), do: %ToolCall{id: id, name: name, arguments: arguments}

  defp exec(hands, id, name, args \\ %{}) do
    :ok = run(hands, "t1", call(id, name, args))
    assert_receive {:tool_result, "t1", ^id, result}, wait_ms()
    result
  end

  defp upcase(hands, id), do: exec(hands, id, "upcase", %{"text" => "hi"})

  defp run_error(hands, name, args) do
    with_log(fn ->
      {:error, result} = exec(hands, "c1", name, args)
      result
    end)
  end

  defp await_reply(request) do
    {:reply, result} = :gen_server.receive_response(request, :infinity)
    result
  end

  defp cancel(hands, turn_id), do: await_reply(Hands.request_cancel(hands, turn_id))
  defp revoke(hands, turn_id), do: await_reply(Hands.request_revoke(hands, turn_id))

  defp stop(hands),
    do: Hands.stop(hands, System.monotonic_time(:millisecond) + 5_000, :infinity)

  # Waits until the hands got `n` hold calls, then until they handled them,
  # and asserts that they hold the handles, so cancel finds them.
  defp await_held(hands, n) do
    for _ <- 1..n do
      assert_receive {:trace, ^hands, :receive, {:"$gen_call", {_task, _}, {:hold, _}}}
    end

    :erlang.trace(hands, false, [:receive])
    handles = :sys.get_state(hands).tasks |> Map.values() |> Enum.sum_by(&length(&1.handles))
    assert handles >= n
  end

  test "call context, transcript, unhold, and release-less hold", %{core: core} do
    hands = start_hands(core)

    assert {:ok, text} = exec(hands, "c1", "context")
    {:ok, specs} = Helyx.Tool.specs(core)
    names = Enum.map_join(specs, ",", fn {_tool, spec} -> spec.name end)
    assert text == "#{core} hands0000000 #{names} c1 test/ok"

    :ok = run(hands, "t1", call("c2", "transcript", %{}))
    # The test process is the session of the hands.
    assert_receive {:"$gen_call", from, :transcript}, wait_ms()
    GenServer.reply(from, [Message.user("a"), Message.user("b")])
    assert_receive {:tool_result, "t1", "c2", {:ok, "2 messages"}}, wait_ms()

    args = %{"handles" => [{:report, self()}, :keep], "unhold" => [:keep, :never_held]}
    assert {:ok, "held"} = exec(hands, "c3", "hold", args)
    assert [{:deliver, [{:report, _pid}]}] = Released.take()

    assert {:error, err} = exec(hands, "c4", "hold_bare")
    assert err =~ "release/3"
    assert upcase(hands, "c5") == {:ok, "HI"}
  end

  test "tool helpers raise or exit outside hands" do
    assert_raise ArgumentError, "context/0 runs only in a tool call", &Helyx.Tool.context/0
    assert {:noproc, _} = catch_exit(Helyx.Tool.transcript())
    assert {:noproc, _} = catch_exit(Helyx.Tool.background())
    assert {:noproc, _} = catch_exit(Helyx.Tool.started("no hands"))
  end

  test "unconfirmed handles refuse later calls and bad releases fail", %{core: core} do
    hands = start_hands(core)

    # The handle is a plugin term: the log has it, the text does not.
    {text, log} = run_error(hands, "hold", %{"handles" => [:keep, {:report, self()}]})
    assert text == "a resource of the call could not be released"
    assert log =~ ":keep"
    assert [{:deliver, _handles}] = Released.take()

    refusal = "a resource from an earlier call could not be released; the call was not run"

    # Later calls and provider starts are refused with no handle in text and no second release.
    for id <- ["c2", "c3"] do
      assert upcase(hands, id) == {:error, refusal}
      ref = Hands.start_provider(hands, Helyx.Test.Provider, & &1)
      assert_receive {:provider_start, ^ref, {:error, ^refusal}}
    end

    assert Released.take() == []

    for handle <- [:raise, :exit, :bad, :improper] do
      bad_hands = start_hands(core)
      assert {:error, err} = exec(bad_hands, "c1", "hold", %{"handles" => [handle]})
      assert err =~ "could not be released"
      assert {:error, refused} = upcase(bad_hands, "c2")
      assert refused =~ "earlier call"
    end
  end

  test "cancel releases with :cancel and reports an unconfirmed handle", %{core: core} do
    hands = start_hands(core)
    args = %{"handles" => [:keep, {:report, self()}], "ms" => 60_000}
    :ok = run(hands, "t1", call("c1", "hold", args))

    # The tool holds its two handles in two calls; a cancel between them
    # releases only the first.
    await_held(hands, 2)

    {result, log} = with_log(fn -> cancel(hands, "t1") end)
    assert {:error, "a resource of the call could not be released"} = result
    assert log =~ ":keep"
    assert [{:cancel, _handles}] = Released.take()
    assert {:error, text} = upcase(hands, "c2")
    assert text =~ "earlier call"
  end

  # A release that blocks the hands holds the answer to a provider start
  # past any call timeout (#677); the cast leaves the caller free.
  test "a provider start is answered after a release that blocks the hands", %{core: core} do
    hands = start_hands(core)
    :ok = run(hands, "t1", call("c1", "hold", %{"handles" => [%{"gate" => Gate.open()}]}))
    assert_receive {:waiting, release}

    # A provider process runs until it is stopped; one that returned would
    # end with a value that no provider gives.
    ref = Hands.start_provider(hands, Helyx.Test.Provider, fn _ -> Process.sleep(:infinity) end)
    send(release, :go)

    # The hands send both, so the result of the call came first.
    assert_receive {:provider_start, ^ref, {:ok, _pid}}
    assert_received {:tool_result, "t1", "c1", {:ok, "held"}}
  end

  # The in-time release ends 1,750 ms before its deadline: room for load.
  test "release deadline confirms in-time releases and kills overdue ones", %{core: core} do
    in_time = start_hands(core, release_ms: 2_000)
    assert {:ok, "held"} = exec(in_time, "c1", "hold", %{"handles" => [{:slow, 250}]})
    assert upcase(in_time, "c2") == {:ok, "HI"}

    overdue = start_hands(core, release_ms: 300)
    # A kill after the end of the release would confirm the handle, so the
    # error shows that the kill came first. No bound on the time is needed.
    assert {:error, text} = exec(overdue, "c1", "hold", %{"handles" => [{:slow, 60_000}]})
    assert text =~ "could not be released"

    # The release Task is gone; only the ending tool Task can be left, and it ends.
    for pid <- Task.Supervisor.children(Helyx.Core.task_supervisor(core)) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end
  end

  test "an abort releases the handles of each tool in parallel", %{core: core} do
    hands = start_hands(core)
    args = %{"handles" => [%{"gate" => Gate.open()}], "ms" => 60_000}
    :ok = run(hands, "t1", call("c1", "hold", args))
    :ok = run(hands, "t1", call("c2", "hold_two", args))
    await_held(hands, 2)

    # One after the other, the second release would start only after the first got :go.
    cancel = Task.async(fn -> cancel(hands, "t1") end)
    assert_receive {:waiting, first}
    assert_receive {:waiting, second}
    send(first, :go)
    send(second, :go)
    assert Task.await(cancel, wait_ms()) == :ok
    assert upcase(hands, "c3") == {:ok, "HI"}
  end

  @max_result_bytes 65_536

  test "an unknown tool with a 100 KB name gets a bounded result and no Task", %{core: core} do
    supervisor = GenServer.whereis(Helyx.Core.task_supervisor(core))
    :erlang.trace(supervisor, true, [:procs])

    assert {:error, result} = exec(start_hands(core), "c1", String.duplicate("n", 100_000))
    assert result =~ "unknown tool: nnn"
    assert byte_size(result) <= @max_result_bytes

    # Every trace message of the supervisor so far is in the mailbox.
    ref = :erlang.trace_delivered(supervisor)
    assert_receive {:trace_delivered, _, ^ref}
    refute_received {:trace, ^supervisor, :spawn, _, _}
  end

  # Result text omits stack frames and bounds length; logs record only the kind (#756).
  test "tool raises, crashes, throws, exits, and bad returns are sanitized", %{core: core} do
    hands = start_hands(core)

    for {bytes, expected} <- [
          {10, String.duplicate("x", 10)},
          {200_000, String.duplicate("x", 4000)}
        ] do
      {result, log} = run_error(hands, "raise", %{"bytes" => bytes})
      assert result == expected
      assert log =~ "tool raise failed: RuntimeError\n"
      refute log =~ String.duplicate("x", 10)
    end

    assert {"tool crashed: linked crash", log} = run_error(hands, "odd", %{"do" => "link_crash"})
    assert log =~ "tool crashed: RuntimeError\n"

    assert {"the tool returned a value outside its contract", log} =
             run_error(hands, "odd", %{"do" => "weird"})

    assert log =~ "tool odd returned a value outside its contract: :weird\n"

    for kind <- ["throw", "exit"] do
      {result, log} = run_error(hands, "odd", %{"do" => kind})
      assert result =~ ~r/^\{:#{kind}, \{:#{kind}\w*, #PID<[\d.]+>\}\}$/
      assert log =~ "tool odd failed: :#{kind}\n"
    end
  end

  describe "background runs" do
    @describetag :tmp_dir

    setup %{core: core, tmp_dir: tmp_dir} do
      dir = Path.join(tmp_dir, "background")
      %{dir: dir, gate: Gate.open(), hands: start_hands(core, background_dir: dir)}
    end

    defp start_bg(hands, id, gate, extra \\ %{}) do
      args = Map.put(extra, "gate", gate)
      assert {:started, {:ok, start}, _pid} = exec(hands, id, "background", args)
      assert_receive {:waiting, pid}
      [run_id] = Regex.run(~r/\A<background id="(.{12})"/, start, capture: :all_but_first)
      {run_id, start, pid}
    end

    defp assert_all_places_free(hands, gate) do
      for n <- 1..16 do
        assert {:started, _, _} = exec(hands, "d#{n}", "background", %{"gate" => gate})
      end
    end

    test "start answer, dir mode, and cancel immunity", %{dir: dir, gate: gate, hands: hands} do
      {id, start, pid} = start_bg(hands, "c1", gate, %{"handles" => [{:report, self()}]})

      assert start ==
               ~s(<background id="#{id}" status="started">\n) <>
                 "started #{Path.join(dir, id)}\n</background>"

      assert File.stat!(dir).access == :read_write
      assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700

      # A cancel of the turn's call Tasks does not reach the run, nor release it.
      assert cancel(hands, "t1") == :ok
      assert Process.alive?(pid)
      refute_received {:release, _mode, _handles}

      send(pid, :go)
      assert_receive {:release, :deliver, _handles}
      assert_receive {:background_end, finish}
      assert finish.origin == %{kind: :background, id: id}

      assert Message.text(finish) ==
               ~s(<background id="#{id}" status="done">\ndone\n</background>)
    end

    # An abort or a failure revokes the lease of the turn's background
    # runs: the Task ends, its handles get a release with `:cancel`, its end
    # never arrives, and its place is free (ADR 0014, invariant 4).
    test "revoke kills run, releases handles, and frees place", %{gate: gate, hands: hands} do
      {id, _start, pid} = start_bg(hands, "c1", gate, %{"handles" => [{:report, self()}]})
      ref = Process.monitor(pid)

      assert {:revoked, [^id], nil} = revoke(hands, "t1")
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      refute_received {:background_end, _}
      assert [{:cancel, [{:report, _pid}]}] = Released.take()
      assert_all_places_free(hands, gate)
    end

    test "a crash of the run ends it with an error", %{gate: gate, hands: hands} do
      {_id, _start, pid} = start_bg(hands, "c1", gate)

      {_, log} =
        with_log(fn ->
          Process.exit(pid, :kill)
          assert_receive {:background_end, finish}

          assert Message.text(finish) =~
                   ~r/\A<background id=".{12}" status="error">\ntool crashed: /
        end)

      assert log =~ "tool crashed"
    end

    test "16-run limit spans live and untaken ends and retry", %{gate: gate, hands: hands} do
      pids = for n <- 1..16, do: elem(start_bg(hands, "c#{n}", gate), 2)

      limit =
        "16 background runs are live or have an end that no turn took; " <>
          "a turn must take an end before another run starts"

      assert exec(hands, "c17", "background", %{"gate" => gate}) == {:error, limit}
      refute_received {:waiting, _pid}

      # Ends keep their places until a turn takes them (#587); an unknown id frees nothing.
      for pid <- pids, do: send(pid, :go)

      ends =
        for _ <- 1..16,
            do:
              (
                assert_receive {:background_end, finish}
                finish
              )

      :ok = Hands.taken(hands, "unknown_id_x")
      assert exec(hands, "c18", "background", %{"gate" => gate}) == {:error, limit}

      # With 15 untaken ends and one free place, a second background/0 call reuses its place.
      :ok = Hands.taken(hands, hd(ends).origin.id)

      assert {:started, _start, _pid} =
               exec(hands, "c19", "background", %{"gate" => gate, "twice" => true})

      assert exec(hands, "c20", "background", %{"gate" => gate}) == {:error, limit}
    end

    # Neither an unplaced start nor a Task cancelled before started/1 keeps a place.
    test "unplaced and cancelled runs take no place", %{gate: gate, hands: hands} do
      {text, _log} = run_error(hands, "background", %{"unplaced" => true})
      assert text =~ "started/1 needs a place from background/0"

      for n <- 1..16 do
        turn = "t#{n}"
        :ok = run(hands, turn, call("c", "background", %{"gate" => gate, "unstarted" => true}))
        assert_receive {:waiting, _pid}
        assert cancel(hands, turn) == :ok
      end

      assert_all_places_free(hands, gate)
    end

    # The start answer is cut to 4,096 bytes, also inside a character; the
    # cut of every result repairs it, so each kept byte gives at most 3.
    test "invalid background dir fails cleanly and start answers are bounded UTF-8",
         %{core: core, gate: gate, hands: hands, tmp_dir: tmp_dir} do
      file = Path.join(tmp_dir, "file")
      File.write!(file, "")
      bad_hands = start_hands(core, background_dir: Path.join(file, "sub"))

      assert {:error, "the background folder could not be made: " <> _} =
               exec(bad_hands, "c1", "background", %{"gate" => gate})

      refute_received {:waiting, _pid}

      for {start, body} <- [
            {String.duplicate("a", 4095) <> "é", String.duplicate("a", 4095) <> "\uFFFD"},
            {String.duplicate(<<255>>, 5000), String.duplicate("\uFFFD", 4096)}
          ] do
        {id, answer, _pid} = start_bg(hands, "c1", gate, %{"start" => start})
        assert answer == ~s(<background id="#{id}" status="started">\n#{body}\n</background>)
        assert byte_size(body) <= 12_288
      end
    end

    # The stop of the session (#752): every Task ends with a release, and
    # the answer holds each handle left unconfirmed before or during the stop.
    test "stop releases Tasks and returns all unconfirmed", %{gate: gate, hands: hands} do
      ref = Process.monitor(hands)

      hold_args = %{"handles" => ["keep", {:report, self()}], "ms" => 60_000}
      :ok = run(hands, "t1", call("c0", "hold", hold_args))
      await_held(hands, 2)

      {_id, _start, _pid} = start_bg(hands, "c2", gate, %{"handles" => [{:report, self()}, :run]})

      # A delivered call leaves its handle unconfirmed, and later calls are refused.
      {_text, deliver_log} = run_error(hands, "hold", %{"handles" => [:keep]})
      assert deliver_log =~ ":keep"

      # The test process is the session, which traps the exit of the hands.
      Process.unlink(hands)

      {answer, stop_log} = with_log(fn -> stop(hands) end)
      assert answer == [:keep, "keep"]
      assert stop_log =~ ~s("keep")

      releases = Released.take()
      assert length(releases) == 2
      assert Enum.any?(releases, &match?({:cancel, [:run, {:report, _}]}, &1))
      assert Enum.any?(releases, &match?({:cancel, [{:report, _}, "keep"]}, &1))
      assert_receive {:DOWN, ^ref, :process, ^hands, :shutdown}
    end
  end
end
