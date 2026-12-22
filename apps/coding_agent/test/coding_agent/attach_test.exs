defmodule CodingAgent.AttachTest do
  # Not async: the server runs Core under its default name, and a VM runs one server.
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureIO
  import Helyx.Test.Events, only: [wait_until: 1]

  import Helyx.Test.WireClient,
    only: [fake_challenge: 1, fake_server: 1, fake_upgrade: 1, server_frame: 3, client_frame: 1]

  alias CodingAgent.{Attach, CLI, Lock, LogFile, Serve}
  alias Helyx.Test.WireClient
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    sessions = Path.join(dir, "sessions")
    Application.put_env(:coding_agent, :sessions_dir, sessions)

    on_exit(fn ->
      Application.delete_env(:coding_agent, :sessions_dir)

      if server = Process.whereis(Serve),
        do: Task.Supervisor.terminate_child(CodingAgent.Servers, server)
    end)

    %{sessions: sessions, server_file: Path.join(sessions, "server.json")}
  end

  defp data_folder(sessions) do
    File.mkdir_p!(sessions)
    File.chmod!(sessions, 0o700)
  end

  defp write_file(file, port, token \\ "the-token"),
    do: File.write!(file, JSON.encode!(%{address: "127.0.0.1", port: port, token: token}))

  defp fake(frame) do
    fake_server(fn socket ->
      fake_upgrade(socket)
      fake_challenge(socket)
      _hello = client_frame(socket)
      :ok = :gen_tcp.send(socket, server_frame(1, 1, JSON.encode!(frame)))
      Process.sleep(:infinity)
    end)
  end

  defp hold_lock(sessions) do
    {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    lock
  end

  defp helyx(argv) do
    assert {1, stderr} = with_io(:stderr, fn -> CLI.main(argv) end)

    assert [line] =
             stderr
             |> String.split("\n", trim: true)
             |> Enum.reject(&(&1 == "helyx: loading the session..."))

    line <> "\n"
  end

  defp start_serve(file, model \\ "fake/echo") do
    task =
      Task.async(fn ->
        with_io(:stderr, fn -> with_io(fn -> CLI.main(["serve", "--model", model]) end) end)
      end)

    wait_until(fn -> match?({:ok, "{" <> _}, File.read(file)) end)
    task
  end

  defp stop_serve(task) do
    :ok = Task.Supervisor.terminate_child(CodingAgent.Servers, Process.whereis(Serve))
    Task.await(task, 60_000)
  end

  test "attaches to a running server for wire requests/start/resume, enforces single-VM guard, and returns :none after stop",
       %{tmp_dir: dir, sessions: sessions, server_file: file} do
    task = start_serve(file)

    assert {{:ok, socket, _ws}, ""} =
             with_io(:stderr, fn ->
               {:ok, s, ws} = Attach.connect(sessions)

               assert %{"ok" => true, "result" => %{"sessions" => []}} =
                        WireClient.request(s, "1", "sessions.live", %{})

               # Second server in same VM is rejected immediately (and creates target dir with 0700).
               other = Path.join(dir, "other")

               assert Attach.serve(other, "fake/echo", & &1) ==
                        {:error, "could not start a server: a server runs in this VM already"}

               assert (File.stat!(other).mode &&& 0o777) == 0o700
               {:ok, s, ws}
             end)

    # Wire start/resume error paths, path-traversal id check, invalid cwd, and missing session folder.
    missing = Helyx.Session.Id.new()
    assert helyx(["--session", missing]) == ~s(helyx: no session "#{missing}"\n)
    assert helyx(["--session", "../x"]) == ~s(helyx: no session "../x"\n)

    assert helyx([dir, "--model", "nope/m"]) ==
             ~s(helyx: could not start the agent: no provider has the id "nope"\n)

    assert helyx([dir, "--resume"]) ==
             "helyx: could not start the agent: no saved session for this directory; " <>
               "start one without --resume\n"

    gone = Path.join(dir, "gone")
    File.mkdir_p!(gone)

    assert %{"ok" => true, "result" => %{"session" => id}} =
             WireClient.request(socket, "2", "start", %{"cwd" => gone})

    File.rmdir!(gone)

    live = Helyx.Sessions.list_live(Helyx.Core)

    for cwd <- [dir <> <<0xFF>>, dir <> <<0>>] do
      {:ok, s, ws} = Attach.connect(sessions)

      assert CodingAgent.attach(s, ws, resume: false, sessions_dir: sessions, cwd: cwd) ==
               {:error, :invalid_cwd}
    end

    assert Helyx.Sessions.list_live(Helyx.Core) == live

    assert helyx(["--session", id]) ==
             ~s(helyx: not a directory: "#{String.slice(gone, -80, 80)}"\n)

    assert {{0, _out}, _stderr} = stop_serve(task)
    assert Attach.connect(sessions) == :none
  end

  @tag :capture_log
  test "helyx reattaches to the newest session of its folder; --new and --model start one",
       %{tmp_dir: dir, server_file: file} do
    task = start_serve(file, "none/m")

    for {model, age} <- [{"older/m", 60}, {"newest/m", 0}] do
      at = System.os_time(:second) - age

      {:ok, handle} =
        Helyx.Test.SessionFile.create(Helyx.Core, Helyx.Session.Id.new(), dir, model, nil,
          now: at
        )

      Helyx.Test.SessionFile.append_message(handle, Helyx.Message.user("p"), now: at)
    end

    empty = Path.join(dir, "empty")
    File.mkdir_p!(empty)
    {:ok, _} = Helyx.Test.SessionFile.create(Helyx.Core, Helyx.Session.Id.new(), empty, "empty/m")

    no_provider = &"helyx: could not start the agent: no provider has the id \"#{&1}\"\n"

    assert helyx([dir]) ==
             "helyx: could not reattach to the newest session (helyx --new starts one): " <>
               ~s(no provider has the id "newest"\n)

    assert helyx([dir, "--resume"]) == no_provider.("newest")
    assert helyx([dir, "--new"]) == no_provider.("none")
    assert helyx([dir, "--model", "nope/m"]) == no_provider.("nope")
    assert helyx([empty]) == no_provider.("none")

    broken = Path.join(dir, "broken")
    File.mkdir_p!(broken)

    {:ok, handle} =
      Helyx.Test.SessionFile.create(Helyx.Core, Helyx.Session.Id.new(), broken, "x/m")

    Helyx.Test.SessionFile.append_message(handle, Helyx.Message.user("p"))

    assert helyx([broken]) ==
             "helyx: could not reattach to the newest session (helyx --new starts one): " <>
               ~s(no provider has the id "x"\n)

    assert helyx([empty, "--resume"]) ==
             "helyx: could not start the agent: no saved session for this directory; " <>
               "start one without --resume\n"

    assert Helyx.Sessions.list_live(Helyx.Core) == []
    assert {{0, _out}, _stderr} = stop_serve(task)
  end

  defp launcher(dir, serve \\ nil, delay \\ 0) do
    path = Path.join(dir, "launcher")
    slow = if delay > 0, do: "sleep #{delay / 1000}\n", else: ""

    File.write!(path, """
    #!/bin/sh
    #{slow}printf '%s\\n' "$@" > '#{dir}/args'
    echo $$ $(ps -o pgid= -p $$) > '#{dir}/group'
    cat > '#{dir}/stdin'
    echo launcher output
    : > '#{dir}/ready'
    """)

    File.chmod!(path, 0o755)
    if serve, do: spawn_link(fn -> serve_when_ready(dir, serve) end)
    path
  end

  defp serve_when_ready(dir, model) do
    wait_until(fn -> File.exists?(Path.join(dir, "ready")) end)
    with_io(:stderr, fn -> with_io(fn -> CLI.main(["serve", "--model", model]) end) end)
  end

  test "launcher boots detached server with 0700 dir, rotates server.log at cap, and CLI falls back to in-VM server without launcher",
       %{tmp_dir: dir, sessions: sessions, server_file: file} do
    # 1. Start with no data dir: creates 0700 dir, spawns detached launcher, attaches.
    assert {:ok, socket, _ws} = Attach.start(sessions, launcher(dir, "fake/echo"))

    assert %{"ok" => true, "result" => %{"sessions" => []}} =
             WireClient.request(socket, "1", "sessions.live", %{})

    assert File.read!(Path.join(dir, "args")) == "serve\n"
    assert [pid, pid] = dir |> Path.join("group") |> File.read!() |> String.split()
    assert File.read!(Path.join(dir, "stdin")) == ""
    assert (File.stat!(sessions).mode &&& 0o777) == 0o700

    live_log = Path.join(sessions, "server.log")
    wait_until(fn -> File.read(live_log) == {:ok, "launcher output\n"} end)

    :ok = Task.Supervisor.terminate_child(CodingAgent.Servers, Process.whereis(Serve))
    wait_until(fn -> Attach.connect(sessions) == :none end)

    # 2. Existing server.log at cap rotates to server.log.0 on next start.
    cap = LogFile.max_bytes()
    older_log = live_log <> ".0"
    File.write!(live_log, :binary.copy("a", cap))
    File.rm!(Path.join(dir, "ready"))

    System.put_env("HELYX_LAUNCHER", launcher(dir, "none/m"))
    on_exit(fn -> System.delete_env("HELYX_LAUNCHER") end)

    assert helyx([dir]) == ~s(helyx: could not start the agent: no provider has the id "none"\n)
    assert File.read!(Path.join(dir, "args")) == "serve\n"
    assert System.get_env("HELYX_LAUNCHER") == nil

    wait_until(fn ->
      File.exists?(older_log) and File.read(live_log) == {:ok, "launcher output\n"}
    end)

    assert File.stat!(older_log).size == cap and File.stat!(live_log).size <= cap

    # 3. Without HELYX_LAUNCHER, CLI runs an in-VM server, reattaches to newest session, and removes server.json on exit.
    :ok = Task.Supervisor.terminate_child(CodingAgent.Servers, Process.whereis(Serve))
    wait_until(fn -> Attach.connect(sessions) == :none end)
    File.rm!(Path.join(dir, "args"))

    Helyx.Test.SessionFile.with_store(sessions, fn store ->
      {:ok, saved} = Helyx.Test.SessionFile.create(store, Helyx.Session.Id.new(), dir, "older/m")
      Helyx.Test.SessionFile.append_message(saved, Helyx.Message.user("p"))
    end)

    assert helyx([dir]) ==
             "helyx: could not reattach to the newest session (helyx --new starts one): " <>
               ~s(no provider has the id "older"\n)

    assert helyx([dir, "--model", "nope/m"]) ==
             ~s(helyx: could not start the agent: no provider has the id "nope"\n)

    assert Process.whereis(Serve) == nil
    refute File.exists?(file)
    assert Attach.connect(sessions) == :none
    refute File.exists?(Path.join(dir, "args"))
  end

  test "a server of this VM that stops during the wait gives a line", %{sessions: sessions} do
    data_folder(sessions)
    lock = hold_lock(sessions)
    client = Task.async(fn -> Attach.serve(sessions, "fake/echo", & &1) end)
    wait_until(fn -> Process.whereis(Serve) != nil end)
    :erlang.suspend_process(client.pid)
    Lock.release(lock)
    :ok = Task.Supervisor.terminate_child(CodingAgent.Servers, Process.whereis(Serve))
    true = :erlang.resume_process(client.pid)

    assert Task.await(client) == {:error, "could not start a server: the server stopped"}
    assert Attach.connect(sessions) == :none
  end

  test "non-regular server.log fails fast with one clean line even under an invalid locale",
       %{tmp_dir: dir, sessions: sessions} do
    data_folder(sessions)
    log = Path.join(sessions, "server.log")
    {_, 0} = System.cmd("mkfifo", [log])

    locale = System.get_env("LC_ALL")
    System.put_env("LC_ALL", "xx_XX.UTF-8")

    on_exit(fn ->
      if locale, do: System.put_env("LC_ALL", locale), else: System.delete_env("LC_ALL")
    end)

    assert {:error, "could not start a server: " <> reason} =
             Attach.start(sessions, launcher(dir))

    assert reason =~ ~r/\A#{Regex.escape(log)}: [^\n]+\z/
    refute File.exists?(Path.join(dir, "args"))
  end

  test "missing or broken perl on PATH fails tool check and lock test without starting a server",
       %{tmp_dir: dir, sessions: sessions} do
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    on_exit(fn -> System.delete_env("HELYX_LAUNCHER") end)

    l = launcher(dir)
    empty = Path.join(dir, "bin")
    File.mkdir_p!(empty)
    System.put_env("PATH", empty)

    line =
      "helyx: could not start the agent: the bash tool is not available: " <>
        "perl not found: the bash tool needs perl to watch its commands\n"

    assert helyx([dir]) == line
    System.put_env("HELYX_LAUNCHER", l)
    assert helyx([dir]) == line
    refute File.exists?(Path.join(dir, "args"))
    refute File.exists?(sessions)
    assert Process.whereis(Serve) == nil

    # A perl that exits with no answer fails the lock test immediately.
    data_folder(sessions)
    File.write!(Path.join(empty, "perl"), "#!/bin/sh\nexit 0\n")
    File.chmod!(Path.join(empty, "perl"), 0o755)

    assert Attach.connect(sessions) ==
             {:error, "could not test the lock of the data folder: perl ended with no answer: "}
  end

  test "connect handles missing dir, free lock, insecure permissions, protocol mismatch, and contract breaks",
       %{tmp_dir: dir, sessions: sessions, server_file: file} do
    missing = Path.join(dir, "missing")
    assert Attach.connect(missing) == :none
    refute File.exists?(missing)

    data_folder(sessions)
    port = fake(%{type: "welcome", protocol: WebSocket.protocol()})
    write_file(file, port)
    before = File.read!(file)
    assert Attach.connect(sessions) == :none
    assert File.read!(file) == before
    Lock.release(hold_lock(sessions))

    # Group/world-writable data folder refused; 0755 allowed.
    for mode <- [0o720, 0o702] do
      File.chmod!(sessions, mode)

      assert Attach.connect(sessions) ==
               {:error, "other users can write the data folder #{sessions}; run chmod go-w on it"}
    end

    File.chmod!(sessions, 0o755)
    assert Attach.connect(sessions) == :none
    File.chmod!(sessions, 0o700)

    # Protocol mismatch and malformed server_protocol while lock is held.
    lock = hold_lock(sessions)
    ours = WebSocket.protocol()

    write_file(file, fake(%{type: "refused", code: "protocol", server_protocol: ours + 1}))
    assert {:error, line} = Attach.connect(sessions)

    assert line ==
             "the server speaks protocol #{ours + 1}, this client speaks #{ours}; install the same build"

    refute line =~ "the-token"

    write_file(file, fake(%{type: "refused", code: "protocol", server_protocol: ours + 1}))
    assert helyx([]) == "helyx: #{line}\n"

    bad_port = fake(%{type: "refused", code: "protocol", server_protocol: "#{ours + 1}"})
    write_file(file, bad_port)

    assert Attach.connect(sessions) ==
             {:error,
              "could not attach to the server at ws://127.0.0.1:#{bad_port}: the server broke the wire contract"}

    Lock.release(lock)
  end

  test "connect retries across releasing lock, refused port, and missing token; slow open logs loading and handles close",
       %{tmp_dir: dir, sessions: sessions, server_file: file} do
    data_folder(sessions)

    # 1. Lock freed during retry returns :none.
    lock1 = hold_lock(sessions)
    test = self()
    spawn_link(fn -> Process.sleep(300) && send(test, :released) end)
    t1 = Task.async(fn -> Attach.connect(sessions) end)
    assert_receive :released
    Lock.release(lock1)
    assert Task.await(t1, 30_000) == :none

    # 2. Closed port and missing-token file are retried until server becomes ready.
    lock2 = hold_lock(sessions)
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, closed} = :inet.port(listen)
    :gen_tcp.close(listen)
    write_file(file, closed)

    spawn_link(fn ->
      Process.sleep(300)
      File.write!(file, JSON.encode!(%{address: "127.0.0.1", port: closed}))
      Process.sleep(300)
      write_file(file, fake(%{type: "welcome", protocol: WebSocket.protocol()}))
      send(test, :written)
    end)

    assert {:ok, _socket, _ws} = Attach.connect(sessions)
    assert_receive :written
    Lock.release(lock2)

    # 3. Open waiting >500ms writes loading notice and reports :closed on disconnect.
    port =
      fake_server(fn socket ->
        fake_upgrade(socket)
        fake_challenge(socket)
        _hello = client_frame(socket)
        welcome = JSON.encode!(%{type: "welcome", protocol: WebSocket.protocol()})
        :ok = :gen_tcp.send(socket, server_frame(1, 1, welcome))
        %{"op" => "resume"} = client_frame(socket)
        Process.sleep(1_000)
        :gen_tcp.close(socket)
      end)

    {:ok, socket, ws} =
      Helyx.Client.Wire.connect({127, 0, 0, 1}, port, fn -> "t" end, Helyx.Test.Events.wait_ms())

    stderr =
      capture_io(:stderr, fn ->
        result = CodingAgent.attach(socket, ws, resume: true, sessions_dir: dir, cwd: dir)
        send(self(), {:result, result})
      end)

    assert stderr == "helyx: loading the session...\n"
    assert_received {:result, {:error, :closed}}

    assert CodingAgent.error_text(:closed) ==
             "could not start the agent: no connection to the server"
  end

  @tag :slow
  test "a launcher whose boot passes the read wait is still attached to",
       %{tmp_dir: dir, sessions: sessions} do
    path = launcher(dir, "fake/echo", Serve.wait_ms() + 1_000)
    assert {:ok, socket, _ws} = Attach.start(sessions, path)

    assert %{"ok" => true, "result" => %{"sessions" => []}} =
             WireClient.request(socket, "1", "sessions.live", %{})
  end

  @tag :slow
  test "a launcher that starts no server gives one line after the wait",
       %{tmp_dir: dir, sessions: sessions} do
    log = Path.join(sessions, "server.log")

    assert Attach.start(sessions, launcher(dir)) ==
             {:error,
              "could not attach to the server of #{sessions} in #{Attach.start_ms()} ms: " <>
                "the server did not start; see #{log}"}

    assert Attach.start(sessions, Path.join(dir, "missing")) ==
             {:error,
              "could not attach to the server of #{sessions} in #{Attach.start_ms()} ms: " <>
                "the server did not start; see #{log}"}

    assert File.read!(log) =~
             ~r/launcher output\n.*missing: (not found|No such file or directory)\n/
  end

  @tag :slow
  test "with the lock held and no valid server file, the attach gives up after the wait",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    lock = hold_lock(sessions)

    for {content, reason} <- [
          {nil, "no valid server file"},
          {JSON.encode!(%{address: "127.0.0.1", port: 1}), "the server file holds no token"}
        ] do
      if content, do: File.write!(file, content)

      assert Attach.connect(sessions) ==
               {:error,
                "could not attach to the server of #{sessions} in #{Serve.wait_ms()} ms: #{reason}"}
    end

    Lock.release(lock)
  end
end
