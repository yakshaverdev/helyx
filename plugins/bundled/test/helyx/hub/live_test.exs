defmodule Helyx.Hub.LiveTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Hub.Live
  alias Helyx.Hub.Store.SQLite
  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir
  @server_token "the server token"

  defp serve(%{tmp_dir: dir}, cap, before \\ fn _ -> :ok end) do
    core = :"core_#{System.unique_integer([:positive])}"
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    for d <- [dir, data], do: File.chmod!(d, 0o700)
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)
    before.(core)

    opts = [
      core: core,
      default_owner: "owner",
      server_token: fn -> @server_token end,
      max_live_sessions: cap
    ]

    hub = start_supervised!({Hub, opts}, id: :hub)
    ws = start_supervised!({WebSocket, core: core, port: 0, authority: Hub.authority(hub)})
    %{hub: hub, port: WebSocket.port(ws), core: core, tmp_dir: dir}
  end

  defp open(port, token \\ nil) do
    {:ok, socket} = Client.upgrade(port)
    nonce = Client.challenge(socket)
    hello = Client.hello(nonce, token || @server_token)
    hello = if token, do: Map.put(hello, "token", hd(String.split(token, "."))), else: hello
    Client.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    socket
  end

  defp user(ctx, name) do
    {:ok, %{id: id}} = Hub.add_user(ctx.hub, name)
    {:ok, token} = Hub.create_token(ctx.hub, id, "laptop")
    open(ctx.port, token)
  end

  defp req(socket, id \\ "r", op, params), do: Client.request(socket, id, op, params)
  defp resume(socket, params), do: req(socket, "resume", params)

  defp start(socket, model \\ "fake/echo"),
    do: req(socket, "start", %{"cwd" => File.cwd!(), "model" => model})

  defp live?(hub, id), do: Live.running?(:sys.get_state(hub), id)

  defp stop_and_wait(socket, hub, id) do
    %{"ok" => true} = req(socket, "stop", %{"session" => id})
    Events.wait_until(fn -> not live?(hub, id) end)
  end

  defp set_active_at(hub, id, at) do
    %{db: %{db: db}} = :sys.get_state(hub)
    sql = "UPDATE sessions SET updated_at = #{at} WHERE id = '#{id}'"
    :ok = Exqlite.Sqlite3.execute(db, sql)
  end

  defp stored_active_at(socket, id) do
    %{"result" => %{"items" => items}} = req(socket, "sessions.saved", %{"limit" => 256})
    Enum.find_value(items, &(&1["id"] == id && &1["mtime"]))
  end

  defp sleeper, do: spawn_link(fn -> Process.sleep(:infinity) end)

  test "per-user cap, pre-existing Core sessions, and failed start release", ctx do
    ctx =
      serve(ctx, 2, fn core ->
        {:ok, _} = Helyx.Sessions.start(core, cwd: File.cwd!(), model: "fake/echo")
      end)

    # Pre-existing Core session counts toward the default owner's cap of 2.
    owner = open(ctx.port)
    assert %{"ok" => true} = start(owner)
    assert %{"error" => %{"code" => "too_many_sessions"}} = start(owner)

    # Another user has an independent cap; a failed Core start frees the last slot immediately.
    ann = user(ctx, "ann")
    %{"result" => %{"session" => first}} = start(ann)
    assert %{"ok" => false} = start(ann, "nope/none")
    %{"result" => %{"session" => _second}} = start(ann)
    assert %{"error" => %{"code" => "too_many_sessions"}} = start(ann)

    # Resuming a running session needs no slot; stopping frees its slot.
    assert %{"result" => %{"session" => ^first}} = resume(ann, %{"id" => first})
    stop_and_wait(ann, ctx.hub, first)
    assert %{"ok" => true} = start(ann)
  end

  test "two concurrent starts at the last slot: exactly one succeeds", ctx do
    ctx = serve(ctx, 1)
    ann = user(ctx, "ann")
    :sys.get_state(ctx.hub)
    :erlang.suspend_process(ctx.hub)
    params = %{"cwd" => File.cwd!(), "model" => "fake/echo"}
    for id <- ~w(a b), do: Client.send_request(ann, id, "start", params)

    Events.wait_until(fn ->
      Process.info(ctx.hub, :message_queue_len) == {:message_queue_len, 2}
    end)

    :erlang.resume_process(ctx.hub)
    answers = replies(ann, ~w(a b), [])
    assert Enum.count(answers, & &1["ok"]) == 1
    assert Enum.count(answers, &(&1["error"]["code"] == "too_many_sessions")) == 1
  end

  test "resume at cap mutates nothing and attaches running or external folder sessions", ctx do
    ctx = serve(ctx, 1)
    cwd = File.cwd!()
    owner = open(ctx.port)
    %{"result" => %{"session" => first}} = start(owner)
    %{"ok" => true} = req(owner, "prompt", %{"session" => first, "text" => "hi"})
    %{"ok" => true} = req(owner, "hub.records.update", %{"session" => first, "title" => "t"})
    stop_and_wait(owner, ctx.hub, first)

    %{"result" => %{"session" => second}} = start(owner)
    %{"ok" => true} = req(owner, "prompt", %{"session" => second, "text" => "hi"})
    set_active_at(ctx.hub, first, 1)
    assert %{"error" => %{"code" => "too_many_sessions"}} = resume(owner, %{"id" => first})
    assert stored_active_at(owner, first) == 1

    # Folder resume attaches to running newest record without a slot or touching first.
    assert %{"result" => %{"session" => ^second}} = resume(owner, %{"cwd" => cwd})
    assert stored_active_at(owner, first) == 1

    # Folder resume refused when newest record is stopped and cap is full.
    stop_and_wait(owner, ctx.hub, second)
    %{"result" => %{"session" => third}} = start(owner)
    %{"ok" => true} = req(owner, "prompt", %{"session" => third, "text" => "hi"})
    set_active_at(ctx.hub, second, 9_999_999_999)
    assert %{"error" => %{"code" => "too_many_sessions"}} = resume(owner, %{"cwd" => cwd})
    assert stored_active_at(owner, second) == 9_999_999_999
    assert live?(ctx.hub, third)
    refute live?(ctx.hub, second)

    # Folder resume attaches to a session running outside Hub's live set.
    folder = Path.join(ctx.tmp_dir, "elsewhere")
    File.mkdir_p!(folder)
    {:ok, other} = Helyx.Sessions.start(ctx.core, cwd: folder, model: "fake/echo")
    :ok = Helyx.Session.prompt(other, "hi")
    store = Helyx.Core.store(ctx.core)

    Events.wait_until(fn ->
      match?({:ok, [_ | _]}, Helyx.Store.list_entries(store, session_id: other.id))
    end)

    other_id = other.id
    assert %{"result" => %{"session" => ^other_id}} = resume(owner, %{"cwd" => folder})

    # Unpersisted in-memory sessions (Session.start without sessions_dir) do not consume the
    # default owner's Hub live cap or wedge them out of starting a persisted session.
    stop_and_wait(owner, ctx.hub, third)
    stop_and_wait(owner, ctx.hub, other_id)
    {:ok, mem} = Helyx.Session.start(ctx.core, model: "fake/echo")
    Events.wait_until(fn -> live?(ctx.hub, mem.id) end)
    assert %{"ok" => true} = start(owner)
    :ok = Helyx.Sessions.stop(mem)
  end

  test "Live tracks reservations, timer/:DOWN release, pid replacement, and starter ownership",
       %{tmp_dir: dir} do
    path = Path.join(dir, "helyx.db")
    {:ok, cdb, cstmts} = Helyx.Store.Sqlite.open_and_prepare(path)
    :ok = Helyx.Store.Sqlite.release_and_close(cdb, cstmts)
    {:ok, db} = SQLite.open(path: path)
    :ok = SQLite.add_user(db, %{id: "owner", name: "owner", created_at: 1}, 64, :infinity)
    on_exit(fn -> SQLite.close(db) end)
    state = Live.init(%{store: SQLite, db: db, default_owner_id: "owner", max_live: 1})

    caller = spawn(fn -> Process.sleep(:infinity) end)
    {old, new, other} = {sleeper(), sleeper(), sleeper()}

    {:ok, state} = Live.reserve(state, "owner", caller, false)
    assert Live.reserve(state, "owner", other, false) == {:error, :too_many_sessions}
    %{monitor: monitor} = state.reserved[caller]
    assert Live.expired(state, caller, make_ref()) == state
    state = Live.expired(state, caller, monitor)
    assert state.reserved == %{}

    {:ok, state} = Live.reserve(state, "owner", caller, false)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ref, :process, ^caller, _}
    state = Live.down(state, ref, caller)
    assert {:ok, _} = Live.reserve(state, "owner", other, false)

    # Duplicate pending child IDs are rejected for all callers without disturbing the holder.
    multi = Live.init(%{store: SQLite, db: db, default_owner_id: "owner", max_live: 4})
    {:ok, multi} = Live.reserve(multi, "ann", old, true, "CHILD1xxxxxx")
    assert Live.reserve(multi, "bob", new, true, "CHILD1xxxxxx") == {:error, :eexist}
    assert Live.reserve(multi, "owner", other, false, "CHILD1xxxxxx") == {:error, :eexist}
    assert Live.pending?(multi, "CHILD1xxxxxx")
    multi = Live.release(multi, new)
    assert Live.pending?(multi, "CHILD1xxxxxx")
    multi = Live.release(multi, old)
    refute Live.pending?(multi, "CHILD1xxxxxx")

    state = state |> Live.watch("s1", old, "idle") |> Live.started(self(), "s1", new, "owner")
    assert Map.values(state.live) == [{"s1", new, "idle"}]
    assert Live.status(state, "s1") == "idle"
    assert Live.status(state, "other") == "stopped"
    {:monitors, monitors} = Process.info(self(), :monitors)
    assert {:process, new} in monitors
    refute {:process, old} in monitors

    running = Live.watch(state, "s1", new, "running")

    assert {Live.starter(running, "s1"), Map.values(running.live)} ==
             {"owner", [{"s1", new, "running"}]}

    replaced = Live.watch(state, "s1", other, "idle")

    assert {Live.starter(replaced, "s1"), Map.values(replaced.live)} ==
             {nil, [{"s1", other, "idle"}]}
  end

  defp replies(_socket, [], acc), do: acc

  defp replies(socket, ids, acc) do
    case Client.recv(socket) do
      {:frame, %{"type" => "res", "id" => id} = res} ->
        replies(socket, List.delete(ids, id), [res | acc])

      _other ->
        replies(socket, ids, acc)
    end
  end
end
