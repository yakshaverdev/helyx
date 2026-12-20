defmodule Helyx.Watchdog.HarnessStopTest do
  # The stop path of a provider process end to end (#199,
  # `docs/features/long-lived-harness.md`, "Program lifecycle"): a program under the
  # watchdog, a session, and the hands. The stop sends no end of input: the
  # closed port makes the watchdog stop the program group.
  use ExUnit.Case, async: true

  import Helyx.Test.OSHelpers

  alias Helyx.Session
  alias Helyx.Test.WatchdogHarness

  setup do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [WatchdogHarness]})
    %{core: core}
  end

  # The default reply bound here, 60 s, is longer than the wait of
  # `turn_end/0`, the cap of a wait. Thus the deadline does not end the turn
  # in a test that does not set one (#228).
  defp start(core, model, reply_ms \\ 60_000) do
    {:ok, session} = Session.start(core, model: "wdh/#{model}")
    on_exit(fn -> File.rm(WatchdogHarness.pid_path(session.id)) end)
    pid = Session.pid(session)
    :sys.replace_state(pid, &%{&1 | provider_ms: %{&1.provider_ms | reply: reply_ms}})
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    {session, wait_for_pid(WatchdogHarness.pid_path(session.id))}
  end

  defp turn_end, do: List.last(Helyx.Test.Events.collect_until(:turn_end))

  test "a blocked callback: the armed kill stops the program group", %{core: core} do
    {_session, group} = start(core, "block", 300)
    assert turn_end().data.error == ":provider_timeout"
    assert group_gone_within?(group)
  end

  # The session stops its hands before it ends, so the hands never run a
  # release after the Core stopped its task supervisor (#219): they end with
  # `:shutdown`, not a crash, before the Core stop returns.
  test "a Core stop with an idle provider process ends the program group", %{core: core} do
    {session, group} = start(core, "idle")
    assert turn_end().data.outcome == :done
    {hands, ref} = monitor_hands(session)
    Process.flag(:trap_exit, true)
    :ok = stop_supervised(core)
    refute Process.alive?(hands)
    assert_receive {:DOWN, ^ref, :process, _, :shutdown}
    assert group_gone_within?(group)
  end

  test "a Core stop during a connected turn ends the program group", %{core: core} do
    {session, group} = start(core, "hang")
    {hands, ref} = monitor_hands(session)
    Process.flag(:trap_exit, true)
    :ok = stop_supervised(core)
    refute Process.alive?(hands)
    assert_receive {:DOWN, ^ref, :process, _, :shutdown}
    assert group_gone_within?(group)
  end

  defp monitor_hands(session) do
    hands = :sys.get_state(Session.pid(session)).hands
    {hands, Process.monitor(hands)}
  end

  # The watchdog exits with the command's status, or the port closes with
  # `:epipe` when a part of the write still waits in it, and that exit
  # signal ends the provider process (#390).
  test "input over the watchdog stdin cap stops the program group and fails the turn",
       %{core: core} do
    {_session, group} = start(core, "flood")
    error = turn_end().data.error
    assert error =~ ~r/^{:provider_stop, {:exit_status, \d+}}$/ or error == "{:task_exit, :epipe}"
    assert group_gone_within?(group)
  end

  test "unattended silent hung harness terminates on turn inactivity and kills its process group" do
    core = :"core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: core, plugins: [WatchdogHarness], turn_inactivity_ms: 150}
    )

    {:ok, session} = Session.start(core, model: "wdh/hang")
    on_exit(fn -> File.rm(WatchdogHarness.pid_path(session.id)) end)

    :ok = Session.prompt(session, "go")
    group = wait_for_pid(WatchdogHarness.pid_path(session.id))

    assert group_gone_within?(group)

    Helyx.Test.Events.wait_until(
      fn ->
        match?(
          %Helyx.Session.Server.Flow.Idle{provider: :none},
          :sys.get_state(Session.pid(session)).phase
        )
      end,
      Helyx.Test.Events.wait_ms(),
      "session to return to idle after inactivity timeout"
    )
  end
end
