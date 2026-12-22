defmodule Helyx.Session.HandsBusyTest do
  # A provider start while the hands are busy (#677): the session takes the
  # answer of the hands in its loop, so it takes calls while it waits
  # (docs/features/session-lifecycle.md, "Provider death"). A suspended hands
  # process stands in for a release that blocks it past any call timeout.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.Session
  alias Helyx.Session.Server.Flow

  setup :start_core

  defp state(session), do: :sys.get_state(Session.pid(session))

  defp start(core, model \\ "test/ok") do
    {:ok, session} = Session.start(core, model: model)
    {:ok, _, _} = Session.subscribe(session)
    {session, state(session).hands}
  end

  defp start_aborted(session, hands) do
    :sys.suspend(hands)
    :ok = Session.prompt(session, "hi")
    abort = Task.async(fn -> Session.abort(session) end)
    assert List.last(collect_until(:turn_end)).data == %{outcome: :aborted}
    abort
  end

  test "turn start waits for busy hands while session takes calls", %{core: core} do
    {session, hands} = start(core)
    :sys.suspend(hands)
    assert :ok = Session.prompt(session, "hi")
    assert {:error, :turn_running} = Session.prompt(session, "again")
    assert %{phase: %{provider: %Flow.Connecting{pid: nil}}} = state(session)
    :sys.resume(hands)
    assert stop_reason(collect_until(:turn_end)) == :end_turn
  end

  test "abort during busy start holds until answer then runs follow-up", %{core: core} do
    {session, hands} = start(core)
    abort = start_aborted(session, hands)
    # The suspended hands cannot answer, so the wait cannot end.
    assert Task.yield(abort, 0) == nil
    assert :ok = Session.follow_up(session, "next")
    :sys.resume(hands)
    assert :ok = Task.await(abort)
    assert stop_reason(collect_until(:turn_end)) == :end_turn
    assert %{phase: %Flow.Idle{provider: %Flow.Up{pid: pid}}} = state(session)
    assert is_pid(pid)
  end

  # `Helyx.Test.Connected` reports its `init/3` to the test process. The
  # process runs as one whose start answer came before the abort (#726), and
  # its idle close is armed.
  test "start after abort runs init/3 and arms idle close", %{core: core} do
    Process.register(self(), Helyx.Test.Connected.controller(core))
    {session, hands} = start(core, "conn/hang")
    abort = start_aborted(session, hands)
    :sys.resume(hands)
    assert :ok = Task.await(abort)
    assert_receive {:conn, :init, proc, _}

    wait_until(fn ->
      s = state(session)
      match?(%{phase: %Flow.Idle{provider: %Flow.Up{pid: ^proc}}, idle: r} when r != nil, s)
    end)
  end

  test "refused start ends an aborted wait and fails a subsequent turn", %{core: core} do
    {session, hands} = start(core)
    abort = start_aborted(session, hands)
    # An unconfirmed handle makes the hands refuse the start.
    :sys.replace_state(hands, &%{&1 | unconfirmed: [:test]})
    :sys.resume(hands)
    assert :ok = Task.await(abort)
    assert %{phase: %Flow.Idle{provider: :none}} = state(session)

    :ok = Session.prompt(session, "again")
    error = "a resource from an earlier call could not be released; the call was not run"
    assert List.last(collect_until(:turn_end)).data == %{outcome: :error, error: error}
    assert %{phase: %{provider: :none}} = state(session)
  end
end
