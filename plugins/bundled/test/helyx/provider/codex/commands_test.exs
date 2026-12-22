defmodule Helyx.Provider.Codex.CommandsTest do
  # Aborts during a turn, and the commands that a turn runs.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.Events
  import Helyx.Test.OSHelpers

  alias Helyx.{HarnessIO, Message, Session}

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  # A completion with a status that does not end the item.
  @not_ended %{status: "inProgress", exitCode: nil}

  defp running, do: started(tid(), command("exec-1", %{status: "inProgress"}))
  defp end_of_turn, do: of_type(collect_until(:turn_end), :turn_end)
  defp prompt_end(session, text), do: of_type(prompt(session, text), :turn_end)

  defp resume_turn(bin, n, text) do
    initialize(bin, n)
    on(bin, n, "thread/resume", [j(%{id: "@", result: %{thread: thread(tid())}})])
    on(bin, n, "turn/start", turn(tid(), reply(tid(), text)))
  end

  defp with_session(ctx, name, setup_bin, fun) do
    dir = Path.join(ctx.tmp_dir, name)
    sub = %{ctx | bin: Path.join(dir, "bin"), work: Path.join(dir, "work")}
    Enum.each([sub.bin, sub.work], &File.mkdir_p!/1)
    File.cp!(Path.join(ctx.bin, "codex"), Path.join(sub.bin, "codex"))
    setup_bin.(sub.bin)
    session = start(sub)

    try do
      fun.(sub.bin, session)
    after
      if pid = Session.pid(session), do: GenServer.stop(pid)
    end
  end

  # Like codex: a command in a process group of its own, which the program
  # ends 3 s after the first TERM (the watchdog and the release each send
  # one); a KILL of the program's group would leave it running.
  defp with_own_group(ctx, name, after_pid, extra, fun) do
    setup_bin = fn bin ->
      for {file, lines} <- extra, do: lines_file(bin, file, lines)

      script = """
      perl -e 'setpgrp(0, 0); exec "sleep", "30"' </dev/null >/dev/null 2>&1 &
      c=$!
      trap 'trap "" TERM; sleep 3; kill -9 $c; exit 0' TERM
      echo $c > "$d/pid"
      #{after_pid}
      while :; do sleep 0.1; done
      """

      fresh(bin, 1, tid(), [running()], script)
    end

    with_session(ctx, name, setup_bin, &fun.(&1, &2, Path.join(&1, "pid")))
  end

  test "abort interrupts model output on the same program, or stops and resumes a command", ctx do
    interrupt_ok = [j(%{id: "@", result: %{}}), turn_end(tid(), "interrupted")]

    # 1. Model output: turn/interrupt cancels the turn and the program serves the next one.
    setup_model = fn bin ->
      fresh(bin, 1, tid(), [delta(tid(), "msg_1", "thinking")])
      on(bin, 1, "turn/interrupt", interrupt_ok)
      on(bin, 1, "turn/start", as_turn(turn(tid(), reply(tid(), "Next.")), "turn2"), "", 2)
    end

    with_session(ctx, "model", setup_model, fn bin, session ->
      :ok = Session.prompt(session, "wait")
      collect_until(:message_update)
      :ok = Session.abort(session)
      assert [%{outcome: :aborted}] = end_of_turn()

      assert %{"params" => %{"threadId" => tid(), "turnId" => "turn1"}} =
               request(bin, 1, "turn/interrupt")

      assert [%{outcome: :done}] = prompt_end(session, "next")
      assert runs(bin) == "1"
    end)

    # 2. Running command: stops the program group and resumes the thread on a new program (#385).
    setup_cmd = fn bin ->
      fresh(bin, 1, tid(), [running()], ~s{sleep 30 &\necho $! > "$d/pid"\n})
      on(bin, 1, "turn/interrupt", interrupt_ok)
    end

    with_session(ctx, "cmd", setup_cmd, fn bin, session ->
      :ok = Session.prompt(session, "wait")
      collect_until(:message_update)
      pid = wait_for_pid(Path.join(bin, "pid"))
      # The abort returns only when the program's group is gone.
      :ok = Session.abort(session)
      refute os_alive?(pid)
      assert request(bin, 1, "turn/interrupt") == nil
      assert [%{outcome: :aborted}] = end_of_turn()

      resume_turn(bin, 2, "Back.")
      assert [%{outcome: :done}] = prompt_end(session, "back")
      assert runs(bin) == "2"

      assert %{"params" => %{"threadId" => tid(), "input" => [%{"text" => "back"}]}} =
               request(bin, 2, "turn/start")
    end)
  end

  test "command item errors and failures stop the provider with the right events",
       %{bin: bin, work: work} do
    done_turn = turn_end(tid(), "completed")
    # 1. An inProgress completion stops the provider before the turn's end.
    fresh(bin, 1, tid(), [running(), completed(tid(), command("exec-1", @not_ended)), done_turn])
    # 2. One write, so one read holds both lines (#457).
    lines_file(bin, "failed", [running(), turn_end(tid(), "failed", "usage limit")])
    fresh(bin, 2, tid(), [], ~s(out "$d/failed"\n))

    for stop <- [{:malformed, "item/completed"}, :command_running] do
      assert [{:resume_id, stored_tid(), 0}, {:tool_call, %{id: "exec-1"}}, {:stop, ^stop}] =
               run_direct([Message.user("go")], work)
    end

    # 3-4. Command starts with no turn id or no string id.
    starts = [
      note(tid(), "item/started", %{item: command("exec-1", %{status: "inProgress"})}),
      started(tid(), command(7, %{status: "inProgress"}))
    ]

    for {start, n} <- Enum.with_index(starts, 3) do
      fresh(bin, n, tid(), [start, done_turn])

      assert run_direct([Message.user("go")], work) ==
               [{:resume_id, stored_tid(), 0}, {:stop, {:malformed, "item/started"}}]
    end
  end

  @tag :slow
  test "stop paths with a running command let the program end its own-group child", ctx do
    with_own_group(ctx, "abort", "", [], fn _, session, pidfile ->
      :ok = Session.prompt(session, "wait")
      collect_until(:message_update)
      pid = wait_for_pid(pidfile)
      :ok = Session.abort(session)
      refute os_alive?(pid)
      assert [%{outcome: :aborted}] = end_of_turn()
    end)

    over_cap = ~s{perl -e 'print "x" x #{HarnessIO.line_max_bytes() + 1}, "\\n"'}

    with_own_group(ctx, "cap", over_cap, [], fn _, session, pidfile ->
      :ok = Session.prompt(session, "wait")
      # The release returns before the session gets the end of the harness.
      err = "{:provider_stop, {:line_over_limit, 16777216}}"
      assert [%{outcome: :error, error: ^err}] = end_of_turn()
      refute os_alive?(wait_for_pid(pidfile))
    end)

    bad_done = [{"line", [completed(tid(), command("exec-1", @not_ended))]}]

    with_own_group(ctx, "malformed", ~s(cat "$d/line"), bad_done, fn bin, session, pidfile ->
      err = ~s({:provider_stop, {:malformed, "item/completed"}})
      assert [%{outcome: :error, error: ^err}] = prompt_end(session, "go")
      refute os_alive?(wait_for_pid(pidfile))
      :ok = Session.abort(session)
      assert request(bin, 1, "turn/interrupt") == nil
    end)

    # The failure comes after `go`, once the test has seen the tool call.
    wait_go = ~s{while [ ! -f "$d/go" ]; do sleep 0.02; done; cat "$d/failed"}
    failed = [{"failed", [turn_end(tid(), "failed", "usage limit")]}]

    with_own_group(ctx, "failed", wait_go, failed, fn bin, session, pidfile ->
      # The failure kept the message with the command and its `aborted`
      # result (#385), so the next program resumes the thread.
      resume_turn(bin, 2, "Back.")
      :ok = Session.prompt(session, "go")
      collect_until(:message_update)
      go(bin)
      assert [%{outcome: :error, error: "{:provider_stop, :command_running}"}] = end_of_turn()
      # The release ended the command before the next turn.
      refute os_alive?(wait_for_pid(pidfile))
      assert [%{outcome: :done}] = prompt_end(session, "again")
      assert runs(bin) == "2"
      assert %{"params" => %{"threadId" => tid()}} = request(bin, 2, "turn/start")
    end)
  end
end
