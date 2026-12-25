defmodule Helyx.Provider.HarnessEpipeTest do
  # A write to a dead watchdog after the go-ahead (#167, #390). The fake codex
  # holds the port's stdout open (but not its stdin, which is the watchdog's),
  # so the port stays open after the watchdog dies. PATH is global, so not async.
  use ExUnit.Case, async: false

  import Helyx.Test.CodexFake, only: [j: 1, start: 1, thread: 1]
  import Helyx.Test.OSHelpers

  alias Helyx.Provider.{ClaudeCode, Codex}
  alias Helyx.Session
  alias Helyx.Test.Events

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    %{bin: bin, dir: dir}
  end

  defp program(bin, name, script) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> script)
    File.chmod!(path, 0o755)
  end

  # Polls the port queue every 10 ms: the BEAM has no event for bytes waiting
  # in a port's driver queue.
  defp kill_when_queued(watchdog) do
    os_pid = String.to_integer(watchdog)
    check = fn -> Enum.any?(Port.list(), &queued?(&1, os_pid)) end
    Events.wait_until(check, Events.wait_ms(), "the port queue stayed empty")
    System.cmd("kill", ["-KILL", watchdog])
  end

  defp queued?(port, os_pid) do
    Port.info(port, :os_pid) == {:os_pid, os_pid} and
      match?({:queue_size, n} when n > 0, Port.info(port, :queue_size))
  end

  # The generic failure path (#390): the fake codex stops its watchdog, then
  # answers `initialize`, and `thread/start` repeatedly (early answers are
  # dropped), so `turn/start` waits in the port's queue. Killing only the
  # watchdog triggers EPIPE, ending the provider process; the session fails
  # the turn and lives on, and release kills the program group (ADR 0004).
  test "a write to a dead watchdog ends the provider process and fails the turn",
       %{bin: bin, dir: dir} do
    init = j(%{id: 1, result: %{userAgent: "fake", platformOs: "macos"}})
    start = j(%{id: 2, result: %{thread: thread("t1")}})

    program(bin, "codex", """
    echo $PPID > #{Path.join(dir, "watchdog")}
    echo $$ > #{Path.join(dir, "group")}
    kill -STOP $PPID
    printf '%s\\n' '#{init}'
    while :; do sleep 0.05; printf '%s\\n' '#{start}'; done
    """)

    core = :"core_#{System.unique_integer([:positive])}"
    sessions = Path.join(dir, "sessions")
    start_supervised!({Helyx.Core, name: core, plugins: [Codex], sessions_dir: sessions})
    session = start(%{core: core, work: dir, sessions: sessions})
    :ok = Session.prompt(session, String.duplicate("x", 400_000))

    group = wait_for_pid(Path.join(dir, "group"))
    kill_when_queued(wait_for_pid(Path.join(dir, "watchdog")))

    assert List.last(Events.collect_until(:turn_end)).data.error == inspect({:task_exit, :epipe})
    assert Process.alive?(Session.pid(session))
    assert group_gone_within?(group)
  end

  # The provider process does not trap exits: an abort while the start at the
  # first turn waits for the command group hold ends it at once.
  test "Claude Code: a shutdown of the hands during the start ends the harness at once",
       %{bin: bin} do
    program(bin, "claude", "exec sleep 30\n")
    test = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:helyx_session, test)
        {:ok, state} = ClaudeCode.init("haiku", [], cwd: File.cwd!())
        context = %Helyx.Context{messages: [Helyx.Message.user("x")]}
        ClaudeCode.request({:turn, "t1", context}, make_ref(), state)
      end)

    assert_receive {:"$gen_call", from, {:hold, {:watchdog, _watchdog, _record}}}
    GenServer.reply(from, :ok)
    assert_receive {:"$gen_call", _from, {:hold, {:command, group, _record}}}
    Process.exit(pid, :shutdown)
    assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}
    assert group_gone_within?(group)
  end
end
