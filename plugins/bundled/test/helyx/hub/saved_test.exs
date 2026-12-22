defmodule Helyx.Hub.SavedTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @server_token "the server token"

  setup %{tmp_dir: dir} do
    folders = for name <- ~w(one two), do: Path.join(dir, name) |> tap(&File.mkdir_p!/1)
    Map.put(start_hub(dir, "data", []), :folders, folders)
  end

  # A Core with the data folder `name` of `dir`, its Hub with `opts`, and a
  # transport under the Hub.
  defp start_hub(dir, name, opts) do
    data = Path.join(dir, name)
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    core_opts = [name: core, plugins: [Fake], sessions_dir: data]
    start_supervised!({Helyx.Core, core_opts}, id: {:core, name})
    hub_opts = [core: core, default_owner: "owner", server_token: fn -> @server_token end] ++ opts
    hub = start_supervised!({Hub, hub_opts}, id: {:hub, name})

    transport =
      start_supervised!({WebSocket, core: core, port: 0, authority: Hub.authority(hub)},
        id: {:transport, name}
      )

    %{hub: hub, port: WebSocket.port(transport), core: core}
  end

  defp open(port, token \\ nil) do
    {:ok, socket} = Client.upgrade(port)
    nonce = Client.challenge(socket)

    hello =
      case token do
        nil -> Client.hello(nonce, @server_token)
        _ -> Map.put(Client.hello(nonce, token), "token", hd(String.split(token, ".")))
      end

    Client.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    socket
  end

  defp user(context, name) do
    {:ok, %{id: id}} = Hub.add_user(context.hub, name)
    {:ok, token} = Hub.create_token(context.hub, id, "laptop")
    open(context.port, token)
  end

  defp req(socket, op, params), do: Client.request(socket, "r", op, params)

  # A stopped session of the folder `cwd` with one user message, so the scan
  # of Core lists it.
  defp session(socket, cwd) do
    %{"result" => %{"session" => id}} =
      req(socket, "start", %{"cwd" => cwd, "model" => "fake/echo"})

    %{"ok" => true} = req(socket, "prompt", %{"session" => id, "text" => "hello"})
    %{"ok" => true} = req(socket, "stop", %{"session" => id})
    id
  end

  # Every page with `limit`, following `next`, as one list of ids, and the
  # cursors.
  defp pages(socket, limit, extra) do
    Stream.unfold({nil, 0}, fn
      :done ->
        nil

      {cursor, n} ->
        params = Map.merge(extra, %{"limit" => limit})
        params = if cursor, do: Map.put(params, "after", cursor), else: params
        %{"result" => %{"items" => items, "next" => next}} = req(socket, "sessions.saved", params)
        assert length(items) <= limit
        assert n < 64, "pages do not end"
        {{items, next}, if(next, do: {next, n + 1}, else: :done)}
    end)
    |> Enum.to_list()
  end

  test "sessions.saved: a user gets every session it may read, and none of another", context do
    [one, two] = context.folders
    ann = user(context, "ann")
    bob = user(context, "bob")
    owner = open(context.port)

    bobs = for cwd <- [one, two, one, two, one], do: session(bob, cwd)
    anns = for cwd <- [one, two, one], do: session(ann, cwd)
    shared = session(ann, one)

    %{"ok" => true} =
      req(ann, "hub.records.update", %{"session" => shared, "visibility" => "hub"})

    owners = for cwd <- [one, two], do: session(owner, cwd)

    readable = bobs ++ [shared]

    for extra <- [%{}, %{"cwd" => one}] do
      expected =
        if extra == %{},
          do: MapSet.new(readable),
          else: MapSet.new(Enum.take_every(bobs, 2) ++ [shared])

      for limit <- 1..(length(readable) + 1) do
        pages = pages(bob, limit, extra)
        ids = Enum.flat_map(pages, fn {items, _} -> Enum.map(items, & &1["id"]) end)
        assert MapSet.new(ids) == expected, "limit #{limit} #{inspect(extra)}"
        assert length(ids) == MapSet.size(expected)

        cursors = for {_, next} <- pages, next, do: next
        for id <- anns ++ owners, cursor <- cursors, do: refute(cursor =~ id)

        # The order is the order of the keys, newest first.
        keys =
          Enum.flat_map(pages, fn {items, _} -> Enum.map(items, &{&1["mtime"], &1["id"]}) end)

        assert keys == Enum.sort(keys, :desc)
      end
    end

    # The default owner gets its sessions with no record and the hub record,
    # and none of the private ones of ann and bob.
    ids =
      pages(owner, 50, %{})
      |> Enum.flat_map(fn {items, _} -> Enum.map(items, & &1["id"]) end)

    assert MapSet.new(ids) == MapSet.new(owners ++ [shared])
  end

  test "sessions.search: a user finds the sessions it may read, and none of another", context do
    [one, two] = context.folders
    ann = user(context, "ann")
    bob = user(context, "bob")
    owner = open(context.port)

    bobs = for cwd <- [one, two], do: session(bob, cwd)
    anns = session(ann, one)
    owners = session(owner, one)

    found = fn socket, params ->
      %{"result" => %{"items" => items}} = req(socket, "sessions.search", params)
      MapSet.new(items, & &1["id"])
    end

    assert found.(bob, %{"query" => "hello"}) == MapSet.new(bobs)
    assert found.(bob, %{"query" => "hello", "cwd" => one}) == MapSet.new([hd(bobs)])

    for {socket, id} <- [{ann, anns}, {owner, owners}] do
      assert found.(socket, %{"query" => "hello", "limit" => 1}) == MapSet.new([id])
    end

    assert found.(ann, %{"query" => "hello"}) == MapSet.new([anns])
    assert found.(owner, %{"query" => "hello"}) == MapSet.new([owners])
  end

  test "sessions.search respects unrecorded sessions, shared hub records, and empty non-default scope",
       context do
    [cwd, _] = context.folders
    ann = user(context, "ann")
    bob = user(context, "bob")
    owner = open(context.port)

    # An unrecorded session in Core's store belongs to the default owner.
    unrecorded_id = Helyx.Session.Id.new()
    store = Helyx.Core.store(context.core)
    {:ok, handle} = Helyx.Store.create_session(store, unrecorded_id, cwd, "fake/echo")

    {:ok, _} =
      Helyx.Store.append_message(handle, Helyx.Message.user("hello", %{kind: :user, id: nil}))

    ann_private = session(ann, cwd)
    ann_shared = session(ann, cwd)
    owner_private = session(owner, cwd)

    found = fn socket ->
      %{"result" => %{"items" => items}} = req(socket, "sessions.search", %{"query" => "hello"})
      MapSet.new(items, & &1["id"])
    end

    # When no records are shared and bob owns none, bob's empty :only scope finds nothing.
    assert found.(bob) == MapSet.new()

    assert %{"result" => %{"record" => %{"visibility" => "hub"}}} =
             req(ann, "hub.records.update", %{
               "session" => ann_shared,
               "visibility" => "hub"
             })

    # Default owner sees unrecorded + its own + ann's shared, never ann's private.
    assert found.(owner) == MapSet.new([unrecorded_id, owner_private, ann_shared])
    # Ann sees its own private + shared, never owner's private or unrecorded.
    assert found.(ann) == MapSet.new([ann_private, ann_shared])
    # Bob sees only ann's shared record.
    assert found.(bob) == MapSet.new([ann_shared])
  end

  test "search filters private sessions before the limit, even beyond ten pages", context do
    [cwd, _] = context.folders
    bob = user(context, "bob")
    visible = session(bob, cwd)

    # Sessions without Hub records belong to the default owner. Bulk-insert in
    # one SQLite transaction instead of 920 individual store round-trips.
    db_path = Helyx.Store.db_path(Path.join(context.tmp_dir, "data"))
    now = System.os_time(:second) + 1_000

    payload =
      JSON.encode!(%{"role" => "user", "content" => [%{"type" => "text", "text" => "hello"}]})

    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()

    {:ok, conn} = Exqlite.Sqlite3.open(db_path)

    try do
      :ok = Exqlite.Sqlite3.execute(conn, "BEGIN IMMEDIATE")

      {:ok, ins_session} =
        Exqlite.Sqlite3.prepare(
          conn,
          "INSERT INTO sessions (id, cwd, model, created_at, updated_at) VALUES (?1, ?2, 'fake/echo', ?3, ?3)"
        )

      {:ok, ins_entry} =
        Exqlite.Sqlite3.prepare(
          conn,
          "INSERT INTO session_entries (session_id, type, timestamp, payload) VALUES (?1, 'message', ?2, ?3)"
        )

      for n <- 1..920 do
        id = Helyx.Session.Id.new()
        ts = now + n
        :ok = Exqlite.Sqlite3.bind(ins_session, [id, cwd, ts])
        :done = Exqlite.Sqlite3.step(conn, ins_session)
        :ok = Exqlite.Sqlite3.reset(ins_session)

        :ok = Exqlite.Sqlite3.bind(ins_entry, [id, timestamp, payload])
        :done = Exqlite.Sqlite3.step(conn, ins_entry)
        :ok = Exqlite.Sqlite3.reset(ins_entry)
      end

      :ok = Exqlite.Sqlite3.release(conn, ins_session)
      :ok = Exqlite.Sqlite3.release(conn, ins_entry)
      :ok = Exqlite.Sqlite3.execute(conn, "COMMIT")
    after
      Exqlite.Sqlite3.close(conn)
    end

    for limit <- [1, 20, 21, 100] do
      assert %{"result" => %{"items" => [%{"id" => ^visible}]}} =
               req(bob, "sessions.search", %{"query" => "hello", "limit" => limit})
    end

    assert %{"error" => %{"code" => "bad_params"}} =
             req(bob, "sessions.search", %{"query" => "hello", "scope" => "all"})
  end

  # Access tests (hub.md): the pages of a user do not depend on the private
  # sessions of another user. The 257 rows of ann, newer than every session
  # of bob, are written to the store as the result of a start writes them.
  test "the pages of a user equal its pages with no private sessions of another, every limit",
       context do
    [one, two] = context.folders
    {:ok, %{id: ann}} = Hub.add_user(context.hub, "ann")
    bob = user(context, "bob")
    _bobs = for cwd <- [one, two, one], do: session(bob, cwd)

    all_pages = fn ->
      for extra <- [%{}, %{"cwd" => one}], limit <- 1..256, do: pages(bob, limit, extra)
    end

    before = all_pages.()
    %{store: store, db: db} = :sys.get_state(context.hub)
    now = System.os_time(:second)

    for n <- 1..257 do
      id = Base.url_encode64(<<n::72>>, padding: false)

      row = %{
        session_id: id,
        owner: ann,
        project_id: nil,
        title: "",
        cwd: if(rem(n, 2) == 0, do: one, else: two),
        model: "fake/echo",
        prompt: "",
        active_at: now + 1_000 + n,
        visibility: "private",
        archived: false,
        created_at: now,
        updated_at: now
      }

      :ok = store.put_record(db, row, 10_000, :infinity)
    end

    assert all_pages.() == before
  end

  test "a fresh subscription distinguishes live full access from a supervised resume", context do
    [cwd, _] = context.folders
    socket = user(context, "alex")

    %{"result" => %{"session" => id}} =
      req(socket, "start", %{
        "cwd" => cwd,
        "model" => "fake/echo",
        "permission_mode" => "full_access"
      })

    assert %{"result" => %{"snapshot" => %{"permission_mode" => "full_access"}, "sub" => sub}} =
             req(socket, "subscribe", %{"session" => id})

    assert %{"ok" => true} = req(socket, "unsubscribe", %{"sub" => sub})
    assert %{"ok" => true} = req(socket, "prompt", %{"session" => id, "text" => "hello"})
    assert %{"ok" => true} = req(socket, "stop", %{"session" => id})
    assert %{"ok" => true} = req(socket, "resume", %{"id" => id})

    assert %{"result" => %{"snapshot" => %{"permission_mode" => "supervised"}}} =
             req(socket, "subscribe", %{"session" => id})
  end

  test "resume of a folder: the newest session of the folder that the user owns", context do
    [one, two] = context.folders
    ann = user(context, "ann")
    bob = user(context, "bob")
    owner = open(context.port)
    for _ <- 1..2, do: session(bob, one)
    _anns = session(ann, one)
    for _ <- 1..2, do: session(owner, one)

    # Newest is the order of sessions.saved: the largest `{mtime, id}`, of
    # the sessions of the folder that the user owns.
    newest = fn socket ->
      %{"result" => %{"items" => items}} = req(socket, "sessions.saved", %{"cwd" => one})
      items |> Enum.max_by(&{&1["mtime"], &1["id"]}) |> Map.fetch!("id")
    end

    bobs_newest = newest.(bob)
    owners_newest = newest.(owner)

    assert %{"result" => %{"session" => ^bobs_newest}} = req(bob, "resume", %{"cwd" => one})
    assert %{"result" => %{"session" => ^owners_newest}} = req(owner, "resume", %{"cwd" => one})
    assert %{"error" => %{"code" => "not_found"}} = req(bob, "resume", %{"cwd" => two})
  end

  test "the default owner: every limit over its rows, the item fields, next null on a full page",
       context do
    [one, two] = context.folders
    owner = open(context.port)
    stored = for cwd <- [one, two], do: session(owner, cwd)

    for id <- stored,
        do: %{"ok" => true} = req(owner, "hub.records.update", %{"session" => id, "title" => "t"})

    # The feed wrote the row of each of these at its start, with no title.
    plain = for cwd <- [one, two, one], do: session(owner, cwd)
    all = MapSet.new(stored ++ plain)

    for limit <- 1..(MapSet.size(all) + 1) do
      pages = pages(owner, limit, %{})
      ids = Enum.flat_map(pages, fn {items, _} -> Enum.map(items, & &1["id"]) end)
      assert MapSet.new(ids) == all and length(ids) == MapSet.size(all), "limit #{limit}"
      keys = Enum.flat_map(pages, fn {items, _} -> Enum.map(items, &{&1["mtime"], &1["id"]}) end)
      assert keys == Enum.sort(keys, :desc)
    end

    # A page that holds every item exactly has no next.
    assert %{"result" => %{"items" => items, "next" => nil}} =
             req(owner, "sessions.saved", %{"limit" => MapSet.size(all)})

    for item <- items do
      assert Enum.sort(Map.keys(item)) == ~w(cwd id model mtime prompt)
      assert %{"model" => "fake/echo", "cwd" => cwd} = item
      assert cwd in [one, two]
    end
  end

  test "an answer before the Hub call still checks the credential", context do
    {:ok, [%{id: owner_id}]} = Hub.users(context.hub)

    for {op, params} <- [
          {"sessions.saved", %{"cwd" => "a\u0000b"}},
          {"resume", %{"cwd" => "a\u0000b"}},
          {"sessions.saved", %{"limit" => 0}}
        ] do
      {:ok, token} = Hub.create_token(context.hub, owner_id, "phone")
      socket = open(context.port, token)
      :ok = Hub.revoke_token(context.hub, hd(String.split(token, ".")))
      Client.send_request(socket, "1", op, params)
      assert {:close, 4403} = Client.until_close(socket), op
    end
  end

  # A store whose touch of a record at a resume (no text) answers that its
  # deadline passed.
  defmodule LateTouch do
    alias Helyx.Hub.Store.SQLite

    for {name, arity} <- SQLite.__info__(:functions), name != :touch_record do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: SQLite.unquote(name)(unquote_splicing(args))
    end

    def touch_record(_db, _id, _at, nil, _deadline), do: {:error, :timeout}

    def touch_record(db, id, at, prompt, deadline),
      do: SQLite.touch_record(db, id, at, prompt, deadline)
  end

  test "a timeout of the Hub call of a resume of a folder makes no second Hub call",
       %{tmp_dir: dir} = context do
    [one, _two] = context.folders
    %{hub: hub} = late = start_hub(dir, "late", store: LateTouch)
    bob = user(late, "bob")
    session(bob, one)

    # The trace of the calls that the Hub took is complete after
    # `trace_delivered`.
    :erlang.trace(hub, true, [:receive])
    assert %{"error" => %{"code" => "timeout"}} = req(bob, "resume", %{"cwd" => one})
    ref = :erlang.trace_delivered(hub)
    assert_receive {:trace_delivered, ^hub, ^ref}
    :erlang.trace(hub, false, [:receive])

    assert_received {:trace, ^hub, :receive, {:"$gen_call", _, {:hub, _, {:newest, _, _, _}}}}
    refute_received {:trace, ^hub, :receive, {:"$gen_call", _, {:hub, _, _}}}
  end

  test "a cwd that Core refuses is invalid_cwd for every user", context do
    bob = user(context, "bob")
    owner = open(context.port)

    for socket <- [bob, owner] do
      assert %{"error" => %{"code" => "invalid_cwd"}} =
               req(socket, "sessions.saved", %{"cwd" => "a\u0000b"})

      assert %{"error" => %{"code" => "invalid_cwd"}} =
               req(socket, "resume", %{"cwd" => "a\u0000b"})
    end
  end

  test "bad params of sessions.saved are bad_params for every user", context do
    bob = user(context, "bob")
    owner = open(context.port)

    for socket <- [bob, owner],
        params <- [
          %{"limit" => 0},
          %{"limit" => 257},
          %{"after" => "x"},
          %{"after" => "1:short"},
          %{"cwd" => 7},
          %{"cwd" => nil},
          %{"after" => nil},
          %{"limit" => nil},
          %{"other" => 1}
        ] do
      assert %{"error" => %{"code" => "bad_params"}} = req(socket, "sessions.saved", params),
             inspect(params)
    end

    for socket <- [bob, owner] do
      assert %{"ok" => true} = req(socket, "sessions.saved", %{"limit" => 256})

      assert %{"ok" => true} =
               req(socket, "sessions.saved", %{"after" => "99999999999999999999:AAAAAAAAAAAA"})
    end
  end
end
