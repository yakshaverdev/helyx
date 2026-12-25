defmodule Helyx.Hub.RecordsFeedTest do
  # The records feed of a user over the wire (`docs/features/live-records.md`):
  # initial reply, live changes, waiting asks, cross-user isolation, subscription
  # lifecycle, feed drop repair, Hub restarts, and silent in-flight starts.
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Hub.Live
  alias Helyx.Hub.RecordFeed
  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Test.Events
  alias Helyx.Test.HubWake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Tool.Question
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @server_token "the server token"
  @question_args %{
    "questions" => [
      %{
        "question" => "Which one?",
        "header" => "Pick",
        "options" => [
          %{"label" => "a", "description" => "it"},
          %{"label" => "b", "description" => "it"}
        ]
      }
    ]
  }

  defp serve(%{tmp_dir: dir} = context, opts \\ [], before \\ fn _context -> :ok end) do
    core = :"core_#{System.unique_integer([:positive])}"
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    Enum.each([dir, data], &File.chmod!(&1, 0o700))

    start_supervised!(
      {Helyx.Core,
       name: core, plugins: [Fake, Question, Helyx.Test.Tool.Block], sessions_dir: data},
      id: :core
    )

    context = Map.merge(context, %{core: core, data: data})
    before.(context)

    hub = start_supervised!(Supervisor.child_spec({Hub, hub_opts(context, opts)}, id: :hub))
    auth = Hub.authority(Keyword.get(opts, :name, hub))
    ws = start_supervised!({WebSocket, core: core, port: 0, authority: auth})
    Map.merge(context, %{hub: hub, port: WebSocket.port(ws)})
  end

  defp hub_opts(context, opts) do
    [
      core: context.core,
      default_owner: "owner",
      server_token: fn -> @server_token end
    ] ++ opts
  end

  defp hub_state(hub), do: :sys.get_state(hub)

  defp open(port, token \\ nil) do
    {:ok, socket} = Client.upgrade(port)
    nonce = Client.challenge(socket)

    hello =
      if token,
        do: Map.put(Client.hello(nonce, token), "token", hd(String.split(token, "."))),
        else: Client.hello(nonce, @server_token)

    Client.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    socket
  end

  defp user(context, name) do
    {:ok, %{id: id}} = Hub.add_user(context.hub, name)
    {:ok, token} = Hub.create_token(context.hub, id, "laptop")
    {id, token, open(context.port, token)}
  end

  defp req(socket, op, params), do: Client.request(socket, "r", op, params)
  defp ok!(socket, op, params), do: %{"ok" => true} = req(socket, op, params)

  defp start(socket, cwd \\ File.cwd!()) do
    %{"result" => %{"session" => id}} =
      req(socket, "start", %{"cwd" => cwd, "model" => "fake/echo"})

    id
  end

  defp start_core(context, model \\ "fake/echo") do
    {:ok, session} = Helyx.Sessions.start(context.core, cwd: File.cwd!(), model: model)
    session
  end

  defp subscribe(socket) do
    %{"result" => %{"records" => records, "more" => more}} =
      req(socket, "records.subscribe", %{})

    {records, more}
  end

  defp poll(hub), do: send(hub, :wake_poll)
  defp ids(records), do: Enum.map(records, & &1["session"])

  defp next_change(socket) do
    case Client.recv(socket) do
      {:frame, %{"type" => "record", "change" => change}} -> change
      {:frame, %{"type" => "records"} = frame} -> frame
      {:ping, _payload} -> next_change(socket)
      other -> flunk("an unexpected frame: #{inspect(other)}")
    end
  end

  defp wait_record(socket, id, done? \\ nil) do
    frame = next_change(socket)
    if matches_frame?(frame, id, done?), do: frame, else: wait_record(socket, id, done?)
  end

  defp matches_frame?(%{"record" => %{"session" => id} = rec}, id, done?),
    do: is_nil(done?) or done?.(rec)

  defp matches_frame?(%{"session" => id}, id, nil), do: true

  defp matches_frame?(%{"records" => records}, id, done?),
    do: Enum.any?(records, &(&1["session"] == id and (is_nil(done?) or done?.(&1))))

  defp matches_frame?(_other, _id, _done?), do: false

  defp next_full(socket) do
    case next_change(socket) do
      %{"records" => _records} = full -> full
      _change -> next_full(socket)
    end
  end

  defp assert_marker(socket) do
    Client.send_request(socket, "marker", "sessions.live", %{})
    assert {:frame, %{"type" => "res", "id" => "marker"}} = Client.recv(socket)
  end

  defp start_waiting_ask(context) do
    model = "q_#{System.unique_integer([:positive])}"
    call = %Helyx.Message.ToolCall{id: "q1", name: "question", arguments: @question_args}
    :ok = Fake.script(context.core, model, [[call], ["Done."]])
    session = start_core(context, "fake/#{model}")
    {:ok, _snapshot, _ref} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "go")
    {session, collect_event(session.id, :ask).data.ask_id}
  end

  defp answer_ask(session, ask_id),
    do: :ok = Session.answer(session, ask_id, %{"answers" => [%{"selected" => ["a"]}]})

  defp collect_event(session_id, type) do
    receive do
      {:helyx_event, %Helyx.Event{session_id: ^session_id, type: ^type} = event} -> event
      {:helyx_event, _event} -> collect_event(session_id, type)
    after
      Events.wait_ms() -> flunk("no #{type} event for #{session_id}")
    end
  end

  defp ask_open?(state, session_id, ask_id),
    do: MapSet.member?(Map.get(state.asks, session_id, MapSet.new()), ask_id)

  defp live_pid(hub, id) do
    Enum.find_value(hub_state(hub).live, fn {_ref, {session_id, pid, _status}} ->
      if session_id == id, do: pid
    end)
  end

  defp ensure_resumed(pid) do
    on_exit(fn ->
      try do
        :erlang.resume_process(pid)
      catch
        _, _ -> :ok
      end
    end)
  end

  defp with_dropped_feed(hub, fun) do
    :ok = :sys.suspend(hub)

    try do
      for _ <- 1..Helyx.Sessions.max_feed_queue(), do: send(hub, :filler)
      fun.()
    after
      :ok = :sys.resume(hub)
    end
  end

  defp place(context, ann_id),
    do: Hub.call(context.hub, {:start, %{user: ann_id, token: nil}, byte_size(File.cwd!())})

  defp pending_session(context, id) do
    {:ok, session} =
      Helyx.Sessions.start(context.core, id: id, cwd: File.cwd!(), model: "fake/echo")

    Events.wait_until(fn -> Live.running?(hub_state(context.hub), session.id) end)
    session
  end

  defp reserve_place(:down, context, ann_id) do
    parent = self()

    starter =
      spawn_link(fn ->
        {:ok, id} = place(context, ann_id)
        send(parent, {:placed, id})

        receive do
          :die -> :ok
        end
      end)

    assert_receive {:placed, id}
    {id, fn -> send(starter, :die) end}
  end

  defp reserve_place(kind, context, ann_id) do
    {:ok, id} = place(context, ann_id)

    clear =
      case kind do
        :release ->
          fn -> assert Hub.call(context.hub, :release) == :ok, "release: call failed" end

        :expired ->
          monitor = Map.fetch!(hub_state(context.hub).reserved, self()).monitor
          fn -> send(context.hub, {:place_expired, self(), monitor}) end
      end

    {id, clear}
  end

  test "initial subscribe, ordering, live updates, delete, get, project delete, and resume",
       context do
    context = serve(context)
    owner = open(context.port)
    feed = open(context.port)
    assert {[], false} = subscribe(feed)

    first = start(owner)
    poll(context.hub)

    assert %{"kind" => kind, "record" => %{"session" => ^first, "status" => "idle"}} =
             wait_record(feed, first)

    assert kind in ["new", "changed"]

    second = start(owner)
    poll(context.hub)
    {records, false} = subscribe(open(context.port))

    order = Enum.sort_by(records, &{&1["status"] != "waiting", -&1["active_at"], &1["session"]})
    assert ids(records) == ids(order)
    assert Enum.sort(ids(records)) == Enum.sort([first, second])

    rec = Enum.find(records, &(&1["session"] == first))
    assert %{"owner" => %{"name" => "owner"}, "model" => "fake/echo", "status" => "idle"} = rec
    assert %{"parent" => nil, "project" => nil} = rec
    assert rec["cwd"] == File.cwd!()

    updates = [
      {"prompt", %{"text" => "hello there"},
       &(&1["prompt"] == "hello there" and is_integer(&1["active_at"]))},
      {"set_model", %{"model" => "fake/system"}, &(&1["model"] == "fake/system")},
      {"stop", %{}, &(&1["status"] == "stopped")}
    ]

    for {op, params, check} <- updates do
      assert req(owner, op, Map.put(params, "session", first))["ok"] == true, op
      poll(context.hub)
      _ = wait_record(feed, first, check)
    end

    ok!(owner, "hub.records.update", %{"session" => first, "title" => "custom"})
    poll(context.hub)
    _ = wait_record(feed, first, &(&1["title"] == "custom"))

    ok!(owner, "hub.records.delete", %{"session" => first})
    poll(context.hub)

    assert %{"kind" => "changed", "record" => %{"session" => ^first, "title" => ""}} =
             wait_record(feed, first, &(&1["title"] == ""))

    %{"result" => %{"project" => %{"id" => project}}} =
      req(owner, "hub.projects.create", %{"name" => "work"})

    ok!(owner, "hub.records.update", %{"session" => second, "project" => project})
    ok!(owner, "hub.projects.delete", %{"project" => project})
    poll(context.hub)
    assert %{"records" => refreshed} = next_full(feed)
    assert %{"project" => nil} = Enum.find(refreshed, &(&1["session"] == second))
    :gen_tcp.close(feed)

    folder = Path.join(context.tmp_dir, "folder")
    File.mkdir_p!(folder)
    [a, b] = [start(owner, folder), start(owner, folder)]

    for {id, text} <- [{a, "a"}, {b, "b"}] do
      ok!(owner, "prompt", %{"session" => id, "text" => text})
      ok!(owner, "stop", %{"session" => id})
    end

    %{"result" => %{"session" => resumed}} = req(owner, "resume", %{"cwd" => folder})
    assert resumed in [a, b]
  end

  test "no-subscriber silence, subscription lifecycle, close cleanup, and token revocation",
       context do
    context = serve(context)
    assert hub_state(context.hub).records == %{}

    normal = start_core(context)
    poll(context.hub)
    Events.wait_until(fn -> Live.running?(hub_state(context.hub), normal.id) end)
    assert hub_state(context.hub).records == %{}

    {ann_id, token, ann} = user(context, "ann")
    {:ok, pending_id} = place(context, ann_id)
    pending = pending_session(context, pending_id)

    owner = open(context.port)
    {records, false} = subscribe(owner)
    assert normal.id in ids(records)
    refute pending.id in ids(records)

    # Pending non-default starts are hidden across search, get, and sessions.live too.
    assert %{"result" => %{"items" => items}} = req(owner, "hub.records.search", %{})
    refute Enum.any?(items, &(&1["session"] == pending.id))

    assert %{"error" => %{"code" => "session_not_found"}} =
             req(owner, "hub.records.get", %{"session" => pending.id})

    assert %{"result" => %{"sessions" => live_items}} = req(owner, "sessions.live", %{})
    refute Enum.any?(live_items, &(&1["id"] == pending.id))

    assert %{"error" => %{"code" => "too_many_subscriptions"}} =
             req(owner, "records.subscribe", %{})

    assert %{"ok" => true, "result" => %{}} = req(owner, "records.unsubscribe", %{})
    assert %{"error" => %{"code" => "unknown_sub"}} = req(owner, "records.unsubscribe", %{})
    assert {_records, false} = subscribe(owner)

    :ok = :gen_tcp.close(owner)
    Events.wait_until(fn -> hub_state(context.hub).records == %{} end)

    assert {[], false} = subscribe(ann)
    token_id = token |> String.split(".") |> hd()
    :ok = Hub.revoke_token(context.hub, token_id)
    assert {:close, 4403} = Client.until_close(ann)
  end

  test "cross-user isolation: another user's starts, prompts, and deletes never leak", context do
    context = serve(context)
    owner = open(context.port)
    {_bob, _bob_token, bob} = user(context, "bob")
    {ann_id, _ann_token, ann} = user(context, "ann")
    assert {[], false} = subscribe(owner)
    assert {[], false} = subscribe(bob)

    # Twenty starts exercise the Live-vs-started race in both orders.
    id = List.last(for _ <- 1..20, do: start(ann))

    assert %{"result" => %{"record" => %{"owner" => %{"id" => ^ann_id}}}} =
             req(ann, "hub.records.get", %{"session" => id})

    poll(context.hub)
    for s <- [owner, bob], do: assert_marker(s)

    ok!(ann, "prompt", %{"session" => id, "text" => "hello"})
    ok!(ann, "stop", %{"session" => id})
    poll(context.hub)
    assert {[], false} = subscribe(open(context.port))

    ok!(ann, "hub.records.delete", %{"session" => id})
    poll(context.hub)

    # Deleting ann's record hands the session back to default owner; bob still sees nothing.
    assert_marker(bob)
    assert %{"kind" => "changed", "record" => %{"session" => ^id}} = wait_record(owner, id)

    # Removing a user refreshes default owner's feed with that user's remaining sessions.
    kept_id = start(ann)
    assert :ok = Hub.remove_user(context.hub, ann_id)
    assert %{"records" => rows} = next_full(owner)
    assert kept_id in ids(rows)
  end

  test "feed pushes Turn 1 prompt while a tool blocks the turn", context do
    context = serve(context)
    holder = :"block_#{System.unique_integer([:positive])}"
    Process.register(self(), holder)

    call = %Helyx.Message.ToolCall{
      id: "b1",
      name: "block",
      arguments: %{"to" => Atom.to_string(holder)}
    }

    :ok = Fake.script(context.core, "block", [[call]])

    feed = open(context.port)
    owner = open(context.port)
    {[], false} = subscribe(feed)

    %{"result" => %{"session" => id}} =
      req(owner, "start", %{"cwd" => File.cwd!(), "model" => "fake/block"})

    _ = wait_record(feed, id)

    ok!(owner, "prompt", %{"session" => id, "text" => "turn one title"})
    assert_receive {:blocked, ^id}
    change = wait_record(feed, id, &(&1["prompt"] == "turn one title"))
    assert get_in(change, ["record", "status"]) == "running"
    assert get_in(change, ["record", "prompt"]) == "turn one title"
  end

  test "the first reply keeps a live record beside a full page", context do
    context = serve(context)
    state = hub_state(context.hub)
    session = start_core(context)
    Events.wait_until(fn -> Live.running?(hub_state(context.hub), session.id) end)

    :ok =
      Exqlite.Sqlite3.execute(
        state.db.db,
        "UPDATE sessions SET updated_at = 0 WHERE id = '#{session.id}'"
      )

    :ok = Exqlite.Sqlite3.execute(state.db.db, "BEGIN")

    for n <- 1..300 do
      sql =
        "INSERT INTO sessions (id, cwd, model, created_at, updated_at) " <>
          "VALUES ('r#{n}', '/w', 'fake/echo', #{n}, #{n})"

      :ok = Exqlite.Sqlite3.execute(state.db.db, sql)
    end

    :ok = Exqlite.Sqlite3.execute(state.db.db, "COMMIT")

    {records, true} = subscribe(open(context.port))
    assert session.id in ids(records)
    assert length(records) == RecordFeed.page() + 1
  end

  test "a wake-up that the session took moves its record", context do
    context = HubWake.serve(context, server_token: fn -> @server_token end)
    feed = open(context.port)
    {[], false} = subscribe(feed)

    {:ok, session} =
      Helyx.Sessions.start(context.core,
        cwd: File.cwd!(),
        model: "fake/echo",
        permission_mode: :supervised
      )

    _schedule = HubWake.due(context, context.owner, session.id)
    poll(context.hub)
    _ = wait_record(feed, session.id, &(&1["prompt"] == "wake up"))
  end

  test "waiting asks sort first, survive Hub restart with records_end, and clear on answer",
       context do
    hub_name = :"hub_#{System.unique_integer([:positive])}"
    context = serve(context, name: hub_name)
    owner = open(context.port)
    {[], false} = subscribe(owner)

    {session, ask_id} = start_waiting_ask(context)
    poll(context.hub)
    _ = wait_record(owner, session.id, &(&1["status"] == "waiting"))

    assert %{"result" => %{"record" => %{"status" => "waiting"}}} =
             req(owner, "hub.records.get", %{"session" => session.id})

    stop_supervised!(:hub)
    assert {:frame, %{"type" => "records_end"}} = Client.recv(owner)

    spec = Supervisor.child_spec({Hub, hub_opts(context, name: hub_name)}, id: :hub)
    hub = start_supervised!(spec)

    Events.wait_until(fn -> Live.status(hub_state(hub), session.id) == "waiting" end)

    {records, false} = subscribe(owner)
    assert %{"status" => "waiting"} = Enum.find(records, &(&1["session"] == session.id))

    newer = start(owner)
    poll(hub)
    {ordered, false} = subscribe(open(context.port))
    assert hd(ordered)["session"] == session.id
    assert newer in ids(ordered)

    answer_ask(session, ask_id)
    poll(hub)
    _ = wait_record(owner, session.id, &(&1["status"] != "waiting"))
    _ = collect_event(session.id, :turn_end)
  end

  test "a Hub starting with a waiting ask syncs without blocking on a stuck session", context do
    context =
      serve(context, [], fn context ->
        {question, ask_id} = start_waiting_ask(context)
        stuck = start_core(context)
        stuck_pid = Session.pid(stuck)
        :erlang.suspend_process(stuck_pid)
        send(self(), {:asks, question.id, ask_id, stuck.id, stuck_pid})
      end)

    assert_received {:asks, question_id, ask_id, stuck_id, stuck_pid}
    ensure_resumed(stuck_pid)

    Events.wait_until(fn ->
      state = hub_state(context.hub)
      Live.status(state, question_id) == "waiting" and ask_open?(state, question_id, ask_id)
    end)

    assert {:ok, _users} = Hub.users(context.hub)
    true = :erlang.resume_process(stuck_pid)
    Events.wait_until(fn -> Live.running?(hub_state(context.hub), stuck_id) end)
  end

  test "feed drops are repaired at next poll for waiting, stale-ask, and unknown sessions",
       context do
    context = serve(context)
    owner = open(context.port)
    {[], false} = subscribe(owner)

    {kept, kept_ask} = start_waiting_ask(context)
    {stale, stale_ask} = start_waiting_ask(context)
    poll(context.hub)
    _ = wait_record(owner, kept.id, &(&1["status"] == "waiting"))
    Events.wait_until(fn -> ask_open?(hub_state(context.hub), stale.id, stale_ask) end)

    counter = hub_state(context.hub).feed

    {unknown_idle, unknown_done, done_ask} =
      with_dropped_feed(context.hub, fn ->
        unknown_idle = start_core(context)
        answer_ask(stale, stale_ask)
        _ = collect_event(stale.id, :turn_end)

        {unknown_done, done_ask} = start_waiting_ask(context)
        answer_ask(unknown_done, done_ask)
        _ = collect_event(unknown_done.id, :turn_end)

        Events.wait_until(fn -> Helyx.Sessions.dropped(counter) > 0 end)
        pre = hub_state(context.hub)
        refute Live.running?(pre, unknown_idle.id)
        refute Live.running?(pre, unknown_done.id)
        assert Live.status(pre, stale.id) == "waiting"
        {unknown_idle, unknown_done, done_ask}
      end)

    poll(context.hub)

    Events.wait_until(fn ->
      state = hub_state(context.hub)

      Live.running?(state, unknown_idle.id) and Live.running?(state, unknown_done.id) and
        Live.status(state, stale.id) != "waiting"
    end)

    state = hub_state(context.hub)

    for {label, id, ask_id, waiting?} <- [
          {"kept", kept.id, kept_ask, true},
          {"stale", stale.id, stale_ask, false},
          {"unknown_done", unknown_done.id, done_ask, false}
        ] do
      waiting_now? = Live.status(state, id) == "waiting"
      assert Live.running?(state, id), "#{label}: running"
      assert waiting_now? == waiting?, "#{label}: waiting status"
      assert ask_open?(state, id, ask_id) == waiting?, "#{label}: ask_open"
    end

    {records, _more} = subscribe(open(context.port))
    by_id = Map.new(records, &{&1["session"], &1})
    assert %{"status" => "waiting"} = by_id[kept.id]
    assert Map.has_key?(by_id, unknown_idle.id)
    assert %{"status" => done_status} = by_id[unknown_done.id]
    assert done_status != "waiting"
  end

  test "ignores asks for non-live sessions and stale Sync from dead processes", context do
    context = serve(context)
    missing = "none_#{System.unique_integer([:positive])}"

    event = %Helyx.Event{
      type: :ask,
      session_id: missing,
      instance_id: "i",
      turn_id: "t",
      seq: 1,
      data: %{ask_id: "a1"}
    }

    send(context.hub, {:helyx_feed, self(), event})
    refute ask_open?(hub_state(context.hub), missing, "a1")

    owner = open(context.port)
    id = start(owner)
    old_pid = Session.pid(%Session{id: id, core: context.core})
    ok!(owner, "stop", %{"session" => id})
    %{"result" => %{"session" => ^id}} = req(owner, "resume", %{"id" => id})
    new_pid = Session.pid(%Session{id: id, core: context.core})
    assert new_pid != old_pid
    Events.wait_until(fn -> live_pid(context.hub, id) == new_pid end)

    old = %Helyx.Sessions.Sync{
      live: %Helyx.Sessions.Live{
        id: id,
        instance_id: "old",
        cwd: File.cwd!(),
        model: "fake/echo",
        status: :running,
        parent: nil
      },
      asks: []
    }

    send(context.hub, {:helyx_feed, old_pid, old})

    state = hub_state(context.hub)
    assert live_pid(context.hub, id) == new_pid
    assert Hub.actor(context.hub, id) == {:ok, state.default_owner_id}
    assert Live.status(state, id) != "stopped"
  end

  test "a records_end that races an unsubscribe answers the unsubscribe", context do
    context = serve(context)
    owner = open(context.port)
    {[], false} = subscribe(owner)

    [%{pid: records_pid}] = Map.values(hub_state(context.hub).records)
    {:links, [conn]} = Process.info(records_pid, :links)
    ensure_resumed(records_pid)

    :erlang.suspend_process(records_pid)
    Client.send_request(owner, "u", "records.unsubscribe", %{})

    Events.wait_until(fn ->
      {:messages, messages} = Process.info(records_pid, :messages)
      {:unsubscribe, "u"} in messages
    end)

    send(conn, {:records_ended, records_pid})
    Client.send_request(owner, "m", "sessions.live", %{})

    assert %{"type" => "res", "id" => "u", "ok" => true} = Client.res(owner, "u")
    assert %{"type" => "res", "id" => "m"} = Client.res(owner, "m")
  end

  test "clearing an in-flight start place flushes abandoned sessions and late started removes them",
       context do
    context = serve(context)
    {ann_id, _token, ann} = user(context, "ann")
    feed = open(context.port)
    {[], false} = subscribe(feed)
    {[], false} = subscribe(ann)

    for {kind, check_hidden?} <- [release: true, down: false, expired: false] do
      {id, clear} = reserve_place(kind, context, ann_id)
      child = pending_session(context, id)

      if check_hidden? do
        {records, _more} = subscribe(open(context.port))
        refute child.id in ids(records), "#{kind}: pending session should be hidden before clear"
      end

      clear.()
      change = wait_record(feed, child.id)
      assert get_in(change, ["record", "session"]) == child.id, "#{kind}: flushed record"

      owner_check = open(context.port)

      assert %{"result" => %{"record" => %{"session" => ^id}}} =
               req(owner_check, "hub.records.get", %{"session" => id})

      # Late `started` after expiry resets prior owner metadata/labels, revokes owner + third-user
      # subscriptions, and sends `"removed"` to default owner.
      if kind == :expired do
        {_bob_id, _bob_token, bob_sub} = user(context, "bob")

        %{"result" => %{"project" => %{"id" => proj_id}}} =
          req(owner_check, "hub.projects.create", %{"name" => "owner_proj"})

        assert %{"ok" => true} =
                 req(owner_check, "hub.records.update", %{
                   "session" => id,
                   "project" => proj_id,
                   "title" => "owner title",
                   "labels" => ["secret"],
                   "visibility" => "hub"
                 })

        assert %{"kind" => "changed", "record" => %{"visibility" => "hub"}} =
                 wait_record(feed, id)

        owner_sub = open(context.port)
        assert %{"ok" => true} = req(owner_sub, "subscribe", %{"session" => id})
        assert %{"ok" => true} = req(bob_sub, "subscribe", %{"session" => id})

        req =
          {:started, %{user: ann_id, token: nil}, %{session_id: id, thread_of: nil},
           Helyx.Session.pid(child)}

        assert Hub.call(context.hub, req) == :ok
        assert Client.until_close(owner_sub) == {:close, 4403}
        assert Client.until_close(bob_sub) == {:close, 4403}
        assert %{"kind" => "removed", "session" => ^id} = wait_record(feed, id)

        assert %{
                 "kind" => "changed",
                 "record" => %{
                   "session" => ^id,
                   "project" => nil,
                   "title" => "",
                   "labels" => [],
                   "visibility" => "private"
                 }
               } = wait_record(ann, id)
      end

      :gen_tcp.close(owner_check)
    end

    :gen_tcp.close(ann)
  end
end
