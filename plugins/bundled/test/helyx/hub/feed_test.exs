defmodule Helyx.Hub.FeedTest do
  # Hub record feed synchronization, idle-unload reload, and feed_registry recovery.
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Hub.Live
  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Test.Idle
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @server_token "the server token"
  @feed_keys [:live, :ask, :ask_end, :turn_end]

  defp serve(%{tmp_dir: dir} = context, opts \\ []) do
    {before, opts} = Keyword.pop(opts, :before, fn _ -> :ok end)
    {core_opts, hub_extra} = Keyword.pop(opts, :core, [])
    core = :"core_#{System.unique_integer([:positive])}"
    data = Path.join(dir, "data")
    File.chmod!(dir, 0o700)
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    c_opts = [name: core, plugins: [Fake, Helyx.Test.Tool.Block], sessions_dir: data] ++ core_opts
    start_supervised!({Helyx.Core, c_opts}, id: :core)
    before.(core)
    path = Path.join(dir, "hub.db")
    token = fn -> @server_token end
    hub_opts = [core: core, default_owner: "owner", path: path, server_token: token] ++ hub_extra
    hub = start_supervised!({Hub, hub_opts}, id: :hub)
    transport = start_supervised!({WebSocket, core: core, port: 0, authority: Hub.authority(hub)})
    Map.merge(context, %{core: core, hub: hub, port: WebSocket.port(transport)})
  end

  defp open(port), do: Client.open(port, @server_token)

  defp user(context, name) do
    {:ok, %{id: id}} = Hub.add_user(context.hub, name)
    {:ok, token} = Hub.create_token(context.hub, id, "laptop")
    {:ok, socket} = Client.upgrade(context.port)
    token_id = hd(String.split(token, "."))
    hello = Map.put(Client.hello(Client.challenge(socket), token), "token", token_id)
    Client.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    {id, socket}
  end

  defp req(socket, op, params), do: Client.request(socket, "r", op, params)

  defp start(socket, model \\ "fake/echo"),
    do: req(socket, "start", %{"cwd" => File.cwd!(), "model" => model})

  defp start_core(core) do
    {:ok, session} = Helyx.Sessions.start(core, cwd: File.cwd!(), model: "fake/echo")
    session
  end

  defp saved_core(core) do
    session = start_core(core)
    :ok = Helyx.Session.prompt(session, "hi")
    :ok = Helyx.Sessions.stop(session)
    session.id
  end

  defp record(socket, id) do
    %{"result" => %{"record" => record}} = req(socket, "hub.records.get", %{"session" => id})
    record
  end

  defp owner_id(hub) do
    {:ok, users} = Hub.users(hub)
    Enum.find(users, &(&1.name == "owner")).id
  end

  defp live?(hub, id), do: Live.running?(:sys.get_state(hub), id)

  defp wait_listed(socket, id) do
    Events.wait_until(fn ->
      %{"result" => %{"items" => items}} = req(socket, "hub.records.search", %{"limit" => 256})
      Enum.any?(items, &(&1["session"] == id))
    end)
  end

  defp stop_and_wait(context, id) do
    :ok = Helyx.Sessions.stop(%Helyx.Session{id: id, core: context.core})
    Events.wait_until(fn -> not live?(context.hub, id) end)
  end

  defp script_block(core) do
    holder = :"block_#{System.unique_integer([:positive])}"
    Process.register(self(), holder)
    args = %{"to" => Atom.to_string(holder)}
    call = %Helyx.Message.ToolCall{id: "b1", name: "block", arguments: args}
    :ok = Fake.script(core, "block", [[call]])
  end

  defp watching_all?(feed_name, pid) do
    keys = Registry.keys(feed_name, pid)
    Enum.all?(@feed_keys, &(&1 in keys))
  rescue
    ArgumentError -> false
  end

  defp recv_frame(socket) do
    case Client.recv(socket) do
      {:ping, _payload} -> recv_frame(socket)
      {:frame, frame} -> frame
    end
  end

  defp assert_live_and_unread(core, owner, text) do
    session = start_core(core)
    wait_listed(owner, session.id)
    :ok = Helyx.Session.prompt(session, text)

    Events.wait_until(fn ->
      match?(%{"unread" => true, "status" => "idle"}, record(owner, session.id))
    end)
  end

  test "seeds live sessions, records Core starts, scans files, and keeps user owner", context do
    before = fn core -> send(self(), {:pre, start_core(core).id, saved_core(core)}) end
    context = serve(context, before: before)
    assert_received {:pre, pre_live_id, pre_stopped_id}
    owner = open(context.port)
    post_live = start_core(context.core)

    for id <- [pre_live_id, post_live.id] do
      wait_listed(owner, id)
      assert %{"owner" => %{"name" => "owner"}, "status" => "idle"} = record(owner, id)
    end

    cwd = File.cwd!()
    %{"result" => %{"items" => saved}} = req(owner, "sessions.saved", %{"limit" => 256})
    assert %{"prompt" => "hi", "cwd" => ^cwd} = Enum.find(saved, &(&1["id"] == pre_stopped_id))
    %{"result" => %{"items" => items}} = req(owner, "hub.records.search", %{"limit" => 256})
    assert %{"title" => ""} = Enum.find(items, &(&1["session"] == pre_stopped_id))

    # Feed row and wire start race; the starting user always wins ownership.
    {ann_id, ann} = user(context, "ann")

    for _ <- 1..20 do
      %{"result" => %{"session" => id}} = start(ann)
      assert %{"owner" => %{"id" => ^ann_id}} = record(ann, id)
    end
  end

  test "a session that stops for idleness keeps its row, leaves live set, and reloads", context do
    context = serve(context, core: [idle_stop_ms: Idle.idle_ms()])
    owner = open(context.port)

    %{"result" => %{"session" => id}} = start(owner)
    Events.wait_until(fn -> not live?(context.hub, id) end)
    wait_listed(owner, id)
    assert %{"status" => "stopped"} = record(owner, id)
    assert %{"ok" => true} = req(owner, "prompt", %{"session" => id, "text" => "again"})
    assert Hub.actor(context.hub, id) == {:ok, owner_id(context.hub)}
  end

  test "live cap counts Core starts and stopped-session loads, including unrecorded files",
       context do
    before = fn core -> send(self(), {:file_only, saved_core(core)}) end
    context = serve(context, max_live_sessions: 1, before: before)
    assert_received {:file_only, file_id}
    owner = open(context.port)
    owner_id = owner_id(context.hub)

    # Text op to a stopped session with a file and no row derives default owner and loads it.
    assert %{"ok" => true} = req(owner, "prompt", %{"session" => file_id, "text" => "again"})
    assert Hub.actor(context.hub, file_id) == {:ok, owner_id}
    stop_and_wait(context, file_id)

    # A session started outside Hub via Core API counts against the default owner's cap.
    external = start_core(context.core)
    wait_listed(owner, external.id)
    assert %{"error" => %{"code" => "too_many_sessions"}} = start(owner)
    stop_and_wait(context, external.id)

    # Prompting a stopped session takes the user's live slot and binds the starter.
    script_block(context.core)
    %{"result" => %{"session" => id}} = start(owner, "fake/block")
    stop_and_wait(context, id)
    assert %{"ok" => true} = req(owner, "prompt", %{"session" => id, "text" => "again"})
    assert_receive {:blocked, ^id}
    assert live?(context.hub, id)
    assert %{"error" => %{"code" => "too_many_sessions"}} = start(owner)
    assert Hub.actor(context.hub, id) == {:ok, owner_id}
  end

  test "a prompt that meets the idle stop under a Hub loads it and sends again", context do
    context = serve(context)
    script_block(context.core)
    owner = open(context.port)

    %{"result" => %{"session" => id}} = start(owner, "fake/block")
    session = %Helyx.Session{id: id, core: context.core}
    Idle.arm_timer(session)
    pid = Helyx.Session.pid(session)
    ref = Process.monitor(pid)
    :sys.suspend(pid)
    Events.wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 1} end)

    request = Task.async(fn -> req(owner, "prompt", %{"session" => id, "text" => "again"}) end)
    Events.wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 2} end)
    :sys.resume(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :idle}}
    assert %{"ok" => true} = Task.await(request)
    assert_receive {:blocked, ^id}
  end

  test "repairs dropped feed notices, feed_registry restarts, and partition crashes", context do
    context = serve(context)
    owner = open(context.port)
    hub = context.hub
    %{feed: counter} = :sys.get_state(hub)

    # Overflow Hub mailbox so the feed drops the notice; :wake_poll repairs live state.
    :ok = :sys.suspend(hub)
    for _ <- 1..Helyx.Sessions.max_feed_queue(), do: send(hub, :filler)
    dropped_session = start_core(context.core)
    Events.wait_until(fn -> Helyx.Sessions.dropped(counter) > 0 end)
    :ok = :sys.resume(hub)
    refute live?(hub, dropped_session.id)

    send(hub, :wake_poll)
    Events.wait_until(fn -> live?(hub, dropped_session.id) end)
    wait_listed(owner, dropped_session.id)

    # Restarting feed_registry re-watches, syncs outage sessions, and refreshes subscribers.
    sub = open(context.port)
    assert %{"ok" => true} = req(sub, "records.subscribe", %{})
    feed_name = Helyx.Core.feed_registry(context.core)
    old_pid = Process.whereis(feed_name)
    assert is_pid(old_pid)
    assert :ok = Supervisor.terminate_child(context.core, feed_name)
    assert {:ok, _} = Hub.users(hub)

    :ok = :sys.suspend(hub)

    during =
      try do
        assert {:ok, new_pid} = Supervisor.restart_child(context.core, feed_name)
        assert new_pid != old_pid
        refute watching_all?(feed_name, hub)
        start_core(context.core)
      after
        :ok = :sys.resume(hub)
      end

    Events.wait_until(fn -> watching_all?(feed_name, hub) end)
    assert %{"type" => "records"} = recv_frame(sub)
    wait_listed(owner, during.id)
    assert %{"owner" => %{"name" => "owner"}, "status" => "idle"} = record(owner, during.id)
    assert_live_and_unread(context.core, owner, "after restart")

    # Also re-watches when a feed_registry partition worker crashes.
    [{_, old_part_pid, :worker, _}] = Supervisor.which_children(Process.whereis(feed_name))
    Process.exit(old_part_pid, :kill)

    Events.wait_until(fn ->
      match?(
        [{_, pid, :worker, _}] when is_pid(pid) and pid != old_part_pid,
        Supervisor.which_children(Process.whereis(feed_name))
      ) and watching_all?(feed_name, hub)
    end)

    assert_live_and_unread(context.core, owner, "after partition crash")
  end
end
