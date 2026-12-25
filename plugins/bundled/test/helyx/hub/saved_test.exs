defmodule Helyx.Hub.SavedTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @server_token "the server token"

  setup %{tmp_dir: dir} do
    folders = for name <- ~w(one two), do: tap(Path.join(dir, name), &File.mkdir_p!/1)
    Map.put(start_hub(dir, "data", []), :folders, folders)
  end

  defp start_hub(dir, name, opts) do
    data = Path.join(dir, name)
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    core_opts = [name: core, plugins: [Fake], sessions_dir: data]
    start_supervised!({Helyx.Core, core_opts}, id: {:core, name})
    hub_opts = [core: core, default_owner: "owner", server_token: fn -> @server_token end] ++ opts
    hub = start_supervised!({Hub, hub_opts}, id: {:hub, name})
    ws_opts = [core: core, port: 0, authority: Hub.authority(hub)]
    transport = start_supervised!({WebSocket, ws_opts}, id: {:transport, name})
    %{hub: hub, port: WebSocket.port(transport), core: core}
  end

  defp token_id(token), do: hd(String.split(token, "."))

  defp open(port, token \\ nil)
  defp open(port, nil), do: Client.open(port, @server_token)

  defp open(port, token) do
    {:ok, socket} = Client.upgrade(port)
    hello = Map.put(Client.hello(Client.challenge(socket), token), "token", token_id(token))
    Client.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    socket
  end

  defp user(context, name) do
    {:ok, %{id: id}} = Hub.add_user(context.hub, name)
    {:ok, token} = Hub.create_token(context.hub, id, "laptop")
    {id, open(context.port, token)}
  end

  defp req(socket, op, params), do: Client.request(socket, "r", op, params)
  defp err_code(res), do: get_in(res, ["error", "code"])

  defp update_record(socket, id, attrs),
    do: req(socket, "hub.records.update", Map.put(attrs, "session", id))

  defp session(socket, cwd) do
    params = %{"cwd" => cwd, "model" => "fake/echo"}
    %{"result" => %{"session" => id}} = req(socket, "start", params)
    %{"ok" => true} = req(socket, "prompt", %{"session" => id, "text" => "hello"})
    %{"ok" => true} = req(socket, "stop", %{"session" => id})
    id
  end

  defp pages(socket, limit, extra) do
    Stream.unfold({nil, 0}, fn
      :done ->
        nil

      {cursor, n} ->
        params = Map.put(extra, "limit", limit)
        params = if cursor, do: Map.put(params, "after", cursor), else: params
        %{"result" => %{"items" => items, "next" => next}} = req(socket, "sessions.saved", params)
        assert length(items) <= limit
        assert n < 64, "pages do not end"
        {{items, next}, if(next, do: {next, n + 1}, else: :done)}
    end)
    |> Enum.to_list()
  end

  defp search_ids(socket, params) do
    %{"result" => %{"items" => items}} = req(socket, "sessions.search", params)
    MapSet.new(items, & &1["id"])
  end

  defp assert_saved_pages(socket, expected_ids, extra, hidden_ids) do
    expected = MapSet.new(expected_ids)

    for limit <- 1..(MapSet.size(expected) + 1) do
      got = pages(socket, limit, extra)
      items = Enum.flat_map(got, &elem(&1, 0))
      ids = Enum.map(items, & &1["id"])
      label = "limit #{limit} #{inspect(extra)}"

      assert MapSet.new(ids) == expected, label
      assert length(ids) == MapSet.size(expected), label
      keys = Enum.map(items, &{&1["mtime"], &1["id"]})
      assert keys == Enum.sort(keys, :desc), label
      for {_, next} <- got, next, id <- hidden_ids, do: refute(next =~ id)
    end
  end

  defp bulk_insert_sessions(dir, cwd, count) do
    now = System.os_time(:second) + 1_000
    cwd_sql = String.replace(cwd, "'", "''")
    payload = JSON.encode!(%{role: "user", content: [%{type: "text", text: "hello"}]})
    ts = DateTime.to_iso8601(DateTime.utc_now())

    stmts =
      Enum.map_join(1..count, fn n ->
        id = Helyx.Session.Id.new()

        "INSERT INTO sessions (id,cwd,model,created_at,updated_at) " <>
          "VALUES ('#{id}','#{cwd_sql}','fake/echo',#{now + n},#{now + n});" <>
          "INSERT INTO session_entries (session_id,type,timestamp,payload) " <>
          "VALUES ('#{id}','message','#{ts}','#{payload}');"
      end)

    {:ok, conn} = Sqlite3.open(Helyx.Store.db_path(Path.join(dir, "data")))

    try do
      :ok = Sqlite3.execute(conn, "BEGIN IMMEDIATE;" <> stmts <> "COMMIT;")
    after
      Sqlite3.close(conn)
    end
  end

  defmodule LateNewest do
    alias Helyx.Hub.Store.SQLite

    for {name, arity} <- SQLite.__info__(:functions), name != :newest do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: SQLite.unquote(name)(unquote_splicing(args))
    end

    def newest(_db, _owner, _cwd, _excluded \\ []), do: {:error, :timeout}
  end

  test "sessions.saved enforces visibility, cwd, cursors, schema, and bulk isolation", context do
    [one, two] = context.folders
    {ann_id, ann} = user(context, "ann")
    {_, bob} = user(context, "bob")
    owner = open(context.port)

    bobs = [bob1, _bob2, bob3] = for cwd <- [one, two, one], do: session(bob, cwd)
    shared = session(ann, one)
    %{"ok" => true} = update_record(ann, shared, %{"visibility" => "hub"})

    all_bob_pages = fn ->
      for extra <- [%{}, %{"cwd" => one}], limit <- 1..256, do: pages(bob, limit, extra)
    end

    before = all_bob_pages.()
    anns = for cwd <- [one, two], do: session(ann, cwd)
    owners = [own1, _own2, own3] = for cwd <- [one, two, one], do: session(owner, cwd)
    %{"ok" => true} = update_record(owner, own1, %{"title" => "t"})
    %{store: store, db: db} = :sys.get_state(context.hub)
    now = System.os_time(:second)
    payload = JSON.encode!(%{role: "user", content: [%{type: "text", text: "hello"}]})
    ts = DateTime.to_iso8601(DateTime.utc_now())

    :ok = Sqlite3.execute(db.db, "BEGIN")

    for n <- 1..257 do
      id = Base.url_encode64(<<n::72>>, padding: false)
      cwd = if rem(n, 2) == 0, do: one, else: two
      at = now + 1_000 + n
      cwd_sql = String.replace(cwd, "'", "''")

      :ok =
        Sqlite3.execute(
          db.db,
          "INSERT INTO sessions (id, cwd, model, created_at, updated_at) " <>
            "VALUES ('#{id}', '#{cwd_sql}', 'fake/echo', #{now}, #{at});" <>
            "INSERT INTO session_entries (session_id, type, timestamp, payload) " <>
            "VALUES ('#{id}', 'message', '#{ts}', '#{payload}');"
        )
    end

    :ok = Sqlite3.execute(db.db, "COMMIT")

    for n <- 1..257 do
      id = Base.url_encode64(<<n::72>>, padding: false)
      :ok = store.put_record(db, id, ann_id, nil, 10_000, :infinity)
    end

    assert all_bob_pages.() == before
    assert_saved_pages(bob, bobs ++ [shared], %{}, anns ++ owners)
    assert_saved_pages(bob, [bob1, bob3, shared], %{"cwd" => one}, anns ++ owners)
    assert_saved_pages(owner, owners ++ [shared], %{}, anns ++ bobs)
    assert_saved_pages(owner, [own1, own3, shared], %{"cwd" => one}, anns ++ bobs)
    full = req(owner, "sessions.saved", %{"limit" => length(owners) + 1})
    assert %{"result" => %{"items" => items, "next" => nil}} = full

    for item <- items do
      assert Enum.sort(Map.keys(item)) == ~w(cwd id model mtime prompt)
      assert item["model"] == "fake/echo" and item["cwd"] in [one, two]
    end
  end

  test "sessions.search enforces ACL, unrecorded owner, sharing, cwd, and bulk limit", context do
    [one, two] = context.folders
    {_, ann} = user(context, "ann")
    {_, bob} = user(context, "bob")
    owner = open(context.port)

    # An unrecorded session in Core's store belongs to the default owner.
    unrecorded = Helyx.Session.Id.new()
    store = Helyx.Core.store(context.core)
    {:ok, handle} = Helyx.Store.create_session(store, unrecorded, one, "fake/echo")
    msg = Helyx.Message.user("hello", %{kind: :user, id: nil})
    {:ok, _} = Helyx.Store.append_message(handle, msg)
    ann_private = session(ann, one)
    ann_shared = session(ann, one)
    owner_private = session(owner, one)
    q = %{"query" => "hello"}

    # Bob's empty :only scope finds nothing before owning or seeing shared records.
    assert search_ids(bob, q) == MapSet.new()

    %{"result" => %{"record" => %{"visibility" => "hub"}}} =
      update_record(ann, ann_shared, %{"visibility" => "hub"})

    bobs = [bob_one, bob_two] = for cwd <- [one, two], do: session(bob, cwd)

    for {label, socket, expected} <- [
          {"owner", owner, [unrecorded, owner_private, ann_shared]},
          {"ann", ann, [ann_private, ann_shared]},
          {"bob", bob, [ann_shared | bobs]}
        ] do
      allowed = MapSet.new(expected)
      assert search_ids(socket, q) == allowed, label
      one_hit = search_ids(socket, Map.put(q, "limit", 1))
      assert MapSet.size(one_hit) == 1 and MapSet.subset?(one_hit, allowed), "#{label} limit 1"
    end

    assert search_ids(bob, Map.put(q, "cwd", one)) == MapSet.new([ann_shared, bob_one])
    assert search_ids(bob, Map.put(q, "cwd", two)) == MapSet.new([bob_two])

    # Filters 920 newer private owner sessions before applying limit, beyond ten pages.
    bulk_insert_sessions(context.tmp_dir, two, 920)

    for limit <- [1, 20, 21, 100] do
      params = Map.merge(q, %{"cwd" => two, "limit" => limit})
      %{"result" => %{"items" => items}} = req(bob, "sessions.search", params)
      assert Enum.map(items, & &1["id"]) == [bob_two], "cwd limit #{limit}"
    end

    assert search_ids(bob, Map.put(q, "limit", 100)) == MapSet.new([ann_shared | bobs])
    assert err_code(req(bob, "sessions.search", Map.put(q, "scope", "all"))) == "bad_params"
  end

  test "resume resets permission mode, picks newest by cwd, and avoids retry on timeout",
       %{tmp_dir: dir} = context do
    [one, two] = context.folders
    {_, ann} = user(context, "ann")
    {_, bob} = user(context, "bob")
    owner = open(context.port)

    start_params = %{"cwd" => one, "model" => "fake/echo", "permission_mode" => "full_access"}
    %{"result" => %{"session" => id}} = req(bob, "start", start_params)
    %{"result" => %{"snapshot" => snap, "sub" => sub}} = req(bob, "subscribe", %{"session" => id})
    assert snap["permission_mode"] == "full_access"
    assert %{"ok" => true} = req(bob, "unsubscribe", %{"sub" => sub})
    assert %{"ok" => true} = req(bob, "prompt", %{"session" => id, "text" => "hello"})
    assert %{"ok" => true} = req(bob, "stop", %{"session" => id})
    assert %{"ok" => true} = req(bob, "resume", %{"id" => id})
    %{"result" => %{"snapshot" => resumed}} = req(bob, "subscribe", %{"session" => id})
    assert resumed["permission_mode"] == "supervised"
    assert %{"ok" => true} = req(bob, "stop", %{"session" => id})

    session(bob, one)
    session(ann, one)
    for _ <- 1..2, do: session(owner, one)

    for socket <- [bob, owner] do
      %{"result" => %{"items" => items}} = req(socket, "sessions.saved", %{"cwd" => one})
      expected = items |> Enum.max_by(&{&1["mtime"], &1["id"]}) |> Map.fetch!("id")
      assert get_in(req(socket, "resume", %{"cwd" => one}), ["result", "session"]) == expected
    end

    assert err_code(req(bob, "resume", %{"cwd" => two})) == "not_found"

    # Timeout of the Hub call on folder resume makes no second Hub call.
    %{hub: hub} = late = start_hub(dir, "late", store: LateNewest)
    {_, late_bob} = user(late, "bob")
    session(late_bob, one)
    :erlang.trace(hub, true, [:receive])
    assert err_code(req(late_bob, "resume", %{"cwd" => one})) == "timeout"
    ref = :erlang.trace_delivered(hub)
    assert_receive {:trace_delivered, ^hub, ^ref}
    :erlang.trace(hub, false, [:receive])
    assert_received {:trace, ^hub, :receive, {:"$gen_call", _, {:hub, _, {:newest, _, _}}}}
    refute_received {:trace, ^hub, :receive, {:"$gen_call", _, {:hub, _, _}}}
  end

  test "sessions.saved and resume reject bad params, invalid cwd, and revoked tokens", context do
    {:ok, [%{id: owner_id}]} = Hub.users(context.hub)
    {_, bob} = user(context, "bob")
    owner = open(context.port)

    bad_params = [limit: 0, limit: 257, after: "x", after: "1:short", cwd: 7, cwd: nil]
    bad_params = bad_params ++ [after: nil, limit: nil, other: 1]
    bad_saved = for {k, v} <- bad_params, do: {"sessions.saved", %{"#{k}" => v}, "bad_params"}

    invalid_cases = [
      {"sessions.saved", %{"cwd" => "a\u0000b"}, "invalid_cwd"},
      {"resume", %{"cwd" => "a\u0000b"}, "invalid_cwd"}
      | bad_saved
    ]

    for socket <- [bob, owner], {op, params, code} <- invalid_cases do
      assert err_code(req(socket, op, params)) == code, "#{op} #{inspect(params)}"
    end

    for socket <- [bob, owner],
        params <- [%{"limit" => 256}, %{"after" => "99999999999999999999:AAAAAAAAAAAA"}] do
      assert req(socket, "sessions.saved", params)["ok"] == true, inspect(params)
    end

    revoked_checks = [
      {"sessions.saved", %{"limit" => 0}},
      {"sessions.saved", %{"cwd" => "relative/path"}},
      {"resume", %{"cwd" => "relative/path"}}
    ]

    for {op, params} <- revoked_checks do
      {:ok, token} = Hub.create_token(context.hub, owner_id, "phone")
      socket = open(context.port, token)
      :ok = Hub.revoke_token(context.hub, token_id(token))
      Client.send_request(socket, "1", op, params)
      assert Client.until_close(socket) == {:close, 4403}, op
    end
  end
end
