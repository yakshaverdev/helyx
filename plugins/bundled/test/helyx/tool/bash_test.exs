defmodule Helyx.Tool.BashTest do
  use ExUnit.Case, async: true

  import Helyx.Test.OSHelpers

  alias Helyx.{Event, Message, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Test.{Events, Hands, ToolRunner}
  alias Helyx.Tool.Bash
  alias Helyx.Tool.Bash.Out

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # A direct `run/2` holds its groups with these hands.
    Hands.fake()
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake, Bash]})

    %{
      core: core,
      run: fn args ->
        result = ToolRunner.run_tool(core, bash_call(args), dir)
        Events.collect_until(:turn_end)
        result
      end
    }
  end

  defp bash(command, dir, opts \\ %{}), do: Bash.run(Map.put(opts, "command", command), dir)
  defp bash_call(args, id \\ "c"), do: %ToolCall{id: id, name: "bash", arguments: args}
  defp subdir(dir, name), do: dir |> Path.join(name) |> tap(&File.mkdir_p!/1)

  defp start_command(core, dir, command),
    do: ToolRunner.start_tool(core, bash_call(%{"command" => command}), dir)

  defp drain_events do
    receive do
      {:helyx_event, _} -> drain_events()
    after
      0 -> :ok
    end
  end

  defp stop_session(session) do
    :ok = GenServer.stop(Session.pid(session))
    drain_events()
  end

  # The release Task that the caller starts at the limit: its one linked pid.
  defp release_task(caller, ms \\ Events.wait_ms()) do
    {:links, links} = Process.info(caller, :links)

    case {for(pid <- links, is_pid(pid), do: pid), ms} do
      {[task], _} ->
        task

      {[], ms} when ms > 0 ->
        Process.sleep(1)
        release_task(caller, ms - 1)

      _ ->
        flunk("the caller started no release Task")
    end
  end

  defp forward(pid) do
    receive do
      message -> send(pid, message)
    end

    forward(pid)
  end

  test "runs commands in cwd with merged stderr closed stdin valid UTF-8 and own pgid",
       %{tmp_dir: dir, run: run} do
    for {command, expected} <- [
          {"pwd; echo err >&2", "#{dir}\nerr\n"},
          {"true", "(no output)"},
          {"cat", "(no output)"},
          {~S|printf 'a\xffb'|, "a\uFFFDb"}
        ] do
      result = run.(%{"command" => command})
      refute result.is_error, command
      assert Message.text(result) == expected, command
    end

    {beam_pgid, 0} = System.cmd("ps", ["-o", "pgid=", "-p", System.pid()])

    [pgid, pid, ppid] =
      run.(%{"command" => "ps -o pgid= -p $$ | tr -d ' '; echo $$; echo $PPID"})
      |> Message.text()
      |> String.split("\n", trim: true)

    assert pgid in [pid, ppid]
    refute pgid == String.trim(beam_pgid)

    # Marker-like first output and exit codes 2/127/137/255 are not failed starts (#52, #70).
    assert bash("echo 0; echo nope", dir) == {:ok, "0\nnope\n"}

    for status <- [2, 3, 127, 137, 255] do
      command = if status == 137, do: "kill -KILL $$", else: "exit #{status}"
      assert bash(command, dir) == {:ok, "(no output)\nExit code: #{status}"}
    end

    assert bash("echo partial; exit 3", dir) == {:ok, "partial\n\nExit code: 3"}

    Hands.fake(self())
    assert {:ok, _text} = bash("true", dir)
    assert_received {:held, {:watchdog, os_pid, watchdog}} when is_integer(os_pid)
    assert_received {:held, {:command, group, command}} when is_integer(group)
    assert is_reference(watchdog) and is_reference(command)
  end

  test "truncates long output and bounds the in-memory tail buffer", %{run: run} do
    keep = 4 * Helyx.Text.max_bytes()
    under = String.duplicate("x", 2 * keep - 1)
    at = String.duplicate("x", 2 * keep)
    assert Bash.keep_tail(under) == {under, false}
    assert Bash.keep_tail(at) == {at, false}
    assert {<<_::binary-size(^keep)>>, true} = Bash.keep_tail(at <> "x")

    long = Message.text(run.(%{"command" => "seq 1 3000"}))
    assert String.starts_with?(long, "[truncated: showing lines 1001-3000 of 3000]\n1001\n")

    huge = Message.text(run.(%{"command" => "seq 1 200000"}))

    assert String.starts_with?(
             huge,
             "[output cut: only the last 204800 bytes were kept]\n[truncated:"
           )

    [_, total] = Regex.run(~r/of (\d+)\]/, huge)
    assert String.to_integer(total) < 200_000
    assert String.ends_with?(huge, "\n200000")
  end

  test "rejects missing args NUL bytes bad or empty cwd and caps long start reasons",
       %{tmp_dir: dir, run: run} do
    missing = run.(%{})
    assert missing.is_error
    assert Message.text(missing) == "command is required"

    ran = Path.join(dir, "ran")
    nul = run.(%{"command" => "echo hi" <> <<0>> <> "; touch #{ran}"})
    assert nul.is_error
    assert Message.text(nul) =~ "NUL"

    # Unenterable cwd must return a start error, not exit code 2 (issue #52).
    gone = Path.join(dir, "gone")
    File.mkdir_p!(gone)
    File.rmdir!(gone)
    assert {:error, text} = bash("touch #{ran}", gone)
    assert text =~ "did not start" and text =~ gone and text =~ "No such file"
    refute File.exists?(ran)

    for opts <- [%{}, %{"workdir" => "/etc"}] do
      assert {:error, empty_text} = bash("pwd", "", opts)
      assert empty_text =~ "did not start"
    end

    cwd = "/" <> String.duplicate("x", 60_000)
    assert {:error, "the command did not start: " <> reason} = bash("pwd", cwd)
    assert byte_size(reason) == Helyx.Watchdog.reason_max_bytes()
  end

  # Watchdog release drops its hold when confirmed gone; if a slow caller misses
  # `gone_ms`, the remaining handle stays held for hands release (#802).
  test "a start that did not start the command leaves no held handle (#802)", %{tmp_dir: dir} do
    test = self()
    tracer = spawn_link(fn -> forward(test) end)
    match = [{:_, [], [{:return_trace}]}]
    Code.ensure_loaded!(Helyx.Watchdog.Group)
    1 = :erlang.trace_pattern({Helyx.Watchdog.Group, :release, 4}, match, [:local])
    1 = :erlang.trace(self(), true, [:call, {:tracer, tracer}])
    assert {:error, _} = bash("pwd", Path.join(dir, "gone"))
    1 = :erlang.trace(self(), false, [:call])
    :erlang.trace_pattern({Helyx.Watchdog.Group, :release, 4}, false, [:local])

    assert_receive {:trace, ^test, :return_from, {Helyx.Watchdog.Group, :release, 4}, left}
    assert Hands.held() == left
    for {:watchdog, group, _record} <- left, do: assert(group_gone_within?(group, 0))
  end

  test "tool spec description and watchdog availability check" do
    params = Bash.parameters()
    props = params["properties"]
    assert %{"type" => "integer", "minimum" => 1, "maximum" => 86_400} = props["timeout"]
    assert %{"type" => "string"} = props["workdir"]
    assert params["required"] == ["command"]

    for token <- ["120", "600", "3600", "86400", ".git/hooks", ".git/config"],
        do: assert(Bash.description() =~ token)

    assert :ok = Bash.check()
  end

  test "detached children and aborts with TERM grace or hard kill end the process group",
       %{core: core, tmp_dir: dir, run: run} do
    # Background child keeping stdout open holds the call until it exits and finishes writing.
    late = run.(%{"command" => "(sleep 0.2; echo late) & echo hi"}) |> Message.text()
    assert late =~ "hi\n" and late =~ "late\n"

    pid =
      run.(%{"command" => "sleep 60 >/dev/null 2>&1 & echo $!"})
      |> Message.text()
      |> String.trim()

    assert gone_within?(pid)

    abort_dir = subdir(dir, "abort")
    session = start_command(core, abort_dir, "echo $$ > pid; sleep 60 & echo $! > child; wait")
    pid = wait_for_pid(Path.join(abort_dir, "pid"))
    child = wait_for_pid(Path.join(abort_dir, "child"))
    :ok = Session.abort(session)
    refute os_alive?(pid)
    refute os_alive?(child)
    turn_end = List.last(Events.collect_until(:turn_end))
    assert %Event{type: :turn_end, data: %{outcome: :aborted}} = turn_end

    term_dir = subdir(dir, "ignore_term")
    session = start_command(core, term_dir, "trap '' TERM; echo $$ > pid; sleep 60")
    pid = wait_for_pid(Path.join(term_dir, "pid"))
    :ok = Session.abort(session)
    refute os_alive?(pid)
    Events.collect_until(:turn_end)
  end

  # Suspending the Task traps the abort between port close and tool cleanup so
  # only the group held by the hands can reap the surviving child.
  @tag :slow
  test "abort kills the child of a shell that already exited", %{core: core, tmp_dir: dir} do
    cmd = "echo $$ > pid; sleep 60 >/dev/null 2>&1 & echo $! > child; sleep 1"
    session = start_command(core, dir, cmd)
    pid = wait_for_pid(Path.join(dir, "pid"))
    child = wait_for_pid(Path.join(dir, "child"))
    true = :erlang.suspend_process(ToolRunner.running_tool(session).task)
    assert gone_within?(pid), "the shell did not exit"

    :ok = Session.abort(session)
    refute os_alive?(child)
  end

  # ADR 0004: normal Core stop and killed hands both sever the port so watchdog reaps.
  test "stopping Core or killing the hands terminates running commands",
       %{core: core, tmp_dir: dir} do
    stop_dir = subdir(dir, "stop")
    stop_core = :"core_stop_#{System.unique_integer([:positive])}"
    {:ok, sup} = Helyx.Core.start_link(name: stop_core, plugins: [Fake, Bash])
    _session = start_command(stop_core, stop_dir, "echo $$ > pid; exec sleep 30")
    pid = wait_for_pid(Path.join(stop_dir, "pid"))
    :ok = Supervisor.stop(sup)
    assert gone_within?(pid)
    drain_events()

    hands_dir = subdir(dir, "hands")
    session = start_command(core, hands_dir, "echo $$ > pid; exec sleep 30")
    pid = wait_for_pid(Path.join(hands_dir, "pid"))
    %{hands: hands, task: task} = ToolRunner.running_tool(session)
    ref = Process.monitor(task)
    Process.exit(hands, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert gone_within?(pid)
  end

  describe "time limit (#482)" do
    # Holds perl/bash startup plus first output under load (#562).
    @load_start_s 3
    @timed_out "Timed out after #{@load_start_s} s: the command group was released."

    defp run_limited(command, dir), do: bash(command, dir, %{"timeout" => @load_start_s})

    defp spawn_limited(command, dir) do
      test = self()

      spawn(fn ->
        Hands.fake()
        send(test, run_limited(command, dir))
      end)
    end

    test "validates foreground timeout bounds 1..600 and nil without running invalid inputs",
         %{tmp_dir: dir} do
      ran = Path.join(dir, "ran")

      for timeout <- [0, -1, 601, 5.0, "5", true] do
        assert {:error, text} = bash("touch #{ran}", dir, %{"timeout" => timeout})
        assert text =~ "timeout", inspect(timeout)
      end

      refute File.exists?(ran)

      for timeout <- [600, nil] do
        assert bash("echo hi", dir, %{"timeout" => timeout}) == {:ok, "hi\n"}
      end

      # Under load 1 s may time out, so check only that 1 passes bound validation.
      refute bash("echo hi", dir, %{"timeout" => 1}) ==
               {:error, "timeout must be an integer from 1 to 600 (seconds)"}
    end

    @tag :slow
    test "at the limit releases with TERM grace hard-kills ignored TERM and works through hands",
         %{tmp_dir: dir, run: run} do
      for {name, command, expected} <- [
            {"trapped", "trap 'echo stopped' TERM; echo $$ > pid; echo partial; sleep 60 & wait",
             "partial\nstopped\n\n" <> @timed_out},
            {"ignored", "trap '' TERM; echo $$ > pid; echo partial; sleep 60",
             "partial\n\n" <> @timed_out}
          ] do
        sub = subdir(dir, name)
        assert run_limited(command, sub) == {:error, expected}, name
        refute os_alive?(wait_for_pid(Path.join(sub, "pid")))
      end

      result = run.(%{"command" => "echo partial; sleep 60", "timeout" => 1})
      assert result.is_error

      assert Message.text(result) ==
               "partial\n\nTimed out after 1 s: the command group was released."
    end

    @tag :slow
    test "deadline wins over queued output and a stalled release", %{tmp_dir: dir} do
      queued = subdir(dir, "queued")
      wait_cmd = "echo $$ > pid; until [ -e go ]; do sleep 0.01; done; echo done"
      caller = spawn_limited(wait_cmd, queued)
      pid = wait_for_pid(Path.join(queued, "pid"))
      true = :erlang.suspend_process(caller)
      # The deadline was armed before the pid file, so sleeping past the limit expires it.
      Process.sleep(:timer.seconds(@load_start_s) + 1)
      File.write!(Path.join(queued, "go"), "")
      assert gone_within?(pid)
      true = :erlang.resume_process(caller)
      assert_receive {:error, "done\n\n" <> @timed_out}

      stalled = subdir(dir, "stalled")
      caller = spawn_limited("trap '' TERM; echo $$ > pid; echo partial; sleep 60", stalled)
      pid = wait_for_pid(Path.join(stalled, "pid"))
      # Suspending the release Task simulates a stalled kill(1); port close lets watchdog reap.
      true = :erlang.suspend_process(release_task(caller))
      assert_receive {:error, "partial\n\n" <> @timed_out}
      assert gone_within?(pid)
    end
  end

  describe "workdir (#576)" do
    test "resolves valid workdirs and rejects invalid ones without running",
         %{tmp_dir: dir, run: run} do
      for name <- ["sub", "a", "b", "other"], do: subdir(dir, name)
      other = Path.join(dir, "other")

      result = run.(%{"command" => "pwd", "workdir" => "sub"})
      refute result.is_error
      assert Message.text(result) == Path.join(dir, "sub") <> "\n"

      for {workdir, cwd, expected} <- [
            {"a/../b", dir, Path.join(dir, "b")},
            {"a/..", dir, dir},
            {Path.join(dir, "a/../b"), dir, Path.join(dir, "b")},
            {"~", dir, Path.expand("~")},
            {"", dir, dir},
            {other, "/", other},
            {nil, dir, dir}
          ] do
        assert bash("pwd", cwd, %{"workdir" => workdir}) == {:ok, expected <> "\n"},
               inspect(workdir)
      end

      ran = Path.join(dir, "ran")
      File.write!(Path.join(dir, "file"), "")

      for workdir <- ["missing", "file", Path.join(dir, "missing")] do
        assert {:error, "the command did not start: " <> reason} =
                 bash("touch #{ran}", dir, %{"workdir" => workdir})

        assert reason =~ Path.expand(workdir, dir)
      end

      for workdir <- [1, true, ["sub"], %{}] do
        assert bash("touch #{ran}", dir, %{"workdir" => workdir}) ==
                 {:error, "workdir must be a string"},
               inspect(workdir)
      end

      assert bash("touch #{ran}", dir, %{"workdir" => "sub" <> <<0>>}) ==
               {:error, "workdir must be a string with no NUL byte"}

      refute File.exists?(ran)
    end

    test "workdir outside session cwd cannot widen writes or unmask host /tmp or /run/user",
         %{tmp_dir: dir} do
      if Helyx.Sandbox.available?() do
        session_cwd = Path.join(dir, "session")
        inside_sub = subdir(session_cwd, "sub")
        outside = subdir(dir, "outside")

        # Legitimate workdir inside session_cwd can still write inside session_cwd.
        assert bash("touch ok", session_cwd, %{"workdir" => "sub"}) == {:ok, "(no output)"}
        assert File.exists?(Path.join(inside_sub, "ok"))

        # Model-supplied workdir outside session_cwd stays read-only.
        assert {:ok, out} = bash("touch pwned", session_cwd, %{"workdir" => outside})
        assert out =~ "Exit code:"
        refute File.exists?(Path.join(outside, "pwned"))

        if :os.type() == {:unix, :linux} do
          host_tmp = Path.join("/tmp", "helyx-workdir-tmp-#{System.unique_integer([:positive])}")
          File.write!(host_tmp, "HOST-SECRET\n")
          on_exit(fn -> File.rm(host_tmp) end)

          assert {:ok, tmp_out} = bash("cat '#{host_tmp}'", session_cwd, %{"workdir" => "/tmp"})
          assert tmp_out =~ "Exit code:"
          refute tmp_out =~ "HOST-SECRET"
        end

        if :os.type() == {:unix, :linux} and File.dir?("/run/user") do
          assert bash("ls -A /run/user", session_cwd, %{"workdir" => "/run/user"}) ==
                   {:ok, "(no output)"}
        end
      end
    end
  end

  describe "background (#577)" do
    defp background(core, dir, command, opts \\ %{}) do
      call = bash_call(Map.merge(opts, %{"command" => command, "background" => true}))
      model = "bg_#{System.unique_integer([:positive])}"
      :ok = Fake.script(core, model, [[call], ["Started."], ["Ended."]])
      {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
      {:ok, _, _} = Session.subscribe(session)
      :ok = Session.prompt(session, "go")

      assert_receive {:helyx_event, %Event{type: :tool_execution_end, data: %{message: answer}}},
                     Events.wait_ms()

      refute answer.is_error
      text = Message.text(answer)

      [_, group, path] =
        Regex.run(~r/status="started">\nProcess group: (\d+)\nOutput file: (\S+)\n/, text)

      %{text: text, group: group, path: path, session: session}
    end

    defp end_message do
      receive do
        {:helyx_event, %Event{type: :message_end, data: %{message: %{role: :user} = message}}} ->
          case Message.text(message) do
            "<background" <> _rest = text -> text
            _other -> end_message()
          end
      after
        Events.wait_ms() -> flunk("no background end")
      end
    end

    test "validates background flag timeout range 1..86400 and hands requirement",
         %{tmp_dir: dir} do
      ran = Path.join(dir, "ran")

      for value <- ["true", 1, %{}] do
        assert bash("touch '#{ran}'", dir, %{"background" => value}) ==
                 {:error, "background must be true or false"}
      end

      assert bash("touch '#{ran}'", dir, %{"background" => false}) == {:ok, "(no output)"}
      assert File.exists?(ran)

      # Outside hands `Helyx.Tool.background/0` exits after timeout bounds pass.
      Process.delete(:helyx_hands)
      ran2 = Path.join(dir, "ran2")
      run_bg = &bash("touch '#{ran2}'", dir, %{"background" => true, "timeout" => &1})

      for timeout <- [0, 86_401, 5.0, "5"] do
        assert {:error, text} = run_bg.(timeout)
        assert text =~ "timeout must be an integer"
      end

      for timeout <- [1, 600, 601, 86_399, 86_400, nil],
          do: assert({:noproc, _} = catch_exit(run_bg.(timeout)))

      refute File.exists?(ran2)
    end

    test "caps background output file at 64 MiB and reports write errors", %{tmp_dir: dir} do
      max = 64 * 1_048_576
      cap_path = Path.join(dir, "cap")
      {:ok, file} = File.open(cap_path, [:write, :raw, :binary])

      out =
        %Out{file: file, written: max - 3}
        |> Bash.add("ab")
        |> tap(fn o -> assert o.written == max - 1 end)
        |> Bash.add("cd")
        |> tap(fn o -> assert o.written == max + 1 end)
        |> Bash.add("ef")

      assert out.written == max + 3
      :ok = File.close(file)
      assert File.read!(cap_path) == "abc" and out.tail == "abcdef"

      assert Bash.render(out) =~
               "[the command wrote #{max + 3} bytes; the output file holds the first #{max}]\n"

      refute Bash.render(%{out | written: max}) =~ "the output file holds"

      ro_path = Path.join(dir, "ro")
      File.write!(ro_path, "")
      {:ok, ro} = File.open(ro_path, [:read, :raw, :binary])
      errored = Bash.add(%Out{file: ro}, "ab")
      assert errored.file == nil and errored.tail == "ab"
      assert Bash.render(errored) =~ "[the output file could not be written: "
      :ok = File.close(ro)
    end

    test "starts writes output delivers end on completion or kill and caps command line",
         %{core: core, tmp_dir: dir} do
      cmd = "echo out; echo err >&2; exit 3\necho never"
      %{text: text, group: group, path: path, session: s1} = background(core, dir, cmd)
      assert text =~ "Stop it with `kill -TERM -- -#{group}`."
      assert Path.dirname(path) =~ "helyx-"
      [_, id] = Regex.run(~r/\A<background id="(\S+)"/, text)

      assert end_message() ==
               ~s(<background id="#{id}" status="done">\n) <>
                 "Command: echo out; echo err >&2; exit 3\n" <>
                 "out\nerr\n\nExit code: 3\n</background>"

      # Read the output file before stopping the session deletes its temp dir.
      assert File.read!(path) == "out\nerr\n"
      stop_session(s1)

      %{group: group, session: s2} = background(core, dir, "sleep 60")
      {_, 0} = System.cmd("kill", ["-TERM", "--", "-" <> group])
      assert end_message() =~ "status=\"done\">\nCommand: sleep 60\n(no output)\nExit code: 143\n"
      stop_session(s2)

      # One under, at, and one over 200 bytes; a split 2-byte UTF-8 char is dropped.
      for {line_cmd, kept} <- [
            {"true " <> String.duplicate("x", 194), 199},
            {"true " <> String.duplicate("x", 195), 200},
            {"true " <> String.duplicate("x", 196), 200},
            {"true " <> String.duplicate("x", 194) <> "\u00E9", 199}
          ] do
        %{session: session} = background(core, dir, line_cmd <> "\necho second")
        [_, line] = Regex.run(~r/\nCommand: (.*)\n/, end_message())
        assert byte_size(line) == kept
        assert String.starts_with?(line_cmd, line)
        stop_session(session)
      end
    end

    test "subsequent bash call in the same session reads background output read-only",
         %{core: core, tmp_dir: dir} do
      %{path: path, session: session} = background(core, dir, "printf 'from-bg\\n'; sleep 30")

      # Wait for the start turn to end before prompting again.
      Events.collect_until(:turn_end)
      Events.wait_until(fn -> File.read(path) == {:ok, "from-bg\n"} end)

      model = "bg_read_#{System.unique_integer([:positive])}"
      call = bash_call(%{"command" => "cat '#{path}'"}, "c2")
      :ok = Fake.script(core, model, [[call], ["Read it."]])
      :ok = Session.set_model(session, "fake/#{model}")
      :ok = Session.prompt(session, "read output")

      [%{message: %{tool_call_id: "c2"} = answer}] =
        Events.of_type(Events.collect_until(:turn_end), :tool_execution_end)

      refute answer.is_error
      assert Message.text(answer) == "from-bg\n"
      stop_session(session)
    end

    @tag :slow
    test "at its timeout a background run is released and its end is an error",
         %{core: core, tmp_dir: dir} do
      %{group: group} = background(core, dir, "sleep 60", %{"timeout" => 1})

      assert end_message() =~
               "status=\"error\">\nCommand: sleep 60\n(no output)\n" <>
                 "Timed out after 1 s: the command group was released.\n</background>"

      assert group_gone_within?(group)
    end

    # ADR 0014 invariant 4: session stop and turn revoke both end live OS processes.
    test "session stop and turn revoke end live background processes",
         %{core: core, tmp_dir: dir} do
      stop_dir = subdir(dir, "stop")
      %{session: session} = background(core, stop_dir, "echo $$ > pid; sleep 300")
      pid = wait_for_pid(Path.join(stop_dir, "pid"))
      stop_session(session)
      assert gone_within?(pid)

      revoke_dir = subdir(dir, "revoke")
      {:ok, tools} = Helyx.Tool.specs(core)

      {:ok, hands} =
        Helyx.Session.Hands.start_link(
          core: core,
          cwd: revoke_dir,
          background_dir: Path.join(revoke_dir, "background"),
          session: Helyx.Test.FakeSession.start(),
          tools: Map.new(tools, fn {tool, spec} -> {spec.name, tool} end)
        )

      call = bash_call(%{"command" => "echo $$ > pid; sleep 300", "background" => true})
      :ok = Helyx.Session.Hands.run(hands, "t1", call, %{})
      assert_receive {:tool_result, "t1", "c", {:started, {:ok, start}, _}}, Events.wait_ms()
      [_, id] = Regex.run(~r/\A<background id="(\S+)"/, start)
      pid = wait_for_pid(Path.join(revoke_dir, "pid"))

      request = Helyx.Session.Hands.request_revoke(hands, "t1")
      assert {:reply, {:revoked, [^id], nil}} = :gen_server.receive_response(request, :infinity)
      assert gone_within?(pid)
      refute_received {:background_end, _}
    end
  end
end

defmodule Helyx.Tool.Bash.EnvTest do
  # Mutates VM environment variables to verify secret stripping.
  use ExUnit.Case, async: false

  alias Helyx.Tool.Bash

  @moduletag :tmp_dir

  @secrets ~w(
    OPENAI_API_KEY AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
    HELYX_SERVER_TOKEN HELYX_CUSTOM_SECRET MY_SERVICE_SECRET_KEY
  )
  @sockets [
    {"DBUS_SESSION_BUS_ADDRESS", "unix:path=/run/user/1000/bus"},
    {"SSH_AUTH_SOCK", "/tmp/ssh-agent.sock"}
  ]
  @benign [{"HELYX_TEST_BENIGN", "keep-me"}]

  setup do
    Helyx.Test.Hands.fake()
    prev = Application.fetch_env(:helyx_plugins, :bash_sandbox)
    on_exit(fn -> restore_sandbox(prev) end)
    for name <- @secrets, do: put_env(name, "secret-#{name}")
    for {k, v} <- @sockets ++ @benign, do: put_env(k, v)
    :ok
  end

  defp restore_sandbox({:ok, val}), do: Application.put_env(:helyx_plugins, :bash_sandbox, val)
  defp restore_sandbox(:error), do: Application.delete_env(:helyx_plugins, :bash_sandbox)

  defp put_env(name, value) do
    old = System.get_env(name)
    System.put_env(name, value)
    on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
  end

  defp probe_env(dir, mode) do
    Application.put_env(:helyx_plugins, :bash_sandbox, mode)
    names = @secrets ++ for({name, _} <- @sockets ++ @benign, do: name)
    vars = Enum.map_join(names, " ", &~s("${#{&1}:-unset}"))
    assert {:ok, out} = Bash.run(%{"command" => ~s(printf '%s\n' #{vars} "${PATH:+yes}")}, dir)
    lines = out |> String.trim_trailing("\n") |> String.split("\n")
    assert length(lines) == length(names) + 1
    Map.new(Enum.zip(names ++ ["PATH_SET"], lines))
  end

  test "strips secrets always and session sockets only when sandboxed", %{tmp_dir: dir} do
    base =
      @secrets
      |> Map.new(&{&1, "unset"})
      |> Map.merge(Map.new(@benign))
      |> Map.put("PATH_SET", "yes")

    assert probe_env(dir, :off) == Map.merge(base, Map.new(@sockets))

    if Helyx.Sandbox.available?() do
      unset_sockets = Map.new(@sockets, fn {k, _} -> {k, "unset"} end)
      assert probe_env(dir, :auto) == Map.merge(base, unset_sockets)
    end
  end
end
