defmodule Helyx.Hub.RecordsFeedTest do
  # The records feed over the wire (`docs/features/live-records.md`):
  # initial reply, live changes, waiting asks, subscription lifecycle,
  # feed drop repair, and Hub restarts.
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Hub.{Live, RecordFeed}
  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Test.{Events, HubWake}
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

  defp hub_opts(context, opts),
    do: [core: context.core, server_token: fn -> @server_token end] ++ opts

  defp hub_state(hub), do: :sys.get_state(Hub.record_feed(hub))
  defp open(port), do: Client.open(port, @server_token)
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

  defp poll(hub), do: RecordFeed.repair(Hub.record_feed(hub))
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
    feed = Hub.record_feed(hub)
    :ok = :sys.suspend(feed)

    try do
      for _ <- 1..Helyx.Sessions.max_feed_queue(), do: send(feed, :filler)
      fun.()
    after
      :ok = :sys.resume(feed)
    end
  end

  test "initial subscribe, ordering, live updates, delete, project delete, and resume",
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
    assert %{"model" => "fake/echo", "status" => "idle", "parent" => nil, "project" => nil} = rec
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

  test "no-subscriber silence, subscription lifecycle, and close cleanup", context do
    context = serve(context)
    assert hub_state(context.hub).records == %{}

    normal = start_core(context)
    poll(context.hub)
    Events.wait_until(fn -> Live.running?(hub_state(context.hub), normal.id) end)
    assert hub_state(context.hub).records == %{}

    owner = open(context.port)
    {records, false} = subscribe(owner)
    assert normal.id in ids(records)

    assert %{"error" => %{"code" => "too_many_subscriptions"}} =
             req(owner, "records.subscribe", %{})

    assert %{"ok" => true, "result" => %{}} = req(owner, "records.unsubscribe", %{})
    assert %{"error" => %{"code" => "unknown_sub"}} = req(owner, "records.unsubscribe", %{})
    assert {_records, false} = subscribe(owner)

    :ok = :gen_tcp.close(owner)
    Events.wait_until(fn -> hub_state(context.hub).records == %{} end)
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
      Helyx.DB.transaction(state.db, fn conn ->
        :ok = Helyx.DB.run(conn, "UPDATE sessions SET updated_at = 0 WHERE id = ?1", [session.id])

        for n <- 1..300 do
          :ok =
            Helyx.DB.run(
              conn,
              "INSERT INTO sessions (id, cwd, model, created_at, updated_at) " <>
                "VALUES (?1, '/w', 'fake/echo', ?2, ?2)",
              ["r#{n}", n]
            )
        end

        :ok
      end)

    {records, true} = subscribe(open(context.port))
    assert session.id in ids(records)
    assert length(records) == RecordFeed.page() + 1
  end

  test "a wake-up that the session took moves its record", context do
    context = HubWake.serve(context)
    feed = HubWake.open(context)
    {[], false} = subscribe(feed)

    {:ok, session} =
      Helyx.Sessions.start(context.core,
        cwd: File.cwd!(),
        model: "fake/echo",
        permission_mode: :supervised
      )

    _schedule = HubWake.due(context, session.id)
    HubWake.poll(context.hub)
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

    # Killing only RecordFeed (while Hub supervisor stays up) still emits records_end.
    old_feed = Hub.record_feed(context.hub)
    Process.exit(old_feed, :kill)
    assert {:frame, %{"type" => "records_end"}} = Client.recv(owner)
    Events.wait_until(fn -> Hub.record_feed(context.hub) != old_feed end)
    Events.wait_until(fn -> Live.status(hub_state(context.hub), session.id) == "waiting" end)
    {_resub, false} = subscribe(owner)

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

    assert {:ok, _peers} = Hub.peers(context.hub)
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

    send(Hub.record_feed(context.hub), {:helyx_feed, self(), event})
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

    send(Hub.record_feed(context.hub), {:helyx_feed, old_pid, old})

    state = hub_state(context.hub)
    assert live_pid(context.hub, id) == new_pid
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
end
