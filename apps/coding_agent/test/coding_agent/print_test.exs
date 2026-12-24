defmodule CodingAgent.PrintTest do
  # Not async: print mode swaps the handler of the VM's signal server, and
  # the CLI runs a server in this VM.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Helyx.Test.Events, only: [wait_until: 1]

  alias CodingAgent.{Attach, CLI, Print}
  alias Helyx.Client.Wire.Connection

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {:ok, log} = :logger.get_handler_config(:default)
    # Keep host skills out of stderr.
    Application.put_env(:coding_agent, :home, dir)
    sessions = Path.join(dir, "sessions")
    Application.put_env(:coding_agent, :sessions_dir, sessions)

    on_exit(fn ->
      Application.delete_env(:coding_agent, :home)
      Application.delete_env(:coding_agent, :sessions_dir)

      if server = Process.whereis(CodingAgent.Serve),
        do: Task.Supervisor.terminate_child(CodingAgent.Servers, server)

      reset_signal_server()
      :ok = :os.set_signal(:sighup, :default)
      _ = :logger.remove_handler(:default)
      :ok = :logger.add_handler(:default, :logger_std_h, log)
    end)

    %{sessions: sessions}
  end

  defmodule Stop do
    @moduledoc false
    use Helyx.Provider.Loop

    @impl true
    def id, do: "stop"

    @impl true
    def stream("burst." <> gate, _context, opts),
      do:
        {:ok,
         Stream.concat(
           Helyx.Test.Gate.stream([:gate], gate),
           Helyx.Test.Burst.stream(20_000, opts)
         )}

    def stream("waves." <> gate, _context, opts) do
      first = 10_000 |> Helyx.Test.Burst.stream(opts) |> Stream.take(10_000)

      {:ok,
       Stream.concat([
         first,
         Helyx.Test.Gate.stream([:gate], gate),
         Helyx.Test.Burst.stream(10_000, opts)
       ])}
    end

    def stream(reason, _context, _opts) do
      stop = String.to_existing_atom(reason)
      {:ok, [{:text_delta, "cut"}, {:done, %{stop_reason: stop, usage: nil}}]}
    end
  end

  defmodule Device do
    @moduledoc false
    # Group leader standing in for OTP 28 `user` device: `stdin: true` for a
    # TTY (must not be read), latin1 raw-byte reads for piped input.
    def start(stdin?, input) do
      state = %{stdin: stdin?, input: input, encoding: :unicode, out: []}
      spawn_link(fn -> loop(state) end)
    end

    def output(device) do
      send(device, {:output, self()})
      receive do: ({:output, ^device, out} -> out)
    end

    defp loop(state) do
      receive do
        {:io_request, from, reply_as, request} ->
          {reply, state} = request(request, state)
          send(from, {:io_reply, reply_as, reply})
          loop(state)

        {:output, pid} ->
          send(pid, {:output, self(), IO.iodata_to_binary(Enum.reverse(state.out))})
          loop(state)
      end
    end

    defp request(:getopts, state),
      do: {[binary: true, encoding: state.encoding, stdin: state.stdin], state}

    defp request({:setopts, [encoding: encoding]}, state),
      do: {:ok, %{state | encoding: encoding}}

    defp request({:put_chars, :unicode, chars}, state),
      do: {:ok, %{state | out: [IO.chardata_to_string(chars) | state.out]}}

    defp request({:get_chars, _encoding, _prompt, _count}, %{input: nil} = state),
      do: {{:error, :read_from_tty}, state}

    defp request({:get_chars, _encoding, _prompt, _count}, %{encoding: :unicode} = state),
      do: {{:error, :read_in_unicode_mode}, state}

    defp request({:get_chars, _encoding, _prompt, _count}, %{input: ""} = state),
      do: {:eof, state}

    defp request({:get_chars, encoding, _prompt, count}, %{input: input} = state) do
      {bytes, rest} = :erlang.split_binary(input, min(count, byte_size(input)))

      reply =
        if encoding == :latin1, do: bytes, else: :unicode.characters_to_binary(bytes, :latin1)

      {reply, %{state | input: rest}}
    end
  end

  @max Print.max_stdin_bytes()
  @load_ms 5_000
  @held_line "\nhelyx: background runs whose end did not reach the agent: 1\n"

  defp io(input, fun) do
    device = if input == :tty, do: Device.start(true, nil), else: Device.start(false, input)
    old = Process.group_leader()

    stderr =
      capture_io(:stderr, fn ->
        Process.group_leader(self(), device)

        try do
          send(self(), {:result, fun.()})
        after
          Process.group_leader(self(), old)
        end
      end)

    assert_received {:result, result}
    {result, Device.output(device), stderr}
  end

  defp server(dir) do
    core = :"print_core_#{System.unique_integer([:positive])}"
    plugins = [Stop, Helyx.Test.Gated.Loop, Helyx.Test.Gate | CodingAgent.plugins()]
    start_supervised!({Helyx.Core, name: core, plugins: plugins, sessions_dir: dir})
    transport = start_supervised!({Helyx.Transport.WebSocket, core: core, port: 0})
    %{core: core, port: Helyx.Transport.WebSocket.port(transport)}
  end

  defp print_run(server, opts, test \\ self()) do
    Print.main(
      fn ->
        {:ok, socket, ws} =
          Helyx.Client.Wire.connect(
            {127, 0, 0, 1},
            server.port,
            fn -> "token" end,
            Helyx.Test.Events.wait_ms()
          )

        CodingAgent.print(socket, ws, opts)
      end,
      halt(test)
    )
  end

  defp signal_handlers, do: :gen_event.which_handlers(:erl_signal_server)

  defp reset_signal_server do
    for _ <- Enum.filter(signal_handlers(), &(&1 == Print.Signal)),
        do: :gen_event.delete_handler(:erl_signal_server, Print.Signal, [])

    for _ <- Enum.filter(signal_handlers(), &(&1 == :erl_signal_handler)),
        do: :gen_event.delete_handler(:erl_signal_server, :erl_signal_handler, [])

    :ok = :gen_event.add_handler(:erl_signal_server, :erl_signal_handler, [])
  end

  defp halt(test) do
    fn code ->
      send(test, {:halt, code})
      code
    end
  end

  defp end_wait(task) do
    await_sleep(task)
    Task.shutdown(task, :brutal_kill)
  end

  defp await_sleep(task) do
    wait_until(fn ->
      Process.info(task.pid, :current_function) == {:current_function, {Process, :sleep, 1}}
    end)
  end

  defp run_process(task) do
    wait_until(fn -> find_run_process(task) != nil end)
    find_run_process(task)
  end

  defp find_run_process(task) do
    with {:monitors, [process: run]} <- Process.info(task.pid, :monitors),
         {:monitors, monitors} <- Process.info(run, :monitors),
         {:process, conn} <- Enum.find(monitors, &connection_monitor?/1) do
      {run, conn}
    else
      _ -> nil
    end
  end

  defp connection_monitor?({:process, pid}) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} ->
        match?({Helyx.Client.Wire.Connection, :init, _}, Keyword.get(dict, :"$initial_call"))

      _ ->
        false
    end
  end

  defp connection_monitor?(_other), do: false

  defp subscription(conn) do
    conn |> :sys.get_state() |> Map.fetch!(:subs) |> Map.fetch!(:subs) |> Map.keys() |> hd()
  end

  describe "the CLI and prompt/1" do
    test "-p prints answer/session, lists it, pipes stdin, and continues with --session/--resume",
         %{tmp_dir: dir, sessions: s} do
      assert {0, "-x say this\n", "helyx: session " <> line} =
               io("", fn ->
                 CLI.main(["-p", "-x say this", "--model", "fake/echo", dir], halt(self()))
               end)

      assert_received {:halt, 0}
      assert Print.Signal in signal_handlers()
      assert Process.whereis(Helyx.Core) == nil and Process.whereis(CodingAgent.Serve) == nil

      id = String.trim_trailing(line, "\n")

      assert [listed] =
               capture_io(fn -> CLI.main(["--list", dir]) end) |> String.split("\n", trim: true)

      assert listed =~ ~r/^#{id}  .*  fake\/echo  -x say this$/

      # --session continues in the header's folder; --resume appends piped stdin block.
      assert {0, "two\n", stderr} =
               io("", fn -> CLI.main(["-p", "two", "--session", id], halt(self())) end)

      assert_received {:halt, 0}
      assert stderr == "helyx: session #{id}\n"

      three = "three\n\n<stdin>\nline one\nline two\n</stdin>"

      assert {0, ^three <> "\n", ^stderr} =
               io("line one\nline two", fn ->
                 CLI.main(["--print", "three", "--resume", dir], halt(self()))
               end)

      assert_received {:halt, 0}
      assert {:ok, resumed} = Helyx.Test.SessionFile.resume(s, dir, id: id)

      assert Enum.map(resumed.messages, &{&1.role, Helyx.Message.text(&1)}) ==
               for(
                 text <- ["-x say this", "two", three],
                 role <- [:user, :assistant],
                 do: {role, text}
               )

      assert Process.whereis(Helyx.Core) == nil
    end

    test "stops sessions it opened, leaves pre-existing live sessions open, and cleans up missing-cwd resume",
         %{tmp_dir: dir, sessions: sessions} do
      assert :ok =
               Attach.serve(sessions, "fake/echo", fn _found ->
                 # A session opened by print mode is stopped after the run.
                 assert {0, "x say this\n", "helyx: session " <> _} =
                          io("", fn ->
                            CLI.main(
                              ["-p", "x say this", "--model", "fake/echo", dir],
                              halt(self())
                            )
                          end)

                 assert_received {:halt, 0}
                 assert Helyx.Sessions.list_live(Helyx.Core) == []

                 # A session already open for another client stays live.
                 {:ok, socket, ws} = Attach.connect(sessions)
                 {:ok, conn, ref} = Connection.open(socket, ws)
                 assert {:ok, id} = Connection.start(conn, cwd: dir, model: "fake/echo")
                 assert {:ok, _snapshot, _sub} = Connection.subscribe(conn, id)

                 assert {0, "two\n", "helyx: session " <> line} =
                          io("", fn -> CLI.main(["-p", "two", "--session", id], halt(self())) end)

                 assert_received {:halt, 0}
                 assert String.trim_trailing(line, "\n") == id
                 assert {:ok, [%{id: ^id, status: :idle}]} = Connection.list_live(conn)

                 Process.exit(conn, :kill)
                 Process.demonitor(ref, [:flush])
                 :ok
               end)

      # Resuming a session whose folder was removed leaves no live session.
      srv = server(sessions)
      work = Path.join(dir, "gone")
      File.mkdir_p!(work)

      assert {0, _, "helyx: session " <> line} =
               io("", fn -> print_run(srv, prompt: "one", cwd: work, model: "fake/echo") end)

      assert_received {:halt, 0}
      id = String.trim_trailing(line, "\n")
      File.rm_rf!(work)

      assert {1, "", stderr} = io("", fn -> print_run(srv, prompt: "two", resume: id) end)
      assert_received {:halt, 1}
      assert stderr =~ "gone" and Helyx.Sessions.list_live(srv.core) == []
    end

    test "rejects oversized stdin before start, invalid CLI flags, bad model/resume, and failed turns",
         %{tmp_dir: dir, sessions: s} do
      # Oversized stdin fails before anything starts.
      over_line = "helyx: the piped input is over the #{@max}-byte limit\n"

      assert {1, "", ^over_line} =
               io(String.duplicate("a", @max + 1), fn ->
                 CLI.main(["-p", "x", dir], halt(self()))
               end)

      assert_received {:halt, 1}
      refute File.exists?(s)
      assert Process.whereis(Helyx.Core) == nil

      # Invalid flag combinations.
      for {argv, text} <- [
            {["-p", "x", "--list"], "--print does not combine with --list"},
            {["-p", "x", "--resume", "--model", "fake/echo"],
             "--model does not combine with --resume; a resumed session keeps its saved model"},
            {["-p", "x", "--session", "abc", "--model", "fake/echo"],
             "--model does not combine with --session"},
            {["-p", "x", "--session", "abc", "/tmp"],
             "a directory argument does not combine with --session"},
            {["-p", "x", "--session", "abc", "--resume"],
             "--resume does not combine with --session"}
          ] do
        assert {1, "", "helyx: " <> line} = io("", fn -> CLI.main(argv) end)
        assert line =~ text
      end

      assert {1, "", missing_opt} = io("", fn -> CLI.main(["-p"]) end)
      assert missing_opt =~ ~s("-p"; the options)

      # Refused model ref and missing --session / --resume.
      bad_model =
        "helyx: could not start the agent: the model ref is not valid; use provider/model\n"

      assert {1, "", ^bad_model} =
               io("", fn -> CLI.main(["-p", "x", "--model", "not-a-ref", dir], halt(self())) end)

      assert_received {:halt, 1}

      missing = Helyx.Session.Id.new()

      for {argv, line} <- [
            {["--session", missing], ~s(helyx: no session "#{missing}"\n)},
            {["--resume", dir],
             "helyx: could not start the agent: no saved session for this directory; " <>
               "start one without --resume\n"}
          ] do
        assert {1, "", ^line} = io("", fn -> CLI.main(["-p", "x" | argv], halt(self())) end)
        assert_received {:halt, 1}
      end

      # Failed turn prints nothing on stdout and returns 1.
      assert {1, "", failed_stderr} =
               io("", fn ->
                 CLI.main(["-p", "x", "--model", "fake/unscripted", dir], halt(self()))
               end)

      assert_received {:halt, 1}
      assert failed_stderr =~ ~s(\nhelyx: the turn failed: {:no_script, "unscripted"}\n)
    end

    test "with no perl on PATH a server starts for no command, and one line names perl",
         %{tmp_dir: dir, sessions: s} do
      path = System.get_env("PATH")
      empty = Path.join(dir, "no-perl")
      File.mkdir_p!(empty)
      on_exit(fn -> System.put_env("PATH", path) end)
      System.put_env("PATH", empty)

      tool =
        "helyx: could not start the agent: the bash tool is not available: " <>
          "perl not found: the bash tool needs perl to watch its commands\n"

      assert {1, "", ^tool} =
               io("", fn -> CLI.main(["-p", "x", "--model", "fake/echo", dir], halt(self())) end)

      refute File.exists?(s)

      File.mkdir_p!(s)
      File.chmod!(s, 0o700)

      lock =
        "helyx: could not test the lock of the data folder: perl is not on the PATH; " <>
          "Helyx needs it for its file locks\n"

      for argv <- [["-p", "x", "--model", "fake/echo", dir], ["--list", dir]] do
        assert {1, "", ^lock} = io("", fn -> CLI.main(argv, halt(self())) end)
      end

      assert Process.whereis(Helyx.Core) == nil and Process.whereis(CodingAgent.Serve) == nil
    end

    test "prompt/1 skips TTY stdin, ignores empty stdin, and enforces UTF-8 byte limit" do
      assert io(:tty, fn -> Print.prompt("q") end) == {{:ok, "q"}, "", ""}
      assert {{:ok, "q"}, "", ""} = io("", fn -> Print.prompt("q") end)

      at = String.duplicate("é", div(@max, 2))
      assert {{:ok, prompt}, _, _} = io(at, fn -> Print.prompt("q") end)
      assert prompt == "q\n\n<stdin>\n" <> at <> "\n</stdin>"
      assert {{:ok, _}, _, _} = io(String.duplicate("a", @max - 1), fn -> Print.prompt("q") end)

      over = "the piped input is over the #{@max}-byte limit"

      for input <- [String.duplicate("a", @max + 1), at <> "a", "a" <> at] do
        assert {{:error, ^over}, _, _} = io(input, fn -> Print.prompt("q") end)
      end

      assert {{:error, "the piped input is not UTF-8"}, _, _} =
               io(<<"ok", 0xFF>>, fn -> Print.prompt("q") end)
    end
  end

  describe "run/5" do
    test "stop reasons, not-saved notice, main/2 logger/errors/throws/exits, and skill expansion",
         %{tmp_dir: dir} do
      # Start server and trigger the unsaved warning before Print.main redirects
      # :default logger to :standard_error, so no async warning races stderr capture.
      srv = server(dir)

      {:ok, unsaved} =
        Helyx.Session.start(srv.core, model: "fake/echo", sessions_dir: dir, cwd: dir)

      Helyx.Test.UnsavedSession.stop_saving(unsaved)

      # main/2 redirects logger to stderr and formats error/throw/exit with status 1.
      {:ok, before} = :logger.get_handler_config(:default)
      test = self()

      assert {1, "", "helyx: no\n"} =
               io("", fn ->
                 Print.main(
                   fn ->
                     send(test, {:log, :logger.get_handler_config(:default)})
                     {:error, "no"}
                   end,
                   halt(test)
                 )
               end)

      assert_received {:log, {:ok, log}}
      assert log == put_in(before.config.type, :standard_error)
      assert_received {:halt, 1}

      for {fun, line} <- [
            {fn -> throw(:t) end, "helyx: ** (throw) :t\n"},
            {fn -> exit(:x) end, "helyx: ** (exit) :x\n"}
          ] do
        assert {1, "", ^line} = io("", fn -> Print.main(fun, halt(self())) end)
        assert_received {:halt, 1}
      end

      assert {1, "cut\n", max_stderr} =
               io("", fn -> print_run(srv, prompt: "q", cwd: dir, model: "stop/max_tokens") end)

      assert_received {:halt, 1}

      assert max_stderr =~
               ~r/\Ahelyx: session \S+\nhelyx: the answer stopped at the token limit\n\z/

      assert {0, "cut\n", ref_stderr} =
               io("", fn -> print_run(srv, prompt: "q", cwd: dir, model: "stop/refused") end)

      assert_received {:halt, 0}
      assert ref_stderr =~ "helyx: the answer stopped: the provider refused or filtered it\n"

      # #606: not-saved notice on stderr when session stopped saving before mount.
      assert {0, "q\n", ns_stderr} =
               io("", fn -> print_run(srv, prompt: "q", cwd: dir, resume: unsaved.id) end)

      assert_received {:halt, 0}

      assert ns_stderr =~
               ~r/\Ahelyx: session \S+\nhelyx: new messages of this session are not saved\n\z/

      # Skill expansion on server with bad-skill scan notice on stderr.
      File.mkdir_p!(Path.join(dir, ".git"))

      for {name, frontmatter} <- [
            {"probe-skill-471", "name: probe-skill-471\ndescription: Probe.\n"},
            {"probe-bad-471", "name: other\ndescription: Probe.\n"}
          ] do
        File.mkdir_p!(Path.join(dir, ".agents/skills/#{name}"))

        File.write!(
          Path.join(dir, ".agents/skills/#{name}/SKILL.md"),
          "---\n#{frontmatter}---\nDo it.\n"
        )
      end

      {:ok, sk_session} =
        Helyx.Session.start(srv.core, model: "fake/echo", sessions_dir: dir, cwd: dir)

      assert {0, sk_out, sk_stderr} =
               io("", fn ->
                 print_run(srv, prompt: "/probe-skill-471 730", cwd: dir, resume: sk_session.id)
               end)

      assert_received {:halt, 0}
      bad = Path.join(dir, ".agents/skills/probe-bad-471")

      assert sk_stderr =~
               "helyx: skill #{bad} is not loaded: the name other is not the folder name\n"

      folder = Path.join(dir, ".agents/skills/probe-skill-471")

      load =
        ~r/\A<skill name="probe-skill-471">\nFolder: #{Regex.escape(folder)} .*Do it\.\n\n<\/skill>\n\n730/s

      assert sk_out =~ load

      {:ok, snapshot, _ref} = Helyx.Session.subscribe(sk_session)

      assert [%Helyx.Message{role: :user} = user] =
               Enum.filter(snapshot.messages, &(&1.role == :user))

      assert Helyx.Message.text(user) =~ load
    end

    # Flow control: acking every 1,024th seq lets 20,000 deltas pass; suspending acks triggers 4408 close.
    test "acks waves of 10,000 deltas and closes with 4408 when client acks nothing",
         %{tmp_dir: dir} do
      srv = server(dir)
      test = self()
      gate = Helyx.Test.Gate.open()

      {:ok, session} =
        Helyx.Session.start(srv.core, model: "stop/waves." <> gate, sessions_dir: dir, cwd: dir)

      assert {0, out, _stderr} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "q", cwd: dir, resume: session.id], test)
                   end)

                 assert_receive {:waiting, model}
                 await_ack(session)
                 send(model, :go)
                 Task.await(task, :infinity)
               end)

      assert_received {:halt, 0}
      assert out == String.duplicate("x", 20_000) <> "\n"

      assert {1, "", slow_stderr} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "q", cwd: dir, model: "stop/burst." <> gate], test)
                   end)

                 assert_receive {:waiting, model}
                 {run, conn} = run_process(task)
                 true = :erlang.suspend_process(run)
                 send(model, :go)
                 wait_until(fn -> not Process.alive?(conn) end)
                 true = :erlang.resume_process(run)
                 Task.await(task, :infinity)
               end)

      assert_received {:halt, 1}
      assert slow_stderr =~ ~r/\nhelyx: the server closed a slow connection\n\z/
    end

    defp await_ack(session) do
      pid = Helyx.Session.pid(session)
      wait_until(fn -> elem(Process.info(pid, :message_queue_len), 1) == 0 end)
      last = :sys.get_state(pid).ring.seq
      target = last - rem(last, 1_024)
      wait_until(fn -> acked(pid) >= target end)
    end

    defp acked(pid) do
      pid
      |> :sys.get_state()
      |> Map.fetch!(:subscribers)
      |> Map.values()
      |> Enum.map(fn {_monitor, _ref, acked, _answers?, _attends?} -> acked end)
      |> Enum.max(fn -> 0 end)
    end

    test "aborted turn, stopped session mid-turn, and oversized notice capping", %{tmp_dir: dir} do
      srv = server(dir)
      test = self()
      gate = Helyx.Test.Gate.open()

      # 1. Abort during turn -> status 1, empty stdout.
      {:ok, s1} =
        Helyx.Session.start(srv.core, model: "gated/" <> gate, sessions_dir: dir, cwd: dir)

      assert {1, "", abort_stderr} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "fail", cwd: dir, resume: s1.id], test)
                   end)

                 assert_receive {:waiting, _}
                 :ok = Helyx.Session.abort(s1)
                 Task.await(task, :infinity)
               end)

      assert_received {:halt, 1}
      assert abort_stderr =~ ~r/\nhelyx: the turn was aborted\n\z/

      # 2. Session stopped mid-turn -> status 1.
      {:ok, s2} =
        Helyx.Session.start(srv.core, model: "gated/" <> gate, sessions_dir: dir, cwd: dir)

      assert {1, "", stop_stderr} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "fail", cwd: dir, resume: s2.id], test)
                   end)

                 assert_receive {:waiting, _}
                 GenServer.stop(Helyx.Session.pid(s2))
                 Task.await(task, :infinity)
               end)

      assert_received {:halt, 1}
      assert stop_stderr =~ ~r/\nhelyx: the session stopped\n\z/

      # 3. Oversized notice -> single stderr line <= 4000 bytes.
      {:ok, s3} =
        Helyx.Session.start(srv.core, model: "gated/" <> gate, sessions_dir: dir, cwd: dir)

      notice = %Helyx.Event{
        type: :notice,
        session_id: s3.id,
        instance_id: nil,
        turn_id: nil,
        seq: 0,
        data: %{text: String.duplicate("n", 10_000) <> "\nnext"}
      }

      assert {1, "", notice_stderr} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "fail", cwd: dir, resume: s3.id], test)
                   end)

                 assert_receive {:waiting, gate_pid}
                 {run, conn} = run_process(task)
                 send(run, {:helyx_event, subscription(conn), notice})
                 send(gate_pid, :go)
                 Task.await(task, :infinity)
               end)

      assert_received {:halt, 1}
      lines = String.split(notice_stderr, "\n", trim: true)
      assert ["helyx: " <> line] = Enum.filter(lines, &String.starts_with?(&1, "helyx: nn"))
      assert byte_size(line) <= 4000
      refute "next" in lines
    end

    defp bg_session(srv, dir, model, answers, gate_name, opts \\ []) do
      cwd = Keyword.get(opts, :cwd, dir)
      gate = Path.join(dir, gate_name)
      call = bash_call("c1", gate)
      :ok = Helyx.Provider.Fake.script(srv.core, model, [[call], ["started"] | answers])

      {:ok, session} =
        Helyx.Session.start(srv.core, model: "fake/" <> model, cwd: cwd, sessions_dir: dir)

      {:ok, _, _} = Helyx.Session.subscribe(session)
      %{session: session, gate: gate}
    end

    defp bash_call(id, file) do
      command = "until [ -e '#{file}' ]; do sleep 0.05; done"

      %Helyx.Message.ToolCall{
        id: id,
        name: "bash",
        arguments: %{"command" => command, "background" => true}
      }
    end

    defp turn_end(%{id: id}) do
      assert_receive {:helyx_event, %Helyx.Event{type: :turn_end, session_id: ^id, data: data}}
      data
    end

    defp one_call_session(srv, dir, model, args) do
      call = %Helyx.Message.ToolCall{id: "c1", name: "bash", arguments: args}
      :ok = Helyx.Provider.Fake.script(srv.core, model, [[call], ["answered"]])

      {:ok, session} =
        Helyx.Session.start(srv.core, model: "fake/" <> model, cwd: dir, sessions_dir: dir)

      session
    end

    test "background runs: waits for completion, handles held ends, ignores fake/errored runs, and closes lost runs on resume",
         %{tmp_dir: dir} do
      srv = server(dir)
      test = self()

      # 1. Waits for background run and prints the follow-up turn's answer (#591).
      %{session: s1, gate: g1} = bg_session(srv, dir, "bg1", [["finished"]], "gate1")

      assert {0, "finished\n", stderr1} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "q", cwd: dir, resume: s1.id], test)
                   end)

                 assert turn_end(s1) == %{outcome: :done}
                 File.write!(g1, "")
                 assert turn_end(s1) == %{outcome: :done}
                 Task.await(task, :infinity)
               end)

      assert_received {:halt, 0}
      assert stderr1 =~ ~r/\Ahelyx: session \S+\nhelyx: waiting for background runs: 1\n\z/

      # 2. End held between turns prints last answer + held line and returns 1.
      %{session: s2, gate: g2} = bg_session(srv, dir, "bg2", [], "gate2")

      assert {1, "started\n", stderr2} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "q", cwd: dir, resume: s2.id], test)
                   end)

                 assert turn_end(s2) == %{outcome: :done}
                 :ok = Helyx.Session.abort(s2)
                 File.write!(g2, "")
                 Task.await(task, :infinity)
               end)

      assert_received {:halt, 1}
      assert stderr2 =~ @held_line

      # 3. Normal turn end with a held count arrives without competing background queue_updates.
      gate = Helyx.Test.Gate.open()
      fg_call = %Helyx.Message.ToolCall{id: "c1", name: "gate", arguments: %{"gate" => gate}}
      :ok = Helyx.Provider.Fake.script(srv.core, "bg_held", [[fg_call], ["started"]])

      {:ok, s3} =
        Helyx.Session.start(srv.core, model: "fake/bg_held", cwd: dir, sessions_dir: dir)

      hold = %Helyx.Event{
        type: :queue_update,
        session_id: s3.id,
        instance_id: nil,
        turn_id: nil,
        seq: 0,
        data: %{steers: 0, follow_ups: 0, running: 0, held: 1, waiting: 0}
      }

      assert {1, "started\n", stderr3} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "q", cwd: dir, resume: s3.id], test)
                   end)

                 assert_receive {:waiting, fg_pid}
                 {run, conn} = run_process(task)
                 send(run, {:helyx_event, subscription(conn), hold})
                 send(fg_pid, :go)
                 Task.await(task, :infinity)
               end)

      assert_received {:halt, 1}
      assert stderr3 =~ @held_line

      # 4. Foreground output mimicking start line and errored background call open no run.
      fake_line = ~s(<background id="abcdefghijkl" status="started">\\nfixture\\n)
      s4 = one_call_session(srv, dir, "fg_fake", %{"command" => "printf '#{fake_line}'"})

      s5 =
        one_call_session(srv, dir, "bg_err", %{
          "command" => "true",
          "background" => true,
          "timeout" => 0
        })

      for s <- [s4, s5] do
        assert {0, "answered\n", stderr} =
                 io("", fn -> print_run(srv, prompt: "q", cwd: dir, resume: s.id) end)

        assert_received {:halt, 0}
        assert stderr =~ ~r/\Ahelyx: session \S+\n\z/
      end

      # 5. Resumed session closes lost runs in its prompt turn.
      lost_dir = Path.join(dir, "lost")
      File.mkdir_p!(lost_dir)

      %{session: lost} =
        bg_session(srv, dir, "bg_lost", [["resumed"]], "gate_lost", cwd: lost_dir)

      :ok = Helyx.Session.prompt(lost, "q")
      assert turn_end(lost) == %{outcome: :done}
      Helyx.Test.SessionFile.stop(lost)

      assert {0, "resumed\n", _} =
               io("", fn -> print_run(srv, prompt: "again", cwd: lost_dir, resume: true) end)

      assert_received {:halt, 0}
    end

    test "SIGTERM and SIGHUP halt with 143/129 during turns, idle runs, and background waits",
         %{tmp_dir: dir} do
      srv = server(dir)
      test = self()
      gate = Helyx.Test.Gate.open()

      # 1. SIGTERM during turn ends session, ignores subsequent SIGHUP, halts 143.
      {:ok, s1} =
        Helyx.Session.start(srv.core, model: "gated/" <> gate, sessions_dir: dir, cwd: dir)

      assert {:ok, _, sig_stderr} =
               io("", fn ->
                 task =
                   Task.async(fn ->
                     print_run(srv, [prompt: "fail", cwd: dir, resume: s1.id], test)
                   end)

                 assert_receive {:waiting, _}
                 :gen_event.notify(:erl_signal_server, :sigterm)
                 assert_receive {:halt, 143}
                 await_sleep(task)
                 :gen_event.sync_notify(:erl_signal_server, :sighup)
                 assert Print.Signal in signal_handlers()
                 end_wait(task)
                 :ok
               end)

      assert sig_stderr =~ ~r/\nhelyx: (the turn was aborted|the session stopped)\n/
      refute_received {:halt, _}

      # 2. SIGHUP first sets status 129 even if SIGTERM follows.
      reset_signal_server()

      hup_task =
        Task.async(fn ->
          Print.main(
            fn ->
              :gen_event.sync_notify(:erl_signal_server, :sighup)
              :gen_event.sync_notify(:erl_signal_server, :sigterm)
              0
            end,
            halt(test)
          )
        end)

      assert_receive {:halt, 129}
      end_wait(hup_task)
      refute_received {:halt, _}

      # 3. SIGTERM and SIGHUP during background wait halt with 143 and 129.
      for {signal, status} <- [sigterm: 143, sighup: 129] do
        reset_signal_server()
        %{session: bg, gate: bg_gate} = bg_session(srv, dir, "bg_#{signal}", [], "gate_#{signal}")

        io("", fn ->
          task =
            Task.async(fn -> print_run(srv, [prompt: "q", cwd: dir, resume: bg.id], test) end)

          assert turn_end(bg) == %{outcome: :done}
          {run, _conn} = run_process(task)
          :gen_event.notify(:erl_signal_server, signal)
          assert_receive {:halt, ^status}
          Process.exit(run, :kill)
          end_wait(task)
        end)

        File.write!(bg_gate, "")
        if pid = Helyx.Session.pid(bg), do: GenServer.stop(pid)
        refute_received {:halt, _}
      end
    end

    @tag :slow
    test "the wait for the end of the session is bounded", %{tmp_dir: dir} do
      srv = server(dir)
      gate = Helyx.Test.Gate.open()
      test = self()

      {:ok, session} =
        Helyx.Session.start(srv.core, model: "gated/" <> gate, sessions_dir: dir, cwd: dir)

      io("", fn ->
        task =
          Task.async(fn ->
            print_run(srv, [prompt: "fail", cwd: dir, resume: session.id], test)
          end)

        assert_receive {:waiting, gate_pid}
        pid = Helyx.Session.pid(session)
        :erlang.suspend_process(pid)
        started = System.monotonic_time(:millisecond)
        :gen_event.notify(:erl_signal_server, :sigterm)
        assert_receive {:halt, 143}, Print.abort_ms() + @load_ms
        assert System.monotonic_time(:millisecond) - started >= Print.abort_ms()
        :erlang.resume_process(pid)
        send(gate_pid, :go)
        end_wait(task)
      end)
    end
  end
end
