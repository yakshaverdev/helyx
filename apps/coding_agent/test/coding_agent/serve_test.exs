defmodule CodingAgent.ServeTest do
  # Not async: the server runs Core under its default name, and a VM runs one server.
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog, only: [with_log: 1]
  import Helyx.Test.Events, only: [wait_until: 1, wait_until: 3]
  import Helyx.Test.Secret, only: [refute_secret: 2]

  alias CodingAgent.{CLI, Lock, Serve}
  alias Helyx.Test.WireClient
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @load_boot_ms 20_000
  @test_device %{
    "device_id" => "phone",
    "token" => "ExponentPushToken[abcdefgh]",
    "platform" => "ios"
  }

  setup %{tmp_dir: dir} do
    sessions = Path.join(dir, "sessions")
    put_env(:coding_agent, :sessions_dir, sessions)

    on_exit(fn ->
      if server = Process.whereis(Serve),
        do: Task.Supervisor.terminate_child(CodingAgent.Servers, server)
    end)

    %{sessions: sessions, server_file: Path.join(sessions, "server.json")}
  end

  test "serve replaces stale files, runs Hub/WireOps/telemetry, persists data, and stops cleanly",
       %{tmp_dir: dir, sessions: sessions, server_file: file} do
    data_folder(sessions)
    File.write!(file, "stale")
    File.write!(file <> ".tmp", "stale")
    File.write!(Path.join(dir, "hello.txt"), "hi\n")
    handlers = :gen_event.which_handlers(:erl_signal_server)
    hub_name = Serve.hub_name()
    telemetry = Path.join(sessions, "telemetry.jsonl")

    {task, info} = start_serve(file)
    assert Helyx.Core.config(Helyx.Core, :idle_stop_ms) == Serve.idle_stop_ms()
    assert :gen_event.which_handlers(:erl_signal_server) == handlers
    assert CodingAgent.Telemetry.Recorder.path() == telemetry
    assert Process.whereis(CodingAgent.Node.Registry) == nil
    assert Helyx.Coordinator.hub(Helyx.Core) == {:ok, hub_name}
    first_hub = Process.whereis(hub_name)
    assert is_pid(first_hub) and Process.alive?(first_hub)

    assert %{"address" => "127.0.0.1", "port" => port, "token" => token} = info
    assert info["protocol"] == WebSocket.protocol() and map_size(info) == 5
    assert info["pid"] == String.to_integer(System.pid())
    assert byte_size(Base.url_decode64!(token, padding: false)) == 32
    assert mode(file) == 0o600 and mode(Path.join(sessions, "helyx.db")) == 0o600
    refute File.exists?(Path.join(sessions, "hub.db"))
    refute File.exists?(file <> ".tmp")

    socket = WireClient.open(port, token)
    assert %{"user" => %{"name" => "owner"}} = req!(socket, "hub.me")
    req!(socket, "start", %{"cwd" => dir})
    assert [%{"model" => "fake/echo", "id" => id}] = req!(socket, "sessions.live")["sessions"]
    assert req!(socket, "files.read", %{"cwd" => dir, "path" => "hello.txt"})["content"] == "hi\n"

    {:ok, bad_tok} = WireClient.upgrade(port)
    hello = WireClient.hello(WireClient.challenge(bad_tok), token)
    WireClient.send_frame(bad_tok, Map.put(hello, "token", "AAAAAAAAAAAA"))
    assert {:close, 4401} = WireClient.until_close(bad_tok)

    assert stop_clean(task) == "helyx: serving on ws://127.0.0.1:#{port}\n"
    assert not File.exists?(file) and Process.whereis(hub_name) == nil
    assert {:close, _code} = WireClient.until_close(socket)
    assert CodingAgent.Telemetry.Recorder.path() == nil and File.exists?(telemetry)
    assert {:ok, {:ok, %{id: ^id}}} = Helyx.Store.with_db(sessions, &Helyx.Store.find(&1, id))
    assert_lock_free(sessions)

    # Second start spawns a fresh Hub opening the existing unified helyx.db.
    {task, %{"port" => port2, "token" => token2}} = start_serve(file)
    second_hub = Process.whereis(hub_name)
    assert is_pid(second_hub) and second_hub != first_hub
    assert %{"user" => %{"name" => "owner"}} = req!(WireClient.open(port2, token2), "hub.me")
    stop_clean(task)
  end

  test "the start and the stop run their steps in order",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    File.write!(file, "stale")

    starts = %{
      Helyx.Core => :core,
      Helyx.Hub => :hub,
      Helyx.Push => :push,
      Helyx.MobileBundle => :bundles,
      WebSocket => :transport
    }

    base = [{Lock, :remove_file, 2}, {Lock, :write_file, 3}, {Lock, :release, 1}]
    traced = [{Supervisor, :stop, 1} | base] ++ Enum.map(Map.keys(starts), &{&1, :start_link, 1})

    {p, traces} =
      calls(traced, fn ->
        {task, _info} = start_serve(file)
        p = linked()
        stop_clean(task)
        p
      end)

    stops = %{p.transport => :stop_transport, p.aux => :stop_aux, p.hub => :stop_hub}
    stops = Map.put(stops, p.core, :stop_core)

    steps =
      Enum.flat_map(traces, fn
        {:trace, _, :call, {Lock, :remove_file, [_, ^file]}} -> [:remove]
        {:trace, _, :call, {Lock, :write_file, [_, ^file, _]}} -> [:write]
        {:trace, _, :call, {Lock, :release, [_]}} -> [:release]
        {:trace, _, :call, {m, :start_link, [_]}} when is_map_key(starts, m) -> [starts[m]]
        {:trace, _, :call, {Supervisor, :stop, [pid]}} when is_map_key(stops, pid) -> [stops[pid]]
        _ -> []
      end)

    assert steps ==
             [:remove, :core, :hub, :push, :bundles, :transport, :write] ++
               [:stop_transport, :stop_aux, :stop_hub, :stop_core, :remove, :release]
  end

  test "serve runs push, mobile bundles, and notify hook without mutating :notify_hook",
       %{tmp_dir: dir, sessions: sessions, server_file: file} do
    hook_env = [url: "https://example.test/hook"]
    {push_name, bundle_name} = {Serve.push_name(), Serve.mobile_bundle_name()}
    put_env(:helyx_plugins, :notify_hook, hook_env)
    put_env(:helyx_plugins, :coordinator_hubs, %{Helyx.Core => :other_hub})
    put_env(:helyx_plugins, :notify_hook_push, :other_push)

    {task, %{"port" => port, "token" => token}} = start_serve(file)
    p = linked()
    {:links, links} = Process.info(p.push, :links)
    [tasks] = links -- [p.aux]
    assert Process.whereis(push_name) == p.push and Process.whereis(bundle_name) == p.bundles
    assert Application.get_env(:helyx_plugins, :notify_hook) == hook_env

    assert Helyx.Core.plugin_config(Helyx.Core, :coordinator_hubs) == %{
             Helyx.Core => Serve.hub_name()
           }

    assert Helyx.Core.plugin_config(Helyx.Core, :notify_hook_push) == push_name

    socket = WireClient.open(port, token)
    req!(socket, "push.register", @test_device)
    assert [%{device_id: "phone", platform: "ios"}] = Helyx.Push.list(push_name)
    assert File.exists?(Path.join([sessions, "push", "push_devices.json"]))
    req!(socket, "push.unregister", %{"device_id" => "phone"})
    assert Helyx.Push.list(push_name) == []

    assert http_get(port, "/mobile/manifest.json").status == 404
    {:ok, _entry} = publish_bundle(p.bundles, "1.0.0")
    manifest = req!(socket, "mobile.manifest", %{"platform" => "ios"})
    pubkey = Helyx.MobileBundle.public_key(p.bundles)
    assert Helyx.MobileBundle.verify_signature(manifest, "console.log(1)", pubkey)
    req!(socket, "mobile.health", %{"version" => "1.0.0", "status" => "healthy"})
    assert %{status: 200, body: body} = http_get(port, "/mobile/manifest.json")
    assert %{"version" => "1.0.0"} = JSON.decode!(body)
    assert File.exists?(Path.join([sessions, "mobile_bundles", "signing.key"]))

    refs = monitor_all([p.push, p.bundles, tasks])
    stop_clean(task)
    assert_down(refs)
    assert Process.whereis(push_name) == nil
    assert Application.get_env(:helyx_plugins, :notify_hook) == hook_env

    # Second start registers a fresh push server, loads persisted bundles, and routes Notify.
    for key <- [:notify_hook, :coordinator_hubs, :notify_hook_push],
        do: Application.delete_env(:helyx_plugins, key)

    {task, _info} = start_serve(file)
    p2 = linked()
    assert Process.whereis(push_name) == p2.push and p2.push != p.push
    assert %{active: "1.0.0"} = Helyx.MobileBundle.status(p2.bundles)
    assert Application.fetch_env(:helyx_plugins, :notify_hook) == :error
    assert Application.fetch_env(:helyx_plugins, :notify_hook_push) == :error
    assert Helyx.Core.plugin_config(Helyx.Core, :notify_hook_push) == push_name

    {:ok, session} = Helyx.Session.start(Helyx.Core, model: "fake/echo", cwd: dir)

    run_turn = fn ->
      {:ok, _, _} = Helyx.Session.subscribe(session)
      :ok = Helyx.Session.prompt(session, "ping")
      Helyx.Test.Events.collect_until(:turn_end)

      wait_until(fn ->
        Enum.any?(
          Helyx.Sessions.list_live(Helyx.Core),
          &(&1.id == session.id and &1.status == :idle)
        )
      end)
    end

    assert push_targets(run_turn) == [push_name]
    test_pid = self()

    webhook_plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:webhook_posted, JSON.decode!(body)})
      Req.Test.json(conn, %{})
    end

    user_env = Keyword.put(hook_env, :req_options, plug: webhook_plug)
    Application.put_env(:helyx_plugins, :notify_hook, user_env)
    assert push_targets(run_turn) == [push_name]
    assert_receive {:webhook_posted, %{"event" => "turn_end"}}
    assert Application.get_env(:helyx_plugins, :notify_hook) == user_env

    custom = start_supervised!({Helyx.Push, dir: Path.join(dir, "custom_push")})

    for {env, expected} <- [
          {[push: custom], [custom]},
          {nil, []},
          {Keyword.put(user_env, :push, nil), []}
        ] do
      Application.put_env(:helyx_plugins, :notify_hook, env)
      assert push_targets(run_turn) == expected, "notify_hook: #{inspect(env)}"
    end

    Application.delete_env(:helyx_plugins, :notify_hook)
    stop_clean(task)
    settle = %{session_id: "s1", turn_id: "t1", cwd: dir, stop_reason: :done}

    assert Process.whereis(push_name) == nil and
             push_targets(fn -> Helyx.Hook.Notify.before_settle(settle) end) == []
  end

  test "name collisions on Hub, Push, or MobileBundle fail startup cleanly without side effects",
       %{sessions: sessions, server_file: file} do
    for {name, prefix} <- [
          {Serve.hub_name(), "helyx: could not start the Hub: "},
          {Serve.push_name(), "helyx: could not start the push server: "},
          {Serve.mobile_bundle_name(), "helyx: could not start the mobile bundles: "}
        ] do
      holder = spawn(fn -> Process.sleep(:infinity) end)
      Process.register(holder, name)

      try do
        assert {1, "", err} = run(["--model", "fake/echo"])
        assert String.starts_with?(err, prefix), "#{inspect(name)}: #{inspect(err)}"
        assert Process.alive?(holder) and Process.whereis(name) == holder
        assert Process.whereis(Helyx.Core) == nil and not File.exists?(file)
        assert_lock_free(sessions)
        free()
      after
        Process.exit(holder, :kill)
        wait_until(fn -> Process.whereis(name) == nil end)
      end
    end
  end

  test "a second serve in the VM is refused before any step, even after the first caller ends",
       %{tmp_dir: dir, server_file: file} do
    {task, _info} = start_serve(file)
    before = File.read!(file)
    other = Path.join(dir, "other")
    Application.put_env(:coding_agent, :sessions_dir, other)

    assert run(["--host", "::1", "--port", "65535"]) ==
             {1, "", "helyx: a server runs in this VM already\n"}

    assert not File.exists?(other) and File.read!(file) == before
    # Killing the caller leaves the supervised server alive and guarding the VM.
    nil = Task.shutdown(task, :brutal_kill)

    assert Serve.run(sessions_dir: other, model: "fake/echo", ip: {127, 0, 0, 1}, port: 0) ==
             {:error, "a server runs in this VM already"}

    refute File.exists?(other)
    server = Process.whereis(Serve)
    refs = monitor_all([server])
    :ok = Task.Supervisor.terminate_child(CodingAgent.Servers, server)
    assert_down(refs)
    refute File.exists?(file)
  end

  test "a second start validates server.json and names an address only after token handshake",
       %{sessions: sessions, server_file: file} do
    with_lock(sessions, fn _lock ->
      refused = %{type: "refused", code: "protocol", server_protocol: WebSocket.protocol() + 1}

      {proof, protocol, live} =
        {fake(welcome(), "another-token"), fake(json_frame(refused)), fake(welcome())}

      for p <- [1, 65_535] do
        File.write!(file, JSON.encode!(%{address: "::1", port: p}))
        assert Serve.read_file(sessions) == {:ok, {0, 0, 0, 0, 0, 0, 0, 1}, p, nil}, "port #{p}"
        assert Serve.url({0, 0, 0, 0, 0, 0, 0, 1}, p) == "ws://[::1]:#{p}", "url #{p}"
      end

      for {label, text} <- invalid_files(live) do
        File.write!(file, text)
        assert Serve.read_file(sessions) == :error, label
      end

      write_file(file, free_port())
      task = serve([])
      # Let the second start poll the closed port first; each fake server accepts once.
      Process.sleep(300)

      for p <- [proof, protocol] do
        write_file(file, p)
        assert_receive {:hello, ^p}
      end

      json = server_json(live)
      File.write!(file, json <> String.duplicate(" ", Serve.max_file_bytes() - byte_size(json)))

      assert Task.await(task, 60_000) ==
               {1, "", "helyx: a server runs for #{sessions} at ws://127.0.0.1:#{live}\n"}

      assert_receive {:closed, ^live}
    end)
  end

  @tag :slow
  test "a second start with no valid server file gives up after the wait",
       %{sessions: sessions, server_file: file} do
    with_lock(sessions, fn _lock ->
      line = hold_line(sessions)
      live = fake(welcome())

      cases =
        invalid_files(live) ++
          [
            {"closed port", server_json(free_port())},
            {"missing token", JSON.encode!(%{address: "127.0.0.1", port: live})}
          ]

      for {label, text} <- cases do
        File.write!(file, text)
        assert run([]) == {1, "", line}, label
      end

      refute_received {:hello, ^live}
    end)
  end

  # Cited in docs/features/tui-attach.md:111.
  test "a second start takes the lock when its holder lets it go, and serves",
       %{sessions: sessions, server_file: file} do
    with_lock(sessions, fn lock ->
      {result, _traces} =
        calls([{Lock, :take, 1}], fn ->
          task = serve(["--model", "fake/echo"])

          for _ <- 1..2,
              do: assert_receive({:trace, _pid, :call, {Lock, :take, [_path]}}, @load_boot_ms)

          refute File.exists?(file)
          Lock.release(lock)
          assert %{"port" => _} = ready(file)
          stop(task)
        end)

      assert {0, "helyx: serving on ws://127.0.0.1:" <> _, _err} = result
    end)
  end

  @tag :slow
  test "a second start tries again every 100 ms, each connect within its bound",
       %{sessions: sessions, server_file: file} do
    with_lock(sessions, fn _lock ->
      line = hold_line(sessions)
      {listen, port} = listen_port(active: false)
      caller = self()
      spawn_link(fn -> close_each(listen, caller) end)
      write_file(file, port)
      assert run([]) == {1, "", line}
      :gen_tcp.close(listen)
      assert_receive {:closed_each, times}
      gaps = for [time, next] <- Enum.chunk_every(times, 2, 1, :discard), do: next - time
      assert Enum.min(gaps) >= 100 and Enum.sum(gaps) / length(gaps) <= 200
      assert length(times) in 2..50

      {mute, port} = listen_port()
      write_file(file, port)
      start = System.monotonic_time(:millisecond)
      {result, traces} = calls([{Helyx.Client.Wire, :connect, 4}], fn -> run([]) end)
      elapsed = System.monotonic_time(:millisecond) - start
      assert result == {1, "", line}

      timeouts =
        for {:trace, _, :call, {Helyx.Client.Wire, :connect, [_, ^port, _, t]}} <- traces, do: t

      assert [_ | _] = timeouts
      assert Enum.uniq(timeouts) == [5_000]
      assert elapsed >= Serve.wait_ms() and elapsed < Serve.wait_ms() + 100 + 5_000 + 1_000
      :gen_tcp.close(mute)
    end)
  end

  test "the end of the lock stops the server with 1", %{server_file: file} do
    before = Port.list()
    {task, _info} = start_serve(file)
    {:os_pid, os_pid} = Port.info(lock_port(before), :os_pid)
    {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(os_pid)])
    line = "helyx: the lock of the data folder is lost; the server stopped\n"
    assert {1, _out, ^line} = Task.await(task, 60_000)
    # Without the lock, server.json may belong to a successor so it stays.
    assert File.exists?(file)
    free()
  end

  test "startup refuses bad data folders, stale files, corrupt helyx.db, and invalid models",
       %{tmp_dir: dir} do
    hub = "could not start the Hub: helyx.db in the data folder "
    bad_model = Path.join(dir, "bad_model")
    Application.put_env(:coding_agent, :sessions_dir, bad_model)
    model_err = "could not start the agent: the model ref is not valid; use provider/model"
    assert run(["--model", "nope"]) == {1, "", "helyx: #{model_err}\n"}
    assert not File.exists?(Path.join(bad_model, "server.json")) and mode(bad_model) == 0o700
    free()

    writable_msg = &"other users can write the data folder #{&1}; run chmod go-w on it"

    cases = [
      {"mode 0720", writable_msg, &File.chmod!(&1, 0o720), :no_lock},
      {"mode 0702", writable_msg, &File.chmod!(&1, 0o702), :no_lock},
      {"readonly stale", fn _ -> "could not remove the stale server file: Permission denied" end,
       fn s ->
         File.write!(Path.join(s, "server.lock"), "")
         File.write!(Path.join(s, "server.json"), "stale")
         File.chmod!(s, 0o500)
       end, :lock_free},
      {"helyx.db dir",
       fn _ ->
         "could not start the agent: helyx.db in the data folder is not a regular file, or it cannot be made"
       end, &File.mkdir_p!(Path.join(&1, "helyx.db")), :clean},
      {"helyx.db corrupt",
       fn _ ->
         "could not start the agent: helyx.db in the data folder cannot be opened as a store"
       end, &File.write!(Path.join(&1, "helyx.db"), String.duplicate("not sqlite ", 100)),
       :clean},
      {"hub version mismatch", fn _ -> hub <> "has the version 99" end,
       fn s ->
         {:ok, store} = Helyx.Store.start_link(dir: s)
         :ok = Helyx.Store.execute(store, "INSERT INTO _helyx_meta VALUES ('hub', 99)")
         GenServer.stop(store)
       end, :clean}
    ]

    for {{label, msg, setup_fn, check}, i} <- Enum.with_index(cases) do
      s = Path.join(dir, "fail_#{i}")
      f = Path.join(s, "server.json")
      data_folder(s)
      Application.put_env(:coding_agent, :sessions_dir, s)
      setup_fn.(s)

      try do
        assert run(["--model", "fake/echo"]) == {1, "", "helyx: #{msg.(s)}\n"}, label
      after
        File.chmod(s, 0o700)
      end

      if check == :no_lock, do: refute(File.exists?(Path.join(s, "server.lock")), label)
      if check == :clean, do: refute(File.exists?(f), label)
      if check != :no_lock, do: assert_lock_free(s)
      free()
    end
  end

  @tag capture_log: true
  test "Core, Hub, aux supervisor, or transport exit stops serve with 1 and rotates tokens",
       %{sessions: sessions, server_file: file} do
    tokens =
      for part <- [:core, :hub, :aux, :transport] do
        {task, %{"token" => token}} = start_serve(file)
        p = linked()
        {:backtrace, frames} = Process.info(p.server, :backtrace)
        pids = Map.take(p, [:core, :hub, :aux, :transport])
        target = pids[part]
        refs = monitor_all(Map.values(pids) -- [target])

        {result, log} =
          with_log(fn ->
            if part == :transport,
              do: Supervisor.stop(target, :shutdown),
              else: Process.exit(target, :kill)

            Task.await(task, 60_000)
          end)

        assert {1, _out, "helyx: the server stopped: " <> _} = result
        assert_down(refs)
        refute File.exists?(file)
        assert_lock_free(sessions)
        refute_secret(frames <> log, token)
        free()
        token
      end

    assert length(tokens) == 4 and tokens == Enum.uniq(tokens)
  end

  @tag capture_log: true
  test "plugins, device_nodes startup, and isolated auxiliary service crash recovery",
       %{tmp_dir: dir, server_file: file} do
    plugins = CodingAgent.plugins()
    device_plugins = CodingAgent.plugins(device_nodes: true)

    tools = ~w(RequestSecret SessionDelegate RenderHTML Schedule ScheduleList ScheduleDelete
               SubscriptionList SubscriptionDelete)a

    for mod <- tools, do: assert(Module.concat(Helyx.Tool, mod) in plugins, inspect(mod))
    assert CodingAgent.Permissions in plugins and Helyx.Hook.Notify in plugins

    for mod <- ~w(NodeInvoke DeviceList DeviceOpen DeviceScreenshot)a do
      tool = Module.concat(CodingAgent.Tool, mod)
      refute tool in plugins, inspect(tool)
      assert tool in device_plugins, inspect(tool)
    end

    put_env(:coding_agent, :device_nodes, true)
    {task, %{"port" => port, "token" => token}} = start_serve(file)
    p = linked()

    {push_name, bundle_name, node_name} =
      {Serve.push_name(), Serve.mobile_bundle_name(), CodingAgent.Node.Registry}

    nodes = Process.whereis(node_name)
    assert is_pid(nodes)
    assert CodingAgent.Tool.NodeInvoke in Helyx.Core.plugins(Helyx.Core, Helyx.Tool)

    assert_alive = fn expected ->
      assert Process.whereis(Serve) == p.server and Process.whereis(Helyx.Core) == p.core
      assert Process.whereis(Serve.hub_name()) == p.hub and Process.alive?(p.aux)
      assert Process.alive?(p.transport)
      for {name, pid} <- expected, do: assert(Process.whereis(name) == pid, inspect(name))
    end

    socket = WireClient.open(port, token)
    %{"session" => session_id} = req!(socket, "start", %{"cwd" => dir})
    {:ok, _entry} = publish_bundle(bundle_name, "1.0.0")

    bundles2 = restart_named(bundle_name, p.bundles)
    assert_alive.(%{push_name => p.push, node_name => nodes})
    assert %{"version" => "1.0.0"} = req!(socket, "mobile.manifest", %{"platform" => "ios"})
    assert %{status: 200, body: body} = http_get(port, "/mobile/manifest.json")
    assert %{"version" => "1.0.0"} = JSON.decode!(body)

    push2 = restart_named(push_name, p.push)
    assert_alive.(%{bundle_name => bundles2, node_name => nodes})
    req!(socket, "push.register", @test_device)
    assert [%{device_id: "phone"}] = Helyx.Push.list(push_name)

    nodes2 = restart_named(node_name, nodes)
    assert_alive.(%{push_name => push2, bundle_name => bundles2})
    assert :ok = node_name.register("n1", %{name: "P", kind: :device, tools: []})
    assert [%{id: "n1"}] = node_name.list()
    assert %{"sessions" => [%{"id" => ^session_id}]} = req!(socket, "sessions.live")

    refs = monitor_all([nodes2])
    stop_clean(task)
    assert_down(refs)
  end

  @tag capture_log: true
  test "a killed serve process ends the run with 1 and frees the guard", %{server_file: file} do
    {task, _info} = start_serve(file)
    p = linked()
    refs = monitor_all([p.core, p.hub, p.push, p.transport])
    Process.exit(p.server, :kill)
    assert {1, _out, "helyx: " <> _} = Task.await(task, 60_000)
    assert_down(refs)
    assert Process.whereis(Serve.hub_name()) == nil and Process.whereis(Serve.push_name()) == nil
    free()
  end

  test "a closed output at the ready line stops the server with 1",
       %{sessions: sessions, server_file: file} do
    {:ok, closed} = StringIO.open("")
    {:ok, _} = StringIO.close(closed)

    {status, err} =
      with_io(:stderr, fn ->
        Process.group_leader(self(), closed)
        CLI.main(["serve", "--model", "fake/echo"])
      end)

    assert {status, err} == {1, "helyx: could not print the address: the output is closed\n"}
    refute File.exists?(file)
    free()
    assert_lock_free(sessions)
  end

  test "a start that fails during the write keeps the token out of every output",
       %{sessions: sessions, server_file: file} do
    data_folder(sessions)
    # Non-empty server.json.tmp blocks rename with EEXIST; trace stack dumps to prove redaction.
    File.mkdir_p!(Path.join(file <> ".tmp", "taken"))
    dump = [{:_, [], [{:message, {:process_dump}}]}]
    patterns = [{Lock, :read_answer, 2, dump, [:local]}, {:erlang, :port_command, :_, true, []}]

    {{result, traces}, log} =
      with_log(fn -> calls(patterns, fn -> run(["--model", "fake/echo"]) end) end)

    line = "helyx: could not write the server file: File exists\n"
    assert result == {1, "", line}

    commands =
      for {:trace, _, :call, {:erlang, :port_command, [_, data | _]}} <- traces,
          do: IO.iodata_to_binary(data)

    [token] =
      for <<"w", n::32, _path::binary-size(n), m::32, json::binary-size(m)>> <- commands,
          do: JSON.decode!(json)["token"]

    stacks = for {:trace, _, :call, {Lock, :read_answer, _}, stack} <- traces, do: stack
    # Require >= 3 captured dumps so the secret check cannot pass vacuously on empty data.
    assert length(stacks) >= 3
    assert [_] = Enum.filter(commands, &String.contains?(&1, token))
    refute_secret(Enum.join(stacks) <> line <> log, token)
  end

  @tag capture_log: true
  test "a port in use ends the start with 1 and leaves no file and no lock",
       %{sessions: sessions, server_file: file} do
    {listen, port} = listen_port()
    err = "helyx: could not listen on ws://127.0.0.1:#{port}: address already in use\n"
    assert run(["--model", "fake/echo", "--port", "#{port}"]) == {1, "", err}
    refute File.exists?(file)
    assert Process.whereis(Serve.hub_name()) == nil and Process.whereis(Serve.push_name()) == nil
    assert_lock_free(sessions)
    :gen_tcp.close(listen)
  end

  test "the arguments of serve are checked before any start",
       %{tmp_dir: dir, sessions: sessions} do
    public_bad =
      for v <- ~w(nope 127.0.0.1 127.0.0.1:70000 127.0.0.1:0 exa_mple.com:8443),
          do: {["serve", "--public", v], "--public takes host:port, got: #{inspect(v)}"}

    client_bad =
      for v <- ["Phone", String.duplicate("a", 65)] do
        {["pair", "--client", v],
         "--client takes 1 to 64 bytes of a-z, 0-9, and _, got: #{inspect(v)}"}
      end

    cases =
      [
        {["--port", "1"], "--port needs serve"},
        {["--host", "::1", dir], "--host needs serve"},
        {["--public", "127.0.0.1:1", dir], "--public needs serve"},
        {["--client", "phone", dir], "--client needs pair"},
        {["serve", "x"], ~s(serve takes no directory argument, got: ["x"])},
        {["serve", "--port", "65536"], "--port takes 0 to 65535, got: 65536"},
        {["serve", "--port=-1"], "--port takes 0 to 65535, got: -1"},
        {["serve", "--host", "localhost"], ~s(--host takes an IP address, got: "localhost")},
        {["serve", "--client", "phone"], "--client does not combine with serve"},
        {["serve", "--resume"], "--resume does not combine with serve"},
        {["serve", "-p", "x"], "--print does not combine with serve"},
        {["pair"], "pair needs --client name"},
        {["pair", "x"], ~s(pair takes no directory argument, got: ["x"])},
        {["pair", "--model", "fake/echo"], "--model does not combine with pair"}
      ] ++ public_bad ++ client_bad

    for {argv, text} <- cases,
        do: assert(run_cli(argv) == {1, "", "helyx: #{text}\n"}, inspect(argv))

    refute File.exists?(sessions)
  end

  test "--public starts a TLS listener, pair prints a link, and broken keys refuse start",
       %{sessions: sessions, server_file: file} do
    port = free_port({0, 0, 0, 0})
    {task, _info} = start_serve(file, ["--model", "fake/echo", "--public", "example.com:#{port}"])
    keyfile = Path.join([sessions, "tls", "key.pem"])
    assert mode(keyfile) == 0o600 and File.exists?(Path.join([sessions, "tls", "cert.pem"]))

    out = capture_io(fn -> assert CLI.main(["pair", "--client", "phone"]) == 0 end)
    assert [link, line] = String.split(out, "\n", trim: true)
    assert "helyx-pair:1:" <> encoded = link

    assert %{"a" => address, "k" => "client", "n" => "phone", "p" => pin, "t" => token} =
             JSON.decode!(Base.url_decode64!(encoded, padding: false))

    assert address == "example.com:#{port}"
    assert String.length(pin) == 43 and String.length(token) == 43
    assert line =~ "valid for 10 minutes"
    assert {:ok, %{pin: ^pin}} = Helyx.Transport.WebSocket.TLS.ensure(sessions)

    options = [:binary, {:active, false}, {:verify, :verify_none}]
    assert {:ok, socket} = :ssl.connect(~c"127.0.0.1", port, options, 5_000)
    :ssl.close(socket)

    if ipv6_loopback?() do
      assert {:ok, socket6} = :ssl.connect(~c"::1", port, options ++ [:inet6], 5_000)
      :ssl.close(socket6)
    end

    assert {0, _out, _err} = stop(task)
    free()
    # Truncating key.pem refuses a subsequent --public start naming the file.
    :ok = File.write(keyfile, binary_part(File.read!(keyfile), 0, 40))
    bad_args = ["--model", "fake/echo", "--public", "example.com:#{free_port({0, 0, 0, 0})}"]
    assert {1, "", err} = run(bad_args)
    assert err =~ keyfile and err =~ "bad_pem"
  end

  test "helyx pair with no public listener prints one line and exits 1", %{server_file: file} do
    {task, _info} = start_serve(file)
    assert {1, "", err} = run_cli(["pair", "--client", "phone"])
    assert err =~ "the server has no public listener"
    assert {0, _out, _err} = stop(task)
    free()
  end

  @tag :slow
  test "a real SIGTERM stops a serve VM with 0; a start in another VM names its address",
       %{tmp_dir: dir} do
    paths = Enum.flat_map(:code.get_path() -- [~c"."], &["-pa", List.to_string(&1)])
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

    on_exit(fn ->
      unless File.exists?(status),
        do: System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true)
    end)

    Application.put_env(:coding_agent, :sessions_dir, sessions)
    assert run([]) == {1, "", "helyx: a server runs for #{sessions} at ws://127.0.0.1:#{port}\n"}
    {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(pid)])
    wait_until(fn -> File.read(status) == {:ok, "0\n"} end, @load_boot_ms, "no status 0")
    refute File.exists?(file)
    ready_line = "helyx: serving on ws://127.0.0.1:#{port}\n"
    assert ^ready_line <> rest = File.read!(Path.join(dir, "out"))
    assert rest =~ "SIGTERM received - shutting down"
  end

  defp put_env(app, key, value) do
    prev = Application.fetch_env(app, key)
    Application.put_env(app, key, value)
    on_exit(fn -> restore_env(app, key, prev) end)
  end

  defp restore_env(app, key, {:ok, old}), do: Application.put_env(app, key, old)
  defp restore_env(app, key, :error), do: Application.delete_env(app, key)

  defp serve(args), do: Task.async(fn -> run(args) end)
  defp run(args), do: run_cli(["serve" | args])

  defp run_cli(argv) do
    {{status, out}, err} = with_io(:stderr, fn -> with_io(fn -> CLI.main(argv) end) end)
    {status, out, err}
  end

  defp start_serve(file, args \\ ["--model", "fake/echo"]) do
    task = serve(args)
    {task, ready(file)}
  end

  defp stop(task) do
    :ok = Task.Supervisor.terminate_child(CodingAgent.Servers, Process.whereis(Serve))
    Task.await(task, 60_000)
  end

  defp stop_clean(task) do
    assert {0, out, ""} = stop(task)
    free()
    out
  end

  defp req!(socket, op, params \\ %{}) do
    id = Integer.to_string(:erlang.unique_integer([:positive]))
    assert %{"ok" => true} = reply = WireClient.request(socket, id, op, params)
    reply["result"]
  end

  defp free, do: wait_until(fn -> Process.whereis(Serve) == nil end)
  defp mode(path), do: File.stat!(path).mode &&& 0o777

  defp ready(file) do
    wait_until(fn -> match?({:ok, "{" <> _}, File.read(file)) end)
    JSON.decode!(File.read!(file))
  end

  defp data_folder(sessions) do
    File.mkdir_p!(sessions)
    File.chmod!(sessions, 0o700)
  end

  defp with_lock(sessions, fun) do
    data_folder(sessions)
    {:ok, lock} = Lock.take(Path.join(sessions, "server"))

    try do
      fun.(lock)
    after
      Lock.release(lock)
    end
  end

  defp assert_lock_free(sessions) do
    assert {:ok, lock} = Lock.take(Path.join(sessions, "server"))
    Lock.release(lock)
  end

  defp monitor_all(pids), do: Enum.map(pids, &Process.monitor/1)

  defp assert_down(refs) do
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)
  end

  defp hold_line(dir) do
    "helyx: a server holds the lock of #{dir} and gave no address in #{Serve.wait_ms()} ms\n"
  end

  defp linked do
    server = Process.whereis(Serve)
    core = Process.whereis(Helyx.Core)
    supervisor = Process.whereis(CodingAgent.Servers)
    {:links, links} = Process.info(server, :links)
    others = for pid <- links, is_pid(pid), pid not in [core, supervisor], do: pid

    %{
      {Helyx.Hub.Server, :init, 1} => [hub],
      {:supervisor, Supervisor.Default, 1} => [aux],
      {:supervisor, Helyx.Transport.WebSocket.Supervisor, 1} => [transport]
    } = Enum.group_by(others, &elem(Process.info(&1, :dictionary), 1)[:"$initial_call"])

    %{
      server: server,
      core: core,
      hub: hub,
      aux: aux,
      push: Process.whereis(Serve.push_name()),
      bundles: Process.whereis(Serve.mobile_bundle_name()),
      transport: transport
    }
  end

  defp restart_named(name, pid) do
    Process.exit(pid, :kill)

    wait_until(fn ->
      next = Process.whereis(name)
      is_pid(next) and next != pid and Process.alive?(next)
    end)

    Process.whereis(name)
  end

  defp publish_bundle(target, version) do
    bundle = %{version: version, runtime_version: "0.1.0", notes: "first", platform: "all"}
    Helyx.MobileBundle.publish(target, Map.put(bundle, :bundle_binary, "console.log(1)"))
  end

  defp http_get(port, path) do
    opts = [retry: false, decode_body: false, receive_timeout: 5_000]
    Req.get!("http://127.0.0.1:#{port}" <> path, opts)
  end

  defp push_targets(fun) do
    {_, traces} = calls([{Helyx.Push, :notify, 2}], fn -> Task.await(Task.async(fun)) end)
    for {:trace, _, :call, {Helyx.Push, :notify, [target, _alert]}} <- traces, do: target
  end

  defp lock_port(before) do
    Enum.find(Port.list() -- before, fn port ->
      case Port.info(port, :name) do
        {:name, name} -> Path.basename(to_string(name)) == "helyx_lock"
        nil -> false
      end
    end)
  end

  defp server_json(p), do: JSON.encode!(%{address: "127.0.0.1", port: p, token: "the-token"})
  defp write_file(file, port), do: File.write!(file, server_json(port))
  defp ipv6_loopback?, do: match?({:ok, _ip}, :inet.getaddr(~c"::1", :inet6))
  defp json_frame(map), do: WireClient.server_frame(1, 1, JSON.encode!(map))
  defp welcome, do: json_frame(%{type: "welcome", protocol: WebSocket.protocol()})

  defp listen_port(opts \\ []) do
    {:ok, sock} = :gen_tcp.listen(0, Keyword.put_new(opts, :ip, {127, 0, 0, 1}))
    {:ok, port} = :inet.port(sock)
    {sock, port}
  end

  defp free_port(ip \\ {127, 0, 0, 1}) do
    {sock, port} = listen_port(ip: ip)
    :gen_tcp.close(sock)
    port
  end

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

  defp invalid_files(port) do
    json = server_json(port)

    [
      {"oversized", json <> String.duplicate(" ", Serve.max_file_bytes() + 1 - byte_size(json))},
      {"non-IP address", JSON.encode!(%{address: "\e[2J", port: port, token: "the-token"})},
      {"port 0", server_json(0)},
      {"port 65536", server_json(65_536)}
    ]
  end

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

  defp calls(patterns, fun) do
    specs = Enum.map(patterns, &trace_spec/1)

    for {m, f, a, spec, flags} <- specs do
      Code.ensure_loaded!(m)
      :erlang.trace_pattern({m, f, a}, spec, flags)
    end

    :erlang.trace(:new_processes, true, [:call])

    try do
      result = fun.()
      :erlang.trace(:new_processes, false, [:call])
      {result, traces()}
    after
      :erlang.trace(:new_processes, false, [:call])
      for {m, f, a, _spec, flags} <- specs, do: :erlang.trace_pattern({m, f, a}, false, flags)
    end
  end

  defp trace_spec({m, f, a}), do: {m, f, a, true, [:local]}
  defp trace_spec({_, _, _, _, _} = full), do: full

  defp traces do
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> drain()
    end
  end

  defp drain do
    receive do
      {:trace, _, _, _} = trace -> [trace | drain()]
      {:trace, _, _, _, _} = trace -> [trace | drain()]
    after
      0 -> []
    end
  end
end
