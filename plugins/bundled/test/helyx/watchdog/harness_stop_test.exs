defmodule Helyx.Watchdog.HarnessStopTest do
  # End-to-end provider stop paths under the watchdog, session, and hands (#199).
  use ExUnit.Case, async: true

  import Helyx.Test.OSHelpers

  alias Helyx.Session
  alias Helyx.Test.Events
  alias Helyx.Test.WatchdogHarness

  defp start_core(opts \\ []) do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, [name: core, plugins: [WatchdogHarness]] ++ opts})
    core
  end

  # Default 60 s reply bound exceeds Events.wait_ms/0 so unrelated tests do not time out (#228).
  defp start_turn(core, model, opts \\ []) do
    {:ok, session} = Session.start(core, model: "wdh/#{model}", cwd: File.cwd!())
    on_exit(fn -> File.rm(WatchdogHarness.pid_path(session.id)) end)
    reply_ms = Keyword.get(opts, :reply_ms, 60_000)
    pid = Session.pid(session)
    :sys.replace_state(pid, &%{&1 | provider_ms: %{&1.provider_ms | reply: reply_ms}})
    unless opts[:unattended?], do: assert({:ok, _, _} = Session.subscribe(session))
    :ok = Session.prompt(session, "go")
    {session, wait_for_pid(WatchdogHarness.pid_path(session.id))}
  end

  defp turn_end, do: List.last(Events.collect_until(:turn_end))

  test "provider timeout and stdin-cap overflow stop the program group and fail the turn" do
    core = start_core()

    {_session, group} = start_turn(core, "block", reply_ms: 300)
    assert turn_end().data.error == ":provider_timeout"
    assert group_gone_within?(group)

    # Watchdog exits with status or port hits :epipe if a write is still queued (#390).
    {_session, group} = start_turn(core, "flood")
    error = turn_end().data.error
    assert error =~ ~r/^{:provider_stop, {:exit_status, \d+}}$/ or error == "{:task_exit, :epipe}"
    assert group_gone_within?(group)
  end

  # Session stops its hands with :shutdown before Core stop returns (#219).
  test "Core stop shuts down hands and kills the program group when idle or mid-turn" do
    Process.flag(:trap_exit, true)

    for {model, wait_done?} <- [{"idle", true}, {"hang", false}] do
      core = start_core()
      {session, group} = start_turn(core, model)
      if wait_done?, do: assert(turn_end().data.outcome == :done)
      hands = :sys.get_state(Session.pid(session)).hands
      ref = Process.monitor(hands)
      :ok = stop_supervised(core)
      refute Process.alive?(hands)
      assert_receive {:DOWN, ^ref, :process, _, :shutdown}
      assert group_gone_within?(group)
    end
  end

  test "unattended silent hung harness stops on turn inactivity and kills its process group" do
    core = start_core(turn_inactivity_ms: 150)
    {session, group} = start_turn(core, "hang", unattended?: true)

    assert group_gone_within?(group)
    assert Session.abort(session) == :ok
    {:ok, snapshot, _ref} = Session.subscribe(session)
    assert snapshot.turn == nil
  end
end
