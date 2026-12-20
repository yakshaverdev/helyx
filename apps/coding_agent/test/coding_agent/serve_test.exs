defmodule CodingAgent.ServeTest do
  # Not async: the server runs Core under its default name, and a VM runs
  # one server.
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog, only: [with_log: 1]
  import Helyx.Test.Secret, only: [refute_secret: 2]
  import Helyx.Test.Events, only: [wait_until: 1, wait_until: 3]

  alias CodingAgent.{CLI, Lock, Serve}
  alias Helyx.Test.WireClient
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  # The boot of a VM up to its server file, on a machine that runs other
  # tests and projects in parallel.
  @load_boot_ms 20_000
  # The run of a second start around its waits, on a loaded machine.
  @load_ms 1_000
  # The mean gap between two attempts of a second start over its poll, on
  # a loaded machine.
  @load_poll_ms 100

  setup %{tmp_dir: dir} do
    sessions = Path.join(dir, "sessions")
    Application.put_env(:coding_agent, :sessions_dir, sessions)
    on_exit(fn -> Application.delete_env(:coding_agent, :sessions_dir) end)

    # A test that fails leaves no server for the next one.
    on_exit(fn ->
      if server = Process.whereis(Serve),
        do: Task.Supervisor.terminate_child(CodingAgent.Servers, server)
    end)

    %{sessions: sessions, server_file: Path.join(sessions, "server.json")}
  end

  # Runs `helyx serve` with `args` in a task; its result is the status,
  # stdout, and stderr.
  defp serve(args) do
    Task.async(fn -> run(args) end)
  end

  defp run(args) do
    {{status, out}, err} =
      with_io(:stderr, fn -> with_io(fn -> CLI.main(["serve" | args]) end) end)

    {status, out, err}
  end

  # A data folder of the test, with the mode that the server makes.
  defp data_folder(sessions) do
    File.mkdir_p!(sessions)
    File.chmod!(sessions, 0o700)
  end

  # The perl process of the lock that the serve process took.
  defp lock_port(before) do
    Enum.find(Port.list() -- before, fn port ->
      case Port.info(port, :name) do
        {:name, name} -> Path.basename(to_string(name)) == "perl"
        nil -> false
      end
    end)
  end

  defp kill_lock(port) do
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(os_pid)])
  end

  # The name goes with the serve process, after it sent its result.
  defp free, do: wait_until(fn -> Process.whereis(Serve) == nil end)

  # The server file once a server wrote it.
  defp ready(file) do
    wait_until(fn -> match?({:ok, "{" <> _}, File.read(file)) end)
    JSON.decode!(File.read!(file))
  end

  # The serve process, and the Core, the Hub, and the transport that it
  # links; its other links are its supervisor, the port of the lock, and the
  # auxiliary services supervisor (which supervises Push, MobileBundle, and
  # optionally Node.Registry).
  defp parts do
    %{server: server, core: core, hub: hub, transport: transport} = linked()
    {server, core, hub, transport}
  end

  # The push server and the mobile bundles under the auxiliary supervisor.
  defp services do
    %{push: push, bundles: bundles} = linked()
    {push, bundles}
  end

  defp linked do
    server = Process.whereis(Serve)
    core = Process.whereis(Helyx.Core)
    {:links, links} = Process.info(server, :links)
    supervisor = Process.whereis(CodingAgent.Servers)
    others = for pid <- links, is_pid(pid), pid not in [core, supervisor], do: pid

    %{
      {Helyx.Hub.Server, :init, 1} => [hub],
      {:supervisor, Supervisor.Default, 1} => [aux],
      {:supervisor, Helyx.Transport.WebSocket.Supervisor, 1} => [transport]
    } = Enum.group_by(others, &initial_call/1)

    aux_children = Supervisor.which_children(aux)
    {Helyx.Push, push, :worker, _} = List.keyfind(aux_children, Helyx.Push, 0)

    {_, bundles, :worker, _} =
      List.keyfind(aux_children, Serve.mobile_bundle_name(), 0)

    %{
      server: server,
      core: core,
      hub: hub,
      aux: aux,
      push: push,
      bundles: bundles,
      transport: transport
    }
  end

  defp initial_call(pid) do
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    dictionary[:"$initial_call"]
  end

  # The stop of the VM reaches the server as the stop of its supervisor,
  # which `init:stop/0` runs: the slow test sends a real SIGTERM.
  defp stop(task) do
    :ok = Task.Supervisor.terminate_child(CodingAgent.Servers, Process.whereis(Serve))
    Task.await(task, 60_000)
  end

  # The calls of `functions` that the processes which the run starts make,
  # in their order; `fun` runs with the trace on.
  defp calls(functions, fun) do
    for {m, f, a} <- functions do
      Code.ensure_loaded!(m)
      :erlang.trace_pattern({m, f, a}, true, [:local])
    end

    :erlang.trace(:new_processes, true, [:call])

    try do
      result = fun.()
      :erlang.trace(:new_processes, false, [:call])
      {result, traces()}
    after
      :erlang.trace(:new_processes, false, [:call])
      for {m, f, a} <- functions, do: :erlang.trace_pattern({m, f, a}, false, [:local])
    end
  end

  # The trace messages that the VM has sent so far, all of them.
  defp traces do
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    end

    drain()
  end

  defp drain do
    receive do
      {:trace, _, _, _} = trace -> [trace | drain()]
      {:trace, _, _, _, _} = trace -> [trace | drain()]
    after
      0 -> []
    end
  end

  test "serve replaces a stale file, takes a client with the token, and the stop of the VM stops it",
       %{tmp_dir: dir, sessions: sessions, server_file: file} do
    data_folder(sessions)
    # The files of a server that was killed.
    File.write!(file, "stale")
    File.write!(file <> ".tmp", "stale")

    handlers = :gen_event.which_handlers(:erl_signal_server)
    task = serve(["--model", "fake/echo"])
    info = ready(file)

    # The server gives Core the idle stop of `Serve.idle_stop_ms/0`
    # (docs/features/idle-unload.md).
    assert Helyx.Core.config(Helyx.Core, :idle_stop_ms) == Serve.idle_stop_ms()

    # The server leaves the signal server as it is.
    assert :gen_event.which_handlers(:erl_signal_server) == handlers

    assert %{"address" => "127.0.0.1", "port" => port, "token" => token} = info
    assert info["protocol"] == WebSocket.protocol()
    assert info["pid"] == String.to_integer(System.pid())
    assert map_size(info) == 5
    assert byte_size(Base.url_decode64!(token, padding: false)) == 32
    assert (File.stat!(file).mode &&& 0o777) == 0o600
    refute File.exists?(file <> ".tmp")

    socket = WireClient.open(port, token)
    assert %{"ok" => true} = WireClient.request(socket, "1", "start", %{"cwd" => dir})

    assert %{"ok" => true, "result" => %{"sessions" => [%{"model" => "fake/echo", "id" => id}]}} =
             WireClient.request(socket, "2", "sessions.live", %{})

    assert {0, out, ""} = stop(task)
    assert out == "helyx: serving on ws://127.0.0.1:#{port}\n"
    refute File.exists?(file)
    assert {:close, _code} = WireClient.until_close(socket)

    # The session persists, the lock is free, and the guard is free.
    assert {:ok, {:ok, %{id: ^id}}} = Helyx.Store.with_db(sessions, &Helyx.Store.find(&1, id))
    assert {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    Lock.release(lock)
    free()
  end

  # Only the process that holds the lock opens the telemetry file, and the
  # stop closes it: no server, no open file.
  test "serve records telemetry in the data folder while it runs", %{
    sessions: sessions,
    server_file: file
  } do
    data_folder(sessions)
    task = serve(["--model", "fake/echo"])
    ready(file)

    assert CodingAgent.Telemetry.Recorder.path() == Path.join(sessions, "telemetry.jsonl")

    assert {0, _out, ""} = stop(task)
    assert CodingAgent.Telemetry.Recorder.path() == nil
    assert File.exists?(Path.join(sessions, "telemetry.jsonl"))
    free()
  end

  # A stale file goes once the lock is held, before Core, the Hub, the push
  # server, the mobile bundles, and the listener; the stop runs the
  # transport, the mobile bundles, the push server, the Hub, Core, the remove of the
  # file by the holder of the lock, and the release, in this order
  # (docs/features/serve.md; docs/features/hub.md, decision 15).
  test "the start and the stop run their steps in order", %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    File.write!(file, "stale")

    {{core, hub, aux, transport}, traces} =
      calls(
        [
          {Lock, :remove_file, 2},
          {Lock, :write_file, 3},
          {Lock, :release, 1},
          {Helyx.Core, :start_link, 1},
          {Helyx.Hub, :start_link, 1},
          {Helyx.Push, :start_link, 1},
          {Helyx.MobileBundle, :start_link, 1},
          {WebSocket, :start_link, 1},
          {Supervisor, :stop, 1}
        ],
        fn ->
          task = serve(["--model", "fake/echo"])
          ready(file)
          %{core: core, hub: hub, aux: aux, transport: transport} = linked()
          assert {0, _out, ""} = stop(task)
          {core, hub, aux, transport}
        end
      )

    steps =
      for {:trace, _pid, :call, {m, f, args}} <- traces,
          m in [
            Lock,
            Helyx.Core,
            Helyx.Hub,
            Helyx.Push,
            Helyx.MobileBundle,
            WebSocket,
            Supervisor
          ] do
        case {m, f, args} do
          {Lock, :remove_file, [_lock, ^file]} -> :remove
          {Lock, :write_file, [_lock, ^file, _data]} -> :write
          {Lock, :release, [_lock]} -> :release
          {Helyx.Core, :start_link, [_opts]} -> :core
          {Helyx.Hub, :start_link, [_opts]} -> :hub
          {Helyx.Push, :start_link, [_opts]} -> :push
          {Helyx.MobileBundle, :start_link, [_opts]} -> :bundles
          {WebSocket, :start_link, [_opts]} -> :transport
          {Supervisor, :stop, [^transport]} -> :stop_transport
          {Supervisor, :stop, [^aux]} -> :stop_aux
          {Supervisor, :stop, [^hub]} -> :stop_hub
          {Supervisor, :stop, [^core]} -> :stop_core
          _other -> nil
        end
      end

    assert Enum.reject(steps, &is_nil/1) == [
             :remove,
             :core,
             :hub,
             :push,
             :bundles,
             :transport,
             :write,
             :stop_transport,
             :stop_aux,
             :stop_hub,
             :stop_core,
             :remove,
             :release
           ]
  end

  # The server token of the server file proves the default owner of the
  # Hub; a token id that the Hub does not hold closes with 4401. The store
  # is `hub.db` in the data folder, and the next start opens it again.
  test "serve runs a Hub: the server token is the default owner, its store in the data folder",
       %{sessions: sessions, server_file: file} do
    hub_pids =
      for _start <- 1..2 do
        task = serve(["--model", "fake/echo"])
        %{"port" => port, "token" => token} = ready(file)

        assert {:ok, hub_name} = Helyx.Coordinator.hub(Helyx.Core)
        assert hub_name == Serve.hub_name()
        hub_pid = Process.whereis(hub_name)
        assert is_pid(hub_pid) and Process.alive?(hub_pid)
        assert Process.whereis(CodingAgent.Node.Registry) == nil
        socket = WireClient.open(port, token)

        assert %{"ok" => true, "result" => %{"user" => %{"name" => "owner"}}} =
                 WireClient.request(socket, "1", "hub.me", %{})

        {:ok, other} = WireClient.upgrade(port)
        hello = WireClient.hello(WireClient.challenge(other), token)
        WireClient.send_frame(other, Map.put(hello, "token", "AAAAAAAAAAAA"))
        assert {:close, 4401} = WireClient.until_close(other)

        assert (File.stat!(Path.join(sessions, "hub.db")).mode &&& 0o777) == 0o600
        assert {0, _out, ""} = stop(task)
        assert Process.whereis(hub_name) == nil
        free()
        hub_pid
      end

    assert [first, second] = hub_pids
    refute first == second
  end

  test "the agent runs with the schedule and subscription tools and the notify hook" do
    plugins = CodingAgent.plugins()

    for plugin <- [
          Helyx.Tool.SessionDelegate,
          Helyx.Tool.RenderHTML,
          Helyx.Tool.Schedule,
          Helyx.Tool.ScheduleList,
          Helyx.Tool.ScheduleDelete,
          Helyx.Tool.SubscriptionList,
          Helyx.Tool.SubscriptionDelete,
          CodingAgent.Permissions,
          Helyx.Hook.Notify
        ] do
      assert plugin in plugins
    end

    device_tools = [
      CodingAgent.Tool.NodeInvoke,
      CodingAgent.Tool.DeviceList,
      CodingAgent.Tool.DeviceOpen,
      CodingAgent.Tool.DeviceScreenshot
    ]

    for tool <- device_tools do
      refute tool in plugins
      assert tool in CodingAgent.plugins(device_nodes: true)
    end
  end

  test "serve starts the node registry and device tools when device_nodes is enabled",
       %{server_file: file} do
    Application.put_env(:coding_agent, :device_nodes, true)
    on_exit(fn -> Application.delete_env(:coding_agent, :device_nodes) end)

    task = serve(["--model", "fake/echo"])
    ready(file)
    registry = Process.whereis(CodingAgent.Node.Registry)
    assert is_pid(registry)
    assert CodingAgent.Tool.NodeInvoke in Helyx.Core.plugins(Helyx.Core, Helyx.Tool)

    ref = Process.monitor(registry)
    assert {0, _out, ""} = stop(task)
    assert_receive {:DOWN, ^ref, :process, ^registry, _reason}, 5_000
    free()
  end

  # The server owns a named push server and the mobile bundles in its data folder:
  # the wire serves `push.register` and `push.unregister`, the HTTP listener
  # the `/mobile` routes, and `Helyx.Hook.Notify` alerts the paired phones
  # while the server runs without mutating `:notify_hook`. The stop ends both.
  test "serve runs a push server and the mobile bundles, and the stop ends them",
       %{sessions: sessions, server_file: file} do
    Application.put_env(:helyx_plugins, :notify_hook, url: "https://example.test/hook")
    on_exit(fn -> Application.delete_env(:helyx_plugins, :notify_hook) end)

    task = serve(["--model", "fake/echo"])
    %{"port" => port, "token" => token} = ready(file)
    %{aux: aux, push: push, bundles: bundles} = linked()
    assert Process.whereis(Serve.push_name()) == push
    assert Process.whereis(Serve.mobile_bundle_name()) == bundles
    # The Task.Supervisor of the push sends, which the push server links.
    {:links, links} = Process.info(push, :links)
    [tasks] = links -- [aux]

    # Caller `:notify_hook` stays untouched; delivery resolves `CodingAgent.Push` by name.
    assert Application.get_env(:helyx_plugins, :notify_hook) == [url: "https://example.test/hook"]

    socket = WireClient.open(port, token)

    device = %{
      "device_id" => "phone",
      "token" => "ExponentPushToken[abcdefgh]",
      "platform" => "ios"
    }

    assert %{"ok" => true} = WireClient.request(socket, "1", "push.register", device)
    assert [%{device_id: "phone", platform: "ios"}] = Helyx.Push.list(Serve.push_name())
    assert File.exists?(Path.join([sessions, "push", "push_devices.json"]))

    assert %{"ok" => true} =
             WireClient.request(socket, "2", "push.unregister", %{"device_id" => "phone"})

    assert Helyx.Push.list(Serve.push_name()) == []

    url = "http://127.0.0.1:#{port}"
    get = &Req.get!(url <> &1, retry: false, decode_body: false, receive_timeout: 5_000)
    assert get.("/mobile/manifest.json").status == 404

    {:ok, _entry} =
      Helyx.MobileBundle.publish(bundles, %{
        version: "1.0.0",
        runtime_version: "0.1.0",
        notes: "first",
        platform: "all",
        bundle_binary: "console.log(1)"
      })

    assert %{"ok" => true, "result" => manifest} =
             WireClient.request(socket, "3", "mobile.manifest", %{"platform" => "ios"})

    assert Helyx.MobileBundle.verify_signature(
             manifest,
             "console.log(1)",
             Helyx.MobileBundle.public_key(bundles)
           )

    assert %{"ok" => true} =
             WireClient.request(socket, "4", "mobile.health", %{
               "version" => "1.0.0",
               "status" => "healthy"
             })

    response = get.("/mobile/manifest.json")
    assert response.status == 200
    assert %{"version" => "1.0.0"} = JSON.decode!(response.body)
    assert File.exists?(Path.join([sessions, "mobile_bundles", "signing.key"]))

    refs = for pid <- [push, bundles, tasks], do: Process.monitor(pid)
    assert {0, _out, ""} = stop(task)

    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, 5_000)
    assert Process.whereis(Serve.push_name()) == nil
    assert Application.get_env(:helyx_plugins, :notify_hook) == [url: "https://example.test/hook"]

    # The next start registers a fresh push server and reads the bundles from the data folder.
    task = serve(["--model", "fake/echo"])
    ready(file)
    {next_push, bundles} = services()
    assert Process.whereis(Serve.push_name()) == next_push
    refute next_push == push
    assert %{active: "1.0.0"} = Helyx.MobileBundle.status(bundles)
    assert {0, _out, ""} = stop(task)
    assert Process.whereis(Serve.push_name()) == nil
    free()
  end

  test "notify hook delivers to CodingAgent.Push without mutating :notify_hook and honors overrides",
       %{tmp_dir: dir, server_file: file} do
    Application.delete_env(:helyx_plugins, :notify_hook)
    on_exit(fn -> Application.delete_env(:helyx_plugins, :notify_hook) end)

    task = serve(["--model", "fake/echo"])
    ready(file)
    assert Application.fetch_env(:helyx_plugins, :notify_hook) == :error

    settle = %{session_id: "s1", turn_id: "t1", cwd: dir, stop_reason: :done}

    # Unset :notify_hook delivers to the named push server.
    push_name = Serve.push_name()
    {_, traces} = trace_push(fn -> Helyx.Hook.Notify.before_settle(settle) end)
    assert [^push_name] = push_targets(traces)

    # Explicit user :url merges with CodingAgent.Push without mutating :notify_hook.
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:webhook_posted, JSON.decode!(body)})
      Req.Test.json(conn, %{})
    end)

    user_env = [url: "https://example.test/hook", req_options: [plug: {Req.Test, __MODULE__}]]
    Application.put_env(:helyx_plugins, :notify_hook, user_env)
    {_, traces} = trace_push(fn -> Helyx.Hook.Notify.before_settle(settle) end)
    assert [^push_name] = push_targets(traces)
    assert_receive {:webhook_posted, %{"event" => "turn_end"}}
    assert Application.get_env(:helyx_plugins, :notify_hook) == user_env

    # Custom :push override routes only to the custom server.
    custom = start_supervised!({Helyx.Push, dir: Path.join(dir, "custom_push")})
    Application.put_env(:helyx_plugins, :notify_hook, push: custom)
    {_, traces} = trace_push(fn -> Helyx.Hook.Notify.before_settle(settle) end)
    assert [^custom] = push_targets(traces)

    # Disabled notifications (explicit nil or push: nil) skip CodingAgent.Push.
    for disabled <- [nil, Keyword.put(user_env, :push, nil)] do
      Application.put_env(:helyx_plugins, :notify_hook, disabled)
      {_, traces} = trace_push(fn -> Helyx.Hook.Notify.before_settle(settle) end)
      assert push_targets(traces) == []
    end

    # Stopping the server unregisters CodingAgent.Push; unset :notify_hook then skips cleanly.
    Application.delete_env(:helyx_plugins, :notify_hook)
    assert {0, _out, ""} = stop(task)
    assert Process.whereis(push_name) == nil
    {_, traces} = trace_push(fn -> Helyx.Hook.Notify.before_settle(settle) end)
    assert push_targets(traces) == []
    free()
  end

  test "serve enables coding wire operations for git, worktrees, files, and checkpoints",
       %{tmp_dir: dir, server_file: file} do
    worktree_root = Path.join(dir, "worktrees")
    previous = Application.get_env(:helyx_plugins, :worktree_root)
    Application.put_env(:helyx_plugins, :worktree_root, worktree_root)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:helyx_plugins, :worktree_root, previous),
        else: Application.delete_env(:helyx_plugins, :worktree_root)
    end)

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    {_out, 0} = System.cmd("git", ["init", "--quiet"], cd: repo, stderr_to_stdout: true)
    File.write!(Path.join(repo, "hello.txt"), "hi\n")

    {_out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t", "add", "-A"],
        cd: repo,
        stderr_to_stdout: true
      )

    {_out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "init"],
        cd: repo,
        stderr_to_stdout: true
      )

    task = serve(["--model", "fake/echo"])
    %{"port" => port, "token" => token} = ready(file)
    socket = WireClient.open(port, token)

    assert %{"ok" => true, "result" => %{"entries" => entries}} =
             WireClient.request(socket, "1", "files.tree", %{"cwd" => repo})

    assert Enum.any?(entries, &(&1["path"] == "hello.txt"))

    assert %{"ok" => true, "result" => %{"content" => "hi\n"}} =
             WireClient.request(socket, "2", "files.read", %{"cwd" => repo, "path" => "hello.txt"})

    assert %{"ok" => true, "result" => %{"files" => []}} =
             WireClient.request(socket, "3", "git.diff", %{"cwd" => repo})

    assert %{"ok" => true, "result" => %{"session" => session, "worktree" => wt}} =
             WireClient.request(socket, "4", "start", %{
               "cwd" => repo,
               "worktree" => %{"branch" => "serve-wt"}
             })

    assert wt["branch"] == "helyx/serve-wt"

    assert %{"ok" => true, "result" => %{"worktrees" => worktrees}} =
             WireClient.request(socket, "5", "worktrees.list", %{"cwd" => repo})

    assert Enum.any?(worktrees, &(&1["branch"] == "helyx/serve-wt"))

    assert %{"ok" => true, "result" => %{"checkpoints" => []}} =
             WireClient.request(socket, "6", "checkpoints.list", %{"session" => session})

    assert {0, _out, ""} = stop(task)
    free()
  end

  test "a name collision on Hub, Push, or MobileBundle fails startup cleanly without disturbing the holder",
       %{sessions: sessions, server_file: file} do
    for {name, prefix} <- [
          {Serve.hub_name(), "helyx: could not start the Hub: "},
          {Serve.push_name(), "helyx: could not start the push server: "},
          {Serve.mobile_bundle_name(), "helyx: could not start the mobile bundles: "}
        ] do
      holder =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      Process.register(holder, name)

      try do
        assert {1, "", err} = run(["--model", "fake/echo"])
        assert String.starts_with?(err, prefix)
        assert Process.alive?(holder)
        assert Process.whereis(name) == holder
        assert Process.whereis(Helyx.Core) == nil
        refute File.exists?(file)
        assert {:ok, lock} = Lock.take(Path.join(sessions, "server"))
        Lock.release(lock)
        free()
      after
        send(holder, :stop)
        wait_until(fn -> Process.whereis(name) == nil end)
      end
    end
  end

  defp trace_push(fun) do
    calls([{Helyx.Push, :notify, 2}], fn -> Task.await(Task.async(fun)) end)
  end

  defp push_targets(traces) do
    for {:trace, _pid, :call, {Helyx.Push, :notify, [target, _alert]}} <- traces, do: target
  end

  # A second serve in another VM meets the lock: the slow test and the next
  # one check its line.
  test "a second serve in the VM exits 1 before any step", %{tmp_dir: dir, server_file: file} do
    task = serve(["--model", "fake/echo"])
    ready(file)
    before = File.read!(file)
    other = Path.join(dir, "other")
    Application.put_env(:coding_agent, :sessions_dir, other)

    # The port at its limit, and an IPv6 host: the arguments pass, and the
    # server of the VM stops the start before the data folder and the lock.
    line = "helyx: a server runs in this VM already\n"
    assert {1, "", ^line} = run(["--host", "::1", "--port", "65535"])
    refute File.exists?(other)
    assert File.read!(file) == before

    assert {0, _out, _second_err} = stop(task)
    refute File.exists?(file)
  end

  # The text of the server file of a server at `port` on loopback.
  defp server_json(port),
    do: JSON.encode!(%{address: "127.0.0.1", port: port, token: "the-token"})

  defp ipv6_loopback? do
    match?({:ok, _ip}, :inet.getaddr(~c"::1", :inet6))
  end

  # A free TCP port for the public listener. Another process can take it
  # between the close and the start, and the test's start would then fail.
  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {0, 0, 0, 0})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp write_file(file, port), do: File.write!(file, server_json(port))

  # A fake server of the token `token`. It passes the upgrade and the
  # challenge, and reads the hello. When the proof is right, it answers with
  # the frame `frame`. Else it closes with 4401, as the transport does. It
  # tells the caller, with its port, when it has the hello and when the
  # client closed.
  defp fake(frame, token \\ "the-token") do
    caller = self()

    WireClient.fake_server(fn socket ->
      {:ok, {_ip, port}} = :inet.sockname(socket)
      WireClient.fake_upgrade(socket)
      nonce = WireClient.fake_challenge(socket)
      hello = WireClient.client_frame(socket)
      send(caller, {:hello, port})

      reply =
        if hello["proof"] == WireClient.proof(Base.encode64(nonce), token),
          do: frame,
          else: WireClient.server_frame(1, 8, <<4401::16>>)

      :ok = :gen_tcp.send(socket, reply)
      {:error, :closed} = :gen_tcp.recv(socket, 0)
      send(caller, {:closed, port})
    end)
  end

  defp welcome do
    json = JSON.encode!(%{type: "welcome", protocol: WebSocket.protocol()})
    WireClient.server_frame(1, 1, json)
  end

  # Server files that a read refuses, each with a token: one byte over the
  # bound, an address that is not an IP address, and a port out of its range
  # on each side. The first two name `port`.
  defp invalid_files(port) do
    json = server_json(port)

    [
      json <> String.duplicate(" ", Serve.max_file_bytes() + 1 - byte_size(json)),
      JSON.encode!(%{address: "\e[2J", port: port, token: "the-token"}),
      server_json(0),
      server_json(65_536)
    ]
  end

  # A port with no listener, as the port of a server that was killed.
  defp closed_port do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  # Takes each connection, notes its time, and then closes it, so the
  # client sees the close after the time. Tells `caller` the times, oldest
  # first, when the listen socket ends.
  defp close_each(listen, caller, times \\ []) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        time = System.monotonic_time(:millisecond)
        :gen_tcp.close(socket)
        close_each(listen, caller, [time | times])

      {:error, :closed} ->
        send(caller, {:closed_each, Enum.reverse(times)})
    end
  end

  test "a second start reads a server file of #{Serve.max_file_bytes()} bytes",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    port = fake(welcome())
    json = server_json(port)
    File.write!(file, json <> String.duplicate(" ", Serve.max_file_bytes() - byte_size(json)))

    line = "helyx: a server runs for #{sessions} at ws://127.0.0.1:#{port}\n"
    assert {1, "", ^line} = run([])

    # The port at each end of its range, and an IPv6 address.
    for port <- [1, 65_535] do
      File.write!(file, JSON.encode!(%{address: "::1", port: port}))
      assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1} = ip, ^port, nil} = Serve.read_file(sessions)
      assert Serve.url(ip, port) == "ws://[::1]:#{port}"
    end

    # The files that a read refuses, each with a token. The slow test gives
    # each to a second start.
    for text <- invalid_files(port) do
      File.write!(file, text)
      assert Serve.read_file(sessions) == :error
    end

    Lock.release(lock)
  end

  # The server file is a hint and the handshake is the proof (#777): from
  # the `flock` of a new server to its remove of a stale file, the file
  # names a server that was killed.
  test "a second start names an address only after the handshake with its token",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    refused = %{type: "refused", code: "protocol", server_protocol: WebSocket.protocol() + 1}
    # A server of another token, which refuses the proof, a server of
    # another protocol, whose refusal comes before the check of the proof,
    # and the server of the lock.
    proof = fake(welcome(), "another-token")
    protocol = fake(WireClient.server_frame(1, 1, JSON.encode!(refused)))
    live = fake(welcome())

    # The file of a server that was killed comes first; the slow test below
    # checks it alone. Each fake takes one connection, so the next file is
    # written after the hello of the fake before it.
    write_file(file, closed_port())
    task = serve([])
    Process.sleep(300)
    write_file(file, proof)
    assert_receive {:hello, ^proof}
    write_file(file, protocol)
    assert_receive {:hello, ^protocol}
    write_file(file, live)

    line = "helyx: a server runs for #{sessions} at ws://127.0.0.1:#{live}\n"
    assert {1, "", ^line} = Task.await(task, 60_000)
    # The second start closes its connection after `welcome`.
    assert_receive {:closed, ^live}
    Lock.release(lock)
  end

  @tag :slow
  test "a second start with no valid server file gives up after the wait",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    {:ok, lock} = Lock.take(Path.join(sessions, "server"))

    line =
      "helyx: a server holds the lock of #{sessions} and gave no address in #{Serve.wait_ms()} ms\n"

    # A server that would welcome the token of the files.
    live = fake(welcome())

    # The files that a read refuses, the file of a server that was killed,
    # and a file with no token.
    for text <-
          invalid_files(live) ++
            [
              server_json(closed_port()),
              JSON.encode!(%{address: "127.0.0.1", port: live})
            ] do
      File.write!(file, text)
      assert {1, "", ^line} = run([])
    end

    # No second start connected to the server.
    refute_received {:hello, ^live}
    Lock.release(lock)
  end

  # The lock test of a client holds the lock for a moment
  # (docs/features/tui-attach.md, decision 10): a start in that moment
  # takes the lock at a later poll and serves.
  test "a second start takes the lock when its holder lets it go, and serves",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    {:ok, lock} = Lock.take(Path.join(sessions, "server"))

    {result, _traces} =
      calls([{Lock, :take, 1}], fn ->
        task = serve(["--model", "fake/echo"])

        # Two takes of the start find the lock held.
        for _ <- 1..2,
            do: assert_receive({:trace, _pid, :call, {Lock, :take, [_path]}}, @load_boot_ms)

        refute File.exists?(file)
        Lock.release(lock)
        assert %{"port" => _} = ready(file)
        stop(task)
      end)

    assert {0, "helyx: serving on ws://127.0.0.1:" <> _, _err} = result
  end

  # The attempts are at least 100 ms apart, and none starts after the wait,
  # so there are at most 50. Each attempt ends within the bound of its
  # connect.
  @tag :slow
  test "a second start tries again every 100 ms, each connect within its bound",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    {:ok, lock} = Lock.take(Path.join(sessions, "server"))

    line =
      "helyx: a server holds the lock of #{sessions} and gave no address in #{Serve.wait_ms()} ms\n"

    # A program on the port that closes each connection at once.
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    {:ok, port} = :inet.port(listen)
    caller = self()
    spawn_link(fn -> close_each(listen, caller) end)
    write_file(file, port)
    assert {1, "", ^line} = run([])
    :gen_tcp.close(listen)
    assert_receive {:closed_each, times}
    gaps = for [time, next] <- Enum.chunk_every(times, 2, 1, :discard), do: next - time
    # The client sleeps after the close, which comes after the time of the
    # attempt: no gap is under the poll, also under load.
    assert Enum.min(gaps) >= 100
    assert Enum.sum(gaps) / length(gaps) <= 100 + @load_poll_ms
    assert length(times) in 2..50

    # A program on the port that never answers: each connect gets the bound
    # of 5,000 ms, which `Helyx.Client.Wire.connect/4` keeps (its tests).
    {:ok, mute} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(mute)
    write_file(file, port)
    start = System.monotonic_time(:millisecond)

    {result, traces} = calls([{Helyx.Client.Wire, :connect, 4}], fn -> run([]) end)

    elapsed = System.monotonic_time(:millisecond) - start
    assert {1, "", ^line} = result

    timeouts =
      for {:trace, _pid, :call, {Helyx.Client.Wire, :connect, [_ip, ^port, _token, timeout]}} <-
            traces,
          do: timeout

    assert [_ | _] = timeouts
    assert Enum.uniq(timeouts) == [5_000]
    # The last attempt starts before the wait ends. Its connect has the
    # bound of 5,000 ms, and a poll of 100 ms comes before it.
    assert elapsed >= Serve.wait_ms()
    assert elapsed < Serve.wait_ms() + 100 + 5_000 + @load_ms
    :gen_tcp.close(mute)
    Lock.release(lock)
  end

  test "the end of the lock stops the server with 1", %{server_file: file} do
    before = Port.list()
    task = serve(["--model", "fake/echo"])
    ready(file)

    kill_lock(lock_port(before))

    line = "helyx: the lock of the data folder is lost; the server stopped\n"
    assert {1, _out, ^line} = Task.await(task, 60_000)
    # With no lock, the file can be the file of the next server: it stays.
    assert File.exists?(file)
    free()
  end

  test "a data folder that other users can write is refused", %{sessions: sessions} do
    data_folder(sessions)

    for mode <- [0o720, 0o702] do
      File.chmod!(sessions, mode)
      line = "helyx: other users can write the data folder #{sessions}; run chmod go-w on it\n"
      assert {1, "", ^line} = run(["--model", "fake/echo"])
    end

    refute File.exists?(Path.join(sessions, "server.lock"))
  end

  # The token passes through the serve process only to the transport and
  # the server file: no log of the end of a part and no frame of the serve
  # process holds it (docs/agents/review-checklist.md, the secret in data
  # that a dependency can log). The kill of Core logs the ends of its
  # children.
  @tag capture_log: true
  test "the end of Core, of the Hub, or of the transport stops the server with 1; each start has a new token",
       %{server_file: file} do
    tokens =
      for part <- [:core, :hub, :transport] do
        task = serve(["--model", "fake/echo"])
        %{"token" => token} = ready(file)
        {server, core, hub, transport} = parts()
        {:backtrace, frames} = Process.info(server, :backtrace)

        # A stop of the transport ends its listener with no late crash log.
        {result, log} =
          with_log(fn ->
            case part do
              :core -> Process.exit(core, :kill)
              :hub -> Process.exit(hub, :kill)
              :transport -> Supervisor.stop(transport, :shutdown)
            end

            Task.await(task, 60_000)
          end)

        assert {1, _out, "helyx: the server stopped: " <> _} = result
        refute File.exists?(file)
        refute_secret(frames <> log, token)
        free()
        token
      end

    assert [_, _, _] = tokens
    assert tokens == Enum.uniq(tokens)
  end

  @tag capture_log: true
  test "crashing an auxiliary service restarts only that service without stopping Serve, Core, Hub, or WebSocket",
       %{tmp_dir: dir, server_file: file} do
    Application.put_env(:coding_agent, :device_nodes, true)
    on_exit(fn -> Application.delete_env(:coding_agent, :device_nodes) end)

    task = serve(["--model", "fake/echo"])
    %{"port" => port, "token" => token} = ready(file)

    %{
      server: server,
      core: core,
      hub: hub,
      aux: aux,
      push: push,
      bundles: bundles,
      transport: transport
    } =
      linked()

    nodes = Process.whereis(CodingAgent.Node.Registry)
    assert is_pid(nodes)

    socket = WireClient.open(port, token)

    assert %{"ok" => true, "result" => %{"session" => session_id}} =
             WireClient.request(socket, "1", "start", %{"cwd" => dir})

    # Seed state in MobileBundle before killing it so we also verify WebSocket/HTTP talk to the restarted named process.
    {:ok, _entry} =
      Helyx.MobileBundle.publish(Serve.mobile_bundle_name(), %{
        version: "1.0.0",
        runtime_version: "0.1.0",
        notes: "initial",
        platform: "all",
        bundle_binary: "console.log(1)"
      })

    # 1. Kill MobileBundle: only MobileBundle restarts; Serve/Core/Hub/WebSocket/siblings stay alive.
    Process.exit(bundles, :kill)

    wait_until(fn ->
      pid = Process.whereis(Serve.mobile_bundle_name())
      is_pid(pid) and pid != bundles and Process.alive?(pid)
    end)

    restarted_bundles = Process.whereis(Serve.mobile_bundle_name())
    assert Process.whereis(Serve) == server
    assert Process.whereis(Helyx.Core) == core
    assert Process.whereis(Serve.hub_name()) == hub
    assert Process.alive?(aux)
    assert Process.alive?(transport)
    assert Process.whereis(Serve.push_name()) == push
    assert Process.whereis(CodingAgent.Node.Registry) == nodes

    assert %{"ok" => true, "result" => %{"version" => "1.0.0"}} =
             WireClient.request(socket, "2", "mobile.manifest", %{"platform" => "ios"})

    response =
      Req.get!("http://127.0.0.1:#{port}/mobile/manifest.json",
        retry: false,
        decode_body: false,
        receive_timeout: 5_000
      )

    assert response.status == 200
    assert %{"version" => "1.0.0"} = JSON.decode!(response.body)

    # 2. Kill Push: only Push restarts; WebSocket + MobileBundle + Node.Registry stay untouched.
    Process.exit(push, :kill)

    wait_until(fn ->
      pid = Process.whereis(Serve.push_name())
      is_pid(pid) and pid != push and Process.alive?(pid)
    end)

    restarted_push = Process.whereis(Serve.push_name())
    assert Process.whereis(Serve.mobile_bundle_name()) == restarted_bundles
    assert Process.whereis(CodingAgent.Node.Registry) == nodes
    assert Process.whereis(Serve) == server

    assert %{"ok" => true} =
             WireClient.request(socket, "3", "push.register", %{
               "device_id" => "phone",
               "token" => "ExponentPushToken[abcdefgh]",
               "platform" => "ios"
             })

    assert [%{device_id: "phone"}] = Helyx.Push.list(Serve.push_name())

    # 3. Kill Node.Registry: only Node.Registry restarts; live session + WS still work.
    Process.exit(nodes, :kill)

    wait_until(fn ->
      pid = Process.whereis(CodingAgent.Node.Registry)
      is_pid(pid) and pid != nodes and Process.alive?(pid)
    end)

    assert Process.whereis(Serve.push_name()) == restarted_push
    assert Process.whereis(Serve.mobile_bundle_name()) == restarted_bundles
    assert Process.whereis(Serve) == server
    assert Process.whereis(Helyx.Core) == core
    assert Process.alive?(transport)

    assert :ok =
             CodingAgent.Node.Registry.register(
               "node-1",
               %{name: "Phone", kind: :device, tools: []}
             )

    assert [%{id: "node-1"}] = CodingAgent.Node.Registry.list()

    assert %{"ok" => true, "result" => %{"sessions" => [%{"id" => ^session_id}]}} =
             WireClient.request(socket, "4", "sessions.live", %{})

    assert {0, _out, ""} = stop(task)
    free()
  end

  @tag capture_log: true
  test "killing the auxiliary services supervisor triggers clean Serve teardown",
       %{sessions: sessions, server_file: file} do
    task = serve(["--model", "fake/echo"])
    ready(file)
    %{core: core, hub: hub, aux: aux, transport: transport} = linked()
    refs = for pid <- [core, hub, transport], do: Process.monitor(pid)

    Process.exit(aux, :kill)

    assert {1, _out, "helyx: the server stopped: " <> _} = Task.await(task, 60_000)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)
    refute File.exists?(file)
    assert {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    Lock.release(lock)
    free()
  end

  # The crash of the serve process ends Core, Hub, Push, and the transport, which log
  # their ends.
  @tag capture_log: true
  test "a killed serve process ends the run with 1 and frees the guard", %{server_file: file} do
    task = serve(["--model", "fake/echo"])
    ready(file)
    {server, core, hub, transport} = parts()
    {push, _bundles} = services()
    refs = for pid <- [core, hub, push, transport], do: Process.monitor(pid)
    Process.exit(server, :kill)

    assert {1, _out, "helyx: " <> _} = Task.await(task, 60_000)
    # A supervisor ends after its children, so their logs come in the test.
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _})
    assert Process.whereis(Serve.hub_name()) == nil
    assert Process.whereis(Serve.push_name()) == nil
    free()
  end

  # A closed output fails the ready line: the server stops in order, and the
  # holder of the lock removes the file with the token.
  test "a closed output at the ready line stops the server with 1",
       %{sessions: sessions, server_file: file} do
    {:ok, closed} = StringIO.open("")
    {:ok, _} = StringIO.close(closed)

    {status, err} =
      with_io(:stderr, fn ->
        Process.group_leader(self(), closed)
        CLI.main(["serve", "--model", "fake/echo"])
      end)

    assert status == 1
    assert err == "helyx: could not print the address: the output is closed\n"
    refute File.exists?(file)
    free()
    assert {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    Lock.release(lock)
  end

  test "a stale server file that the server cannot remove ends the start with 1",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    File.write!(Path.join(sessions, "server.lock"), "")
    File.write!(file, "stale")
    File.chmod!(sessions, 0o500)
    on_exit(fn -> File.chmod(sessions, 0o700) end)

    line = "helyx: could not remove the stale server file: Permission denied\n"
    assert {1, "", ^line} = run(["--model", "fake/echo"])
    File.chmod!(sessions, 0o700)
    assert {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    Lock.release(lock)
  end

  # The guard is the name of the serve process, which its supervisor owns:
  # a caller that ends leaves its server, and a second server, in another
  # data folder, is refused until the first one ends.
  test "a second server in the VM is refused, also after its caller ended",
       %{tmp_dir: dir, server_file: file} do
    task = serve(["--model", "fake/echo"])
    ready(file)
    nil = Task.shutdown(task, :brutal_kill)
    other = Path.join(dir, "other")

    assert {:error, "a server runs in this VM already"} =
             Serve.run(sessions_dir: other, model: "fake/echo", ip: {127, 0, 0, 1}, port: 0)

    refute File.exists?(other)

    # The first server still serves, and stops with the VM.
    server = Process.whereis(Serve)
    ref = Process.monitor(server)
    :ok = Task.Supervisor.terminate_child(CodingAgent.Servers, server)
    assert_receive {:DOWN, ^ref, :process, _, _}
    refute File.exists?(file)
  end

  # The token is in one call only, the command that writes the server file
  # in the holder of the lock, and the stack of the serve process holds it
  # at no wait for an answer of the lock. A start that fails during the
  # write (perl cannot make the file: a folder holds its temporary name)
  # gives no crash report; its line and its logs hold no form of the token.
  # The folder stays writable, so Core and the Hub start.
  test "a start that fails during the write keeps the token out of every output",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    File.mkdir_p!(Path.join(file <> ".tmp", "taken"))

    # Each wait of the serve process for an answer of the lock sends its
    # stack; every port command shows its data.
    dump = [{:_, [], [{:message, {:process_dump}}]}]
    Code.ensure_loaded!(Lock)
    :erlang.trace_pattern({Lock, :read_answer, 2}, dump, [:local])
    :erlang.trace_pattern({:erlang, :port_command, :_}, true, [])
    :erlang.trace(:new_processes, true, [:call])

    {{result, traces}, log} =
      try do
        with_log(fn ->
          result = run(["--model", "fake/echo"])
          :erlang.trace(:new_processes, false, [:call])
          {result, traces()}
        end)
      after
        :erlang.trace(:new_processes, false, [:call])
        :erlang.trace_pattern({Lock, :read_answer, 2}, false, [:local])
        :erlang.trace_pattern({:erlang, :port_command, :_}, false, [])
      end

    line = "helyx: could not write the server file: File exists\n"
    assert {1, "", ^line} = result

    commands =
      for {:trace, _pid, :call, {:erlang, :port_command, [_port, data | _]}} <- traces,
          do: IO.iodata_to_binary(data)

    [token] =
      for <<"w", n::32, _path::binary-size(n), m::32, json::binary-size(m)>> <- commands,
          do: JSON.decode!(json)["token"]

    stacks = for {:trace, _pid, :call, {Lock, :read_answer, _}, stack} <- traces, do: stack
    assert length(stacks) >= 3
    assert [_] = Enum.filter(commands, &String.contains?(&1, token))
    refute_secret(Enum.join(stacks) <> line <> log, token)
  end

  # A store that the Hub cannot open ends the start after Core, before the
  # listener: no server file, and the lock is free.
  test "a hub.db that is not a regular file, or not a store, ends the start with 1",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    store = Path.join(sessions, "hub.db")

    for {make, text} <- [
          {&File.mkdir_p!/1, "is not a regular file, or it cannot be made"},
          {&File.write!(&1, String.duplicate("not sqlite ", 100)), "cannot be opened as a store"}
        ] do
      File.rm_rf!(store)
      make.(store)
      line = "helyx: could not start the Hub: hub.db in the data folder #{text}\n"
      assert {1, "", ^line} = run(["--model", "fake/echo"])
      refute File.exists?(file)
      assert {:ok, lock} = Lock.take(Path.join(sessions, "server"))
      Lock.release(lock)
      free()
    end
  end

  # The listener logs the port in use.
  @tag capture_log: true
  test "a port in use ends the start with 1 and leaves no file and no lock",
       %{sessions: sessions, server_file: file} do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)

    line = "helyx: could not listen on ws://127.0.0.1:#{port}: address already in use\n"
    assert {1, "", ^line} = run(["--model", "fake/echo", "--port", "#{port}"])

    refute File.exists?(file)
    assert Process.whereis(Serve.hub_name()) == nil
    assert Process.whereis(Serve.push_name()) == nil
    assert {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    Lock.release(lock)
    :gen_tcp.close(listen)
  end

  test "a bad default model ends the start with 1; the data folder it made has mode 0700",
       %{sessions: sessions, server_file: file} do
    line = "helyx: could not start the agent: the model ref is not valid; use provider/model\n"
    assert {1, "", ^line} = run(["--model", "nope"])
    refute File.exists?(file)
    assert (File.stat!(sessions).mode &&& 0o777) == 0o700
  end

  test "the arguments of serve are checked before any start", %{tmp_dir: dir, sessions: sessions} do
    for {argv, text} <- [
          {["--port", "1"], "--port needs serve"},
          {["--host", "::1", dir], "--host needs serve"},
          {["--public", "127.0.0.1:1", dir], "--public needs serve"},
          {["--client", "phone", dir], "--client needs pair"},
          {["serve", "x"], ~s(serve takes no directory argument, got: ["x"])},
          {["serve", "--port", "65536"], "--port takes 0 to 65535, got: 65536"},
          {["serve", "--port=-1"], "--port takes 0 to 65535, got: -1"},
          {["serve", "--host", "localhost"], ~s(--host takes an IP address, got: "localhost")},
          {["serve", "--public", "nope"], ~s(--public takes host:port, got: "nope")},
          {["serve", "--public", "127.0.0.1"], ~s(--public takes host:port, got: "127.0.0.1")},
          {["serve", "--public", "127.0.0.1:70000"],
           ~s(--public takes host:port, got: "127.0.0.1:70000")},
          {["serve", "--public", "127.0.0.1:0"],
           ~s(--public takes host:port, got: "127.0.0.1:0")},
          {["serve", "--public", "exa_mple.com:8443"],
           ~s(--public takes host:port, got: "exa_mple.com:8443")},
          {["serve", "--client", "phone"], "--client does not combine with serve"},
          {["serve", "--resume"], "--resume does not combine with serve"},
          {["serve", "-p", "x"], "--print does not combine with serve"},
          {["pair"], "pair needs --client name"},
          {["pair", "x"], ~s(pair takes no directory argument, got: ["x"])},
          {["pair", "--client", "Phone"],
           ~s(--client takes 1 to 64 bytes of a-z, 0-9, and _, got: "Phone")},
          {["pair", "--client", String.duplicate("a", 65)],
           "--client takes 1 to 64 bytes of a-z, 0-9, and _, got: " <>
             inspect(String.duplicate("a", 65))},
          {["pair", "--model", "fake/echo"], "--model does not combine with pair"}
        ] do
      assert capture_io(:stderr, fn -> assert CLI.main(argv) == 1 end) == "helyx: #{text}\n"
    end

    refute File.exists?(sessions)
  end

  # The second listener of the wire and the link of a client
  # (`docs/features/pairing.md`, "Public listener").
  test "--public starts a TLS listener on every interface, and helyx pair prints one link", %{
    sessions: sessions,
    server_file: file
  } do
    port = free_port()
    task = serve(["--model", "fake/echo", "--public", "example.com:#{port}"])
    _ = ready(file)

    tls = Path.join(sessions, "tls")
    assert (File.stat!(Path.join(tls, "key.pem")).mode &&& 0o777) == 0o600
    assert File.exists?(Path.join(tls, "cert.pem"))

    out = capture_io(fn -> assert CLI.main(["pair", "--client", "phone"]) == 0 end)
    assert [link, line] = String.split(out, "\n", trim: true)
    assert "helyx-pair:1:" <> encoded = link

    assert %{"a" => address, "k" => "client", "n" => "phone", "p" => pin, "t" => token} =
             JSON.decode!(Base.url_decode64!(encoded, padding: false))

    assert address == "example.com:#{port}"
    assert String.length(pin) == 43
    assert String.length(token) == 43
    assert line =~ "valid for 10 minutes"

    # The host is the link's address; the listener binds every interface.
    {:ok, found} = Helyx.Transport.WebSocket.TLS.ensure(sessions)
    assert found.pin == pin

    options = [:binary, {:active, false}, {:verify, :verify_none}]
    assert {:ok, socket} = :ssl.connect(~c"127.0.0.1", port, options, 5_000)
    :ssl.close(socket)

    # The one dual-stack socket reaches the IPv6 loopback too, on the
    # machines that have one.
    if ipv6_loopback?() do
      assert {:ok, socket6} = :ssl.connect(~c"::1", port, options ++ [:inet6], 5_000)
      :ssl.close(socket6)
    end

    assert {0, _out, _err} = stop(task)
    free()
  end

  test "a broken TLS key refuses the start with one line that names the file", %{
    sessions: sessions
  } do
    data_folder(sessions)
    {:ok, tls} = Helyx.Transport.WebSocket.TLS.ensure(sessions)
    key = File.read!(tls.keyfile)
    :ok = File.write(tls.keyfile, binary_part(key, 0, 40))

    assert {1, "", line} = run(["--model", "fake/echo", "--public", "example.com:#{free_port()}"])
    assert line =~ tls.keyfile
    assert line =~ "bad_pem"
  end

  test "helyx pair with no public listener prints one line and exits 1", %{server_file: file} do
    task = serve(["--model", "fake/echo"])
    _ = ready(file)

    {{status, out}, err} =
      with_io(:stderr, fn -> with_io(fn -> CLI.main(["pair", "--client", "phone"]) end) end)

    assert status == 1
    assert out == ""
    assert err =~ "the server has no public listener"
    assert {0, _out, _err} = stop(task)
    free()
  end

  # A VM with no launcher, as `mix helyx serve`: the OTP answer to SIGTERM
  # stops it in order. A second start in this VM meets the lock of the other
  # VM and names its address.
  @tag :slow
  test "a real SIGTERM stops a serve VM with 0; a start in another VM names its address",
       %{tmp_dir: dir} do
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    code = ~s|System.halt(CodingAgent.CLI.main(["serve", "--model", "fake/echo"]))|
    script = ~S|"$@" >"$0/out" 2>"$0/err" </dev/null; echo $? >"$0/status"|

    Port.open({:spawn_executable, System.find_executable("sh")}, [
      :binary,
      :nouse_stdio,
      args: ["-c", script, dir, System.find_executable("elixir")] ++ paths ++ ["-e", code],
      env: [{~c"HOME", String.to_charlist(dir)}]
    ])

    sessions = Path.join(dir, ".helyx/sessions")
    file = Path.join(sessions, "server.json")
    status = Path.join(dir, "status")
    wait_until(fn -> File.exists?(file) end, @load_boot_ms, "no server file")
    %{"pid" => pid, "port" => port} = JSON.decode!(File.read!(file))

    # A test that fails before the stop leaves no VM; a VM that wrote its
    # status has ended.
    on_exit(fn ->
      if not File.exists?(status),
        do: System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true)
    end)

    Application.put_env(:coding_agent, :sessions_dir, sessions)
    line = "helyx: a server runs for #{sessions} at ws://127.0.0.1:#{port}\n"
    assert {1, "", ^line} = run([])

    {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(pid)])
    wait_until(fn -> File.read(status) == {:ok, "0\n"} end, @load_boot_ms, "no status 0")
    refute File.exists?(file)

    # The OTP handler logs the SIGTERM after the ready line.
    ready = "helyx: serving on ws://127.0.0.1:#{port}\n"
    assert ^ready <> rest = File.read!(Path.join(dir, "out"))
    assert rest =~ "SIGTERM received - shutting down"
  end
end
