defmodule Helyx.SendTest do
  # The one sender of a text to a session that a stop may unload
  # (docs/features/idle-unload.md): it sends again only when the first send
  # proves that the session took nothing.
  use ExUnit.Case, async: true

  import Helyx.Test.Idle

  alias Helyx.Send
  alias Helyx.Session

  @session %Session{id: "idle_unload1", core: __MODULE__}

  defp run_send(first, second \\ :ok, load_result \\ {:ok, @session}) do
    counter = :counters.new(2, [])

    send = fn _session ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == 1, do: first, else: second
    end

    load = fn ->
      :counters.add(counter, 2, 1)
      load_result
    end

    {Send.text(@session, send, load), :counters.get(counter, 1), :counters.get(counter, 2)}
  end

  test "retries once only when the first send proves the session took nothing" do
    noproc = {:error, {:stopped, :noproc}}
    not_found = {:error, :session_not_found}
    too_many = {:error, :too_many_sessions}

    for {first, expected} <- [
          # Session took nothing: reload and send again.
          {noproc, {:ok, 2, 1}},
          {{:error, {:stopped, {:shutdown, :idle}}}, {:ok, 2, 1}},
          # Session may have taken the text (docs/features/hub.md, decision 12): no second send.
          {{:error, {:stopped, :killed}}, {not_found, 1, 0}},
          {{:error, {:stopped, :normal}}, {not_found, 1, 0}},
          {{:error, {:stopped, {:shutdown, :boom}}}, {not_found, 1, 0}},
          {{:error, {:stopped, {:badmatch, :boom}}}, {not_found, 1, 0}},
          # Non-stop results pass through without reloading.
          {{:error, :turn_running}, {{:error, :turn_running}, 1, 0}},
          {:exit, {:exit, 1, 0}}
        ] do
      assert run_send(first) == expected, "first=#{inspect(first)}"
    end

    assert run_send(noproc, noproc) == {not_found, 2, 1}, "second send stopped"
    assert run_send(noproc, :ok, too_many) == {too_many, 1, 1}, "load error surfaces"
  end

  # The exact exit reason that the idle stop gives a caller that waits: the
  # sender matches this value, not a guess (docs/features/idle-unload.md).
  @tag :tmp_dir
  test "the exit reason of the idle stop is {:shutdown, :idle}", %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: core, plugins: [Helyx.Provider.Fake], sessions_dir: dir},
      id: :core
    )

    {:ok, session} = Helyx.Sessions.start(core, cwd: File.cwd!(), model: "fake/echo")
    pid = Session.pid(session)
    ref = Process.monitor(pid)

    # Suspend first so the armed timer cannot fire before the prompt is queued (#193).
    :sys.suspend(pid)
    arm_timer(session)
    Helyx.Test.Events.wait_until(fn -> mailbox(pid) == 1 end)

    call = Task.async(fn -> Session.send_text(session, :prompt, "hi", []) end)
    Helyx.Test.Events.wait_until(fn -> mailbox(pid) == 2 end)
    :sys.resume(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :idle}}
    assert Task.await(call) == {:error, {:stopped, {:shutdown, :idle}}}
  end

  defp mailbox(pid) do
    {:message_queue_len, n} = Process.info(pid, :message_queue_len)
    n
  end
end
