defmodule Helyx.Watchdog.GroupTest do
  # Release of `Helyx.Watchdog` handles. A fake kill(1) tests groups that survive KILL
  # and PGID reuse without needing an unkillable OS process.
  use ExUnit.Case, async: true

  import Helyx.Test.OSHelpers, only: [group_gone_within?: 2]

  alias Helyx.Test.Events
  alias Helyx.Watchdog.Group

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp handle(kind, group), do: {kind, group, Group.record()}

  defp release(groups, mode, deadline, opts \\ []) do
    groups
    |> Enum.map(fn {kind, group} -> handle(kind, group) end)
    |> Group.release(mode, deadline, opts)
    |> Enum.map(fn {kind, group, _record} -> {kind, group} end)
  end

  # Fake kill(1) backed by a live PGID set; `reaps` removes watchdogs once their command dies,
  # and `reuse.(pgid)` simulates OS PGID recycling. Every call is echoed with monotonic ms.
  defp start_kill(live, opts) do
    {:ok, agent} = Agent.start_link(fn -> MapSet.new(live) end)
    unkillable = MapSet.new(Keyword.get(opts, :unkillable, []))
    reaps = Keyword.get(opts, :reaps, %{})
    term_kills? = Keyword.get(opts, :term_kills?, false)
    test = self()

    kill = fn args ->
      send(test, {:kill, args, System.monotonic_time(:millisecond)})
      apply_kill(agent, args, unkillable, reaps, term_kills?)
    end

    {kill, fn group -> Agent.update(agent, &MapSet.put(&1, group)) end}
  end

  defp fake_kill(live, opts \\ []), do: elem(start_kill(live, opts), 0)
  defp reusable(live), do: start_kill(live, term_kills?: true)

  defp apply_kill(agent, ["-0", "--", target], _unkillable, reaps, _term_kills?) do
    live = Agent.get(agent, & &1)
    group = -String.to_integer(target)
    reaped? = Map.has_key?(reaps, group) and not MapSet.member?(live, reaps[group])

    if MapSet.member?(live, group) and not reaped?,
      do: {"", 0},
      else: {"kill: #{target}: No such process", 1}
  end

  defp apply_kill(agent, [sig, "--" | targets], unkillable, _reaps, term_kills?)
       when sig == "-KILL" or (sig == "-TERM" and term_kills?) do
    killed = MapSet.difference(MapSet.new(targets, &(-String.to_integer(&1))), unkillable)
    Agent.update(agent, &MapSet.difference(&1, killed))
    {"", 0}
  end

  defp apply_kill(_agent, ["-TERM", "--" | _targets], _unkillable, _reaps, false), do: {"", 0}

  defp runs(acc \\ []) do
    receive do
      {:kill, args, at} -> runs([{args, at} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp signals(runs \\ runs()) do
    for {[signal, "--" | targets], _at} <- runs, signal != "-0", do: {signal, targets}
  end

  # Every probe after `signal` except the final check must start within `ms` of the first.
  defp assert_polls_within(runs, signal, ms) do
    assert [_signal | rest] = Enum.drop_while(runs, fn {[name | _], _} -> name != signal end)
    assert [{_, first} | _] = probes = Enum.take_while(rest, &match?({["-0" | _], _}, &1))
    assert Enum.all?(Enum.drop(probes, -1), fn {_, at} -> at < first + ms end)
  end

  # Load headroom above parallel precommit jitter (524 ms, #295) and below the 5 s KILL wait.
  @load_ms 2_000

  @tag :slow
  test "a group that survives KILL is still held, and the deadline bounds the wait" do
    kill = fake_kill([4242], unkillable: [4242])
    # 1 s deadline leaves margin before KILL; an unbounded 5 s wait exceeds @load_ms.
    until = deadline(1_000)

    assert release([command: 4242], :deliver, until, kill: kill) == [command: 4242]
    assert System.monotonic_time(:millisecond) - until < @load_ms
    assert signals() == [{"-KILL", ["-4242"]}]
  end

  # A watchdog that does not exit on its own is KILLed after the 5 s wait, once command dies.
  @tag :slow
  test "the watchdog is KILLed only after the command group is gone" do
    kill = fake_kill([100, 200])
    assert release([watchdog: 200, command: 100], :deliver, deadline(20_000), kill: kill) == []
    assert signals() == [{"-KILL", ["-100"]}, {"-KILL", ["-200"]}]
  end

  @tag :slow
  test "a longer grace waits up to its limit before the KILL" do
    start = System.monotonic_time(:millisecond)
    opts = [kill: fake_kill([100]), grace_ms: 1_000]
    assert release([command: 100], :cancel, deadline(20_000), opts) == []
    assert System.monotonic_time(:millisecond) - start >= 1_000
    runs = runs()
    assert_polls_within(runs, "-TERM", 1_000)
    assert signals(runs) == [{"-TERM", ["-100"]}, {"-KILL", ["-100"]}]
  end

  @tag :slow
  test "a KILL wait ends after 5,000 ms" do
    kill = fake_kill([4242], unkillable: [4242])
    start = System.monotonic_time(:millisecond)
    assert release([command: 4242], :deliver, deadline(20_000), kill: kill) == [command: 4242]
    assert System.monotonic_time(:millisecond) - start >= 5_000
    assert_polls_within(runs(), "-KILL", 5_000)
  end

  test "cancel TERMs command for 500 ms grace before KILL and never signals reaped watchdog" do
    kill = fake_kill([100, 200], reaps: %{200 => 100})
    start = System.monotonic_time(:millisecond)
    assert release([command: 100, watchdog: 200], :cancel, deadline(10_000), kill: kill) == []
    assert System.monotonic_time(:millisecond) - start >= 500
    runs = runs()
    assert_polls_within(runs, "-TERM", 500)
    assert signals(runs) == [{"-TERM", ["-100"]}, {"-KILL", ["-100"]}]
  end

  test "a group that stays to the deadline does not keep the handles of gone groups" do
    handles = [command: 7, watchdog: 6, command: 9, watchdog: 8, command: 11, watchdog: 10]
    assert release_probed(handles, 300) == [command: 7]
  end

  # Retry with doubled room up to @load_ms if load delayed initial probes past the deadline.
  defp release_probed(handles, ms) do
    held = release(handles, :cancel, deadline(ms), grace_ms: 5_000, kill: fake_kill([7]))
    probed = for {["-0", "--", target], _at} <- runs(), uniq: true, do: target

    cond do
      length(probed) == length(handles) -> held
      ms < @load_ms -> release_probed(handles, ms * 2)
      true -> flunk("the first probes did not run within #{ms} ms")
    end
  end

  test "drops pgids below 2 and invalid handles; keeps groups on non-ESRCH probe errors" do
    kill = fake_kill([100])
    low = [command: 1, watchdog: 0, command: -1]
    assert release(low, :cancel, deadline(5_000), kill: kill) == []
    assert runs() == []

    bad = [{:command, 100}, {:command, 100, :not_a_record}, {:other, 100, Group.record()}]
    assert Group.release(bad, :deliver, deadline(5_000), kill: kill) == []
    assert runs() == []

    eperm = fn
      ["-0" | _] -> {"kill: -340: Operation not permitted", 1}
      _ -> {"", 0}
    end

    assert release([command: 340], :deliver, deadline(100), kill: eperm) == [command: 340]
  end

  test "deadline prevents late kill runs and bounds the TERM wait" do
    handles = [command: 100, watchdog: 200]

    # Expired deadline skips every probe and signal.
    assert release(handles, :deliver, deadline(0), kill: fake_kill([100, 200])) == handles
    refute_received {:kill, _, _}

    # Passing deadline mid-release halts further runs (30 ms/run => <= 2 runs within 50 ms).
    base = fake_kill([100, 200], unkillable: [100, 200])
    slow = fn args -> Process.sleep(30) && base.(args) end
    assert release(handles, :cancel, deadline(50), kill: slow) == handles
    assert length(runs()) <= 2

    # A 10 s TERM grace stops at the 50 ms deadline rather than waiting past @load_ms.
    until = deadline(50)
    opts = [kill: fake_kill([4242], unkillable: [4242]), grace_ms: 10_000]
    assert release([command: 4242], :cancel, until, opts) == [command: 4242]
    assert System.monotonic_time(:millisecond) - until < @load_ms
  end

  describe "the release record (docs/features/tool-resource-release.md)" do
    test "confirmed records prevent re-signaling recycled PGIDs across callers and tasks" do
      # Single command (timeout then delivery), shared call/server handles, and Task cleanup.
      assert_no_resignal([100], [handle(:command, 100)], :cancel, :deliver, [{"-TERM", ["-100"]}])

      server = [handle(:command, 100), handle(:watchdog, 200)]
      assert_no_resignal([100], server, :cancel, :cancel, [{"-TERM", ["-100"]}])

      assert_no_resignal([], [handle(:watchdog, 200)], :deliver, :cancel, [], in_task?: true)
    end

    defp assert_no_resignal(live, handles, m1, m2, expected_signals, opts \\ []) do
      {kill, reuse} = reusable(live)
      first = fn -> Group.release(handles, m1, deadline(5_000), kill: kill, grace_ms: 0) end
      res = if opts[:in_task?], do: Task.await(Task.async(first)), else: first.()
      assert res == []
      assert signals() == expected_signals
      Enum.each(handles, fn {_, pgid, _} -> reuse.(pgid) end)
      assert Group.release(handles, m2, deadline(5_000), kill: kill) == []
      assert runs() == []
    end

    test "deduplicates shared records in one release and retries unconfirmed or raised ones" do
      # Duplicate handles with one record signal once and share one outcome.
      {kill, _reuse} = reusable([100])
      command = handle(:command, 100)
      assert Group.release([command, command], :deliver, deadline(5_000), kill: kill) == []
      assert signals() == [{"-KILL", ["-100"]}]

      stuck = handle(:command, 4242)
      kill = fake_kill([4242], unkillable: [4242])
      assert Group.release([stuck, stuck], :deliver, deadline(100), kill: kill) == [stuck, stuck]
      _ = runs()

      # Raising release leaves the record unconfirmed so the next release retries.
      retry_cmd = handle(:command, 100)
      raising = fn _args -> raise ErlangError, original: :emfile end

      assert_raise ErlangError, fn ->
        Group.release([retry_cmd], :deliver, deadline(5_000), kill: raising)
      end

      {kill, _reuse} = reusable([100])
      assert Group.release([retry_cmd], :deliver, deadline(5_000), kill: kill) == []
      assert {"-KILL", ["-100"]} in signals()

      # Unconfirmed survival on a prior release allows a later release to retry and succeed.
      {kill, _reuse} = reusable([4242])
      assert Group.release([stuck], :deliver, deadline(5_000), kill: kill) == []
      assert {"-KILL", ["-4242"]} in signals()
    end
  end

  test "two real groups are both killed" do
    g1 = spawn_group()
    g2 = spawn_group()
    assert release([command: g1, command: g2], :deliver, deadline(5_000)) == []
    assert group_gone_within?(g1, 0)
    assert group_gone_within?(g2, 0)
  end

  defp spawn_group do
    perl = System.find_executable("perl")
    script = ~S|setpgrp(0, 0); syswrite(STDOUT, "$$\n"); exec "sleep", "60"|
    port = Port.open({:spawn_executable, perl}, [:binary, {:args, ["-e", script]}])

    receive do
      {^port, {:data, line}} -> String.to_integer(String.trim(line))
    after
      Events.wait_ms() -> flunk("no group pid")
    end
  end
end
