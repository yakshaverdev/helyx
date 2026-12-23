defmodule Helyx.Hub.Store.SQLiteTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub.Store.SQLite
  alias Helyx.Hub.Store.SQLite.Query

  @moduletag :tmp_dir

  defp user(name),
    do: %{id: name <> String.duplicate("x", 12 - byte_size(name)), name: name, created_at: 1}

  defp token(id, user_id),
    do: %{id: id, user_id: user_id, name: "t", key: :crypto.hash(:sha256, id), created_at: 1}

  defp peer(name, kind \\ "hands", key \\ nil) do
    %{name: name, kind: kind, public_key: key || :crypto.strong_rand_bytes(32), created_at: 1}
  end

  defp rec(id, owner, extra \\ %{}) do
    base = %{session_id: id, owner: owner, cwd: "/w", model: "fake/echo"}
    Map.merge(base, Map.merge(%{prompt: "", active_at: 10, created_at: 10}, extra))
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp open_mem(users \\ []) do
    {:ok, db} = SQLite.open(path: nil)
    for name <- users, do: :ok = SQLite.add_user(db, user(name), 64, :infinity)
    db
  end

  defp check_v10(path, fun) do
    {:ok, db} = SQLite.open(path: path)
    assert Query.one(db, "PRAGMA user_version", []) == {:ok, [10]}
    fun.(db)
    :ok = SQLite.close(db)
  end

  defp plan_details(db, sql, args) do
    {:ok, plan} = Query.all(db, "EXPLAIN QUERY PLAN " <> sql, args)
    Enum.map(plan, &List.last/1)
  end

  defp drop_cols(table, cols), do: Enum.map(cols, &"ALTER TABLE #{table} DROP COLUMN #{&1}")

  defp downgrade(dir, version, seed \\ fn _ -> :ok end) do
    path = Path.join(dir, "v#{version}.db")
    {:ok, db} = SQLite.open(path: path)
    :ok = SQLite.add_user(db, user("ann"), 64, :infinity)
    seed.(db)
    :ok = SQLite.close(db)

    {:ok, raw} = Exqlite.Sqlite3.open(path)

    drops = [
      {3, ["DROP TABLE peers"]},
      {4, drop_cols("records", ~w(pinned snoozed_until settled_at archived_at last_read_seq))},
      {5, ["ALTER TABLE projects DROP COLUMN icon"]},
      {6, drop_cols("schedules", ~w(timezone local_time weekdays))},
      {7, ["DROP INDEX IF EXISTS records_owner_active_all"]},
      {8,
       [
         "ALTER TABLE schedules DROP COLUMN token_id",
         "ALTER TABLE subscriptions DROP COLUMN token_id"
       ]}
    ]

    for {v, stmts} <- drops, version <= v, sql <- stmts do
      :ok = Exqlite.Sqlite3.execute(raw, sql)
    end

    :ok = Exqlite.Sqlite3.execute(raw, "PRAGMA user_version = #{version}")
    :ok = Exqlite.Sqlite3.close(raw)
    path
  end

  # A store of version 2, the schema before the parent columns of a record.
  defp version_2(path) do
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      PRAGMA user_version = 2;
      CREATE TABLE users (
        id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE records (
        session_id TEXT PRIMARY KEY,
        owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        project_id TEXT, title TEXT NOT NULL DEFAULT '', cwd TEXT NOT NULL, model TEXT NOT NULL,
        prompt TEXT NOT NULL DEFAULT '', active_at INTEGER NOT NULL,
        visibility TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'hub')),
        archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
        created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE projects (
        id TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        name TEXT NOT NULL, created_at INTEGER NOT NULL, UNIQUE (owner, name)
      ) STRICT;
      CREATE TABLE schedules (
        id TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        session_id TEXT NOT NULL, prompt TEXT NOT NULL, at INTEGER NOT NULL, every INTEGER,
        run INTEGER NOT NULL DEFAULT 0, delivery_id TEXT, due_at INTEGER, next_try_at INTEGER,
        last_at INTEGER, last_outcome TEXT, created_at INTEGER NOT NULL, subscription_id TEXT
      ) STRICT;
      CREATE TABLE subscriptions (
        id TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        session_id TEXT NOT NULL, template TEXT NOT NULL, label TEXT NOT NULL DEFAULT '',
        secret TEXT NOT NULL, created_at INTEGER NOT NULL, last_at INTEGER, last_outcome TEXT
      ) STRICT;
      INSERT INTO users VALUES ('ann', 'ann', 1);
      INSERT INTO records (session_id, owner, cwd, model, active_at, created_at, updated_at)
        VALUES ('OLDxxxxxxxxx', 'ann', '/w', 'fake/echo', 10, 10, 10);
      """)

    :ok = Exqlite.Sqlite3.close(db)
  end

  test "file mode, WAL pragmas, persistence, memory store, and version guard", %{tmp_dir: dir} do
    path = Path.join([dir, "nested", "hub.db"])
    {:ok, db1} = SQLite.open(path: path)
    assert mode(path) == 0o600
    refute File.exists?(path <> ".lock")

    for {pragma, expected} <- [
          {"journal_mode", ["wal"]},
          {"synchronous", [1]},
          {"foreign_keys", [1]},
          {"busy_timeout", [5_000]},
          {"locking_mode", ["normal"]}
        ] do
      assert Query.one(db1, "PRAGMA #{pragma}", []) == {:ok, expected}, pragma
    end

    # WAL sidecar inherits 0600 mode before a second connection opens and reads writes.
    :ok = SQLite.add_user(db1, user("ann"), 64, :infinity)
    assert mode(path <> "-wal") == 0o600
    {:ok, db2} = SQLite.open(path: path)
    assert {:ok, [%{name: "ann"}]} = SQLite.users(db2)
    :ok = SQLite.close(db2)
    :ok = SQLite.close(db1)

    check_v10(path, fn db -> assert {:ok, [%{name: "ann"}]} = SQLite.users(db) end)

    # In-memory store ends with its connection.
    :ok = SQLite.close(open_mem(["ann"]))
    mem = open_mem()
    assert SQLite.users(mem) == {:ok, []}
    :ok = SQLite.close(mem)

    # Unknown schema version refuses to open.
    bad = Path.join(dir, "bad.db")
    {:ok, raw} = Exqlite.Sqlite3.open(bad)
    :ok = Exqlite.Sqlite3.execute(raw, "PRAGMA user_version = 11")
    :ok = Exqlite.Sqlite3.close(raw)
    assert SQLite.open(path: bad) == {:error, {:store_version, 11}}
  end

  test "concurrent opens on a brand-new path all succeed", %{tmp_dir: dir} do
    path = Path.join(dir, "concurrent.db")
    tasks = Enum.map(1..8, fn _ -> Task.async(fn -> SQLite.open(path: path) end) end)
    results = Task.await_many(tasks, 10_000)
    assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
    for {:ok, db} <- results, do: :ok = SQLite.close(db)
  end

  test "upgrades v2, v3, v4, v5, v7, and v9 stores to v10 preserving data", %{tmp_dir: dir} do
    ann = user("ann").id
    old = rec("OLDxxxxxxxxx", ann)

    p2 = Path.join(dir, "v2.db")
    version_2(p2)

    check_v10(p2, fn db ->
      assert {:ok, [%{name: "ann"}]} = SQLite.users(db)
      assert {:ok, %{parent_id: nil, parent_kind: nil}} = SQLite.record(db, "OLDxxxxxxxxx")
      assert SQLite.peers(db) == {:ok, []}
      extra = %{active_at: 20, created_at: 20, parent_id: "PARENTxxxxxx", parent_kind: "child"}
      assert :ok = SQLite.seen_record(db, rec("NEWxxxxxxxxx", "ann", extra), :infinity)

      assert {:ok, %{parent_id: "PARENTxxxxxx", parent_kind: "child"}} =
               SQLite.record(db, "NEWxxxxxxxxx")
    end)

    check_v10(downgrade(dir, 3), fn db ->
      assert {:ok, [%{name: "ann"}]} = SQLite.users(db)
      assert SQLite.peers(db) == {:ok, []}
    end)

    p4 =
      downgrade(dir, 4, fn db ->
        :ok = SQLite.put_record(db, old, :none, :infinity)

        :ok =
          SQLite.update_record(db, "OLDxxxxxxxxx", %{archived: true, labels: ["keep"]}, :infinity)
      end)

    check_v10(p4, fn db ->
      assert {:ok, %{archived: true, archived_at: at, updated_at: at} = row} =
               SQLite.record(db, "OLDxxxxxxxxx")

      assert %{pinned: false, snoozed_until: nil, settled_at: nil, last_read_seq: 0} = row
      # Rebuilding records for v10 must not cascade-delete existing labels.
      assert {:ok, %{"OLDxxxxxxxxx" => ["keep"]}} = SQLite.labels(db, ["OLDxxxxxxxxx"])
    end)

    p5 =
      downgrade(dir, 5, fn db ->
        proj = %{id: "Pxxxxxxxxxxx", owner: ann, name: "web", icon: nil, created_at: 1}
        :ok = SQLite.put_project(db, proj, 64, :infinity)
      end)

    check_v10(p5, fn db ->
      assert {:ok, [%{id: "Pxxxxxxxxxxx", name: "web", icon: nil}]} = SQLite.projects(db, ann)
      assert :ok = SQLite.update_project(db, ann, "Pxxxxxxxxxxx", %{icon: "globe"}, :infinity)
      assert {:ok, %{name: "web", icon: "globe"}} = SQLite.project(db, ann, "Pxxxxxxxxxxx")
    end)

    p7 = downgrade(dir, 7, &(:ok = SQLite.put_record(&1, old, :none, :infinity)))

    check_v10(p7, fn db ->
      idx = "records_owner_active_all"
      sql = "SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?1"
      assert Query.all(db, sql, [idx]) == {:ok, [[idx]]}
      assert {:ok, [%{session_id: "OLDxxxxxxxxx"}]} = SQLite.owned(db, ann, 10)
    end)

    # v9 -> v10 migration accepts NULL cwd records and preserves labels & FK cascade.
    p9 =
      downgrade(dir, 9, fn db ->
        :ok = SQLite.put_record(db, old, :none, :infinity)
        :ok = SQLite.update_record(db, "OLDxxxxxxxxx", %{labels: ["important"]}, :infinity)
      end)

    check_v10(p9, fn db ->
      assert {:ok, %{"OLDxxxxxxxxx" => ["important"]}} = SQLite.labels(db, ["OLDxxxxxxxxx"])
      null_rec = rec("NULLxxxxxxxx", ann, %{cwd: nil})
      assert :ok = SQLite.put_record(db, null_rec, :none, :infinity)
      assert {:ok, %{cwd: nil}} = SQLite.record(db, "NULLxxxxxxxx")
      :ok = SQLite.delete_record(db, "OLDxxxxxxxxx", :infinity)
      assert {:ok, %{}} = SQLite.labels(db, ["OLDxxxxxxxxx"])
    end)

    # A v9 store with an orphan label rolls back v9->v10 so user_version stays 9 on retry.
    bad_dir = Path.join(dir, "bad9")
    File.mkdir_p!(bad_dir)

    bad9 =
      downgrade(bad_dir, 9, fn db ->
        :ok = Exqlite.Sqlite3.execute(db.db, "PRAGMA foreign_keys = OFF")

        :ok =
          Exqlite.Sqlite3.execute(
            db.db,
            "INSERT INTO labels (session_id, label) VALUES ('ORPHANxxxxxx', 'x')"
          )
      end)

    for _ <- 1..2 do
      assert SQLite.open(path: bad9) == {:error, :failed}
    end
  end

  test "expired deadlines roll back writes and failed queries return :failed" do
    db = open_mem()
    past = System.monotonic_time(:millisecond)
    ann = user("ann").id

    assert SQLite.add_user(db, user("ann"), 64, past) == {:error, :timeout}
    assert SQLite.users(db) == {:ok, []}

    :ok = SQLite.add_user(db, user("ann"), 64, past + 60_000)
    assert SQLite.add_token(db, token("t1", ann), 16, past) == {:error, :timeout}
    assert SQLite.tokens(db, ann) == {:ok, []}

    :ok = SQLite.add_token(db, token("t1", ann), 16, :infinity)
    assert SQLite.revoke_token(db, :any, "t1", past) == {:error, :timeout}
    assert SQLite.remove_user(db, ann, past) == {:error, :timeout}
    assert {:ok, %{id: "t1"}} = SQLite.token(db, "t1")

    :ok = Exqlite.Sqlite3.execute(db.db, "DROP TABLE tokens")
    assert SQLite.tokens(db, "u") == {:error, :failed}
    assert SQLite.add_token(db, token("t2", "u"), 2, :infinity) == {:error, :failed}
    :ok = SQLite.close(db)
  end

  test "users and tokens enforce caps, uniqueness, scoping, ordering, and cascade" do
    db = open_mem()
    {a, b} = {user("a").id, user("b").id}

    :ok = SQLite.add_user(db, user("a"), 2, :infinity)
    assert SQLite.add_user(db, %{user("b") | name: "a"}, 2, :infinity) == {:error, :name_taken}
    :ok = SQLite.add_user(db, user("b"), 2, :infinity)
    assert SQLite.add_user(db, user("c"), 2, :infinity) == {:error, :too_many_users}

    assert SQLite.add_token(db, token("t1", "nobody"), 2, :infinity) == {:error, :unknown_user}
    :ok = SQLite.add_token(db, token("t1", a), 2, :infinity)
    :ok = SQLite.add_token(db, token("t2", a), 2, :infinity)
    assert SQLite.add_token(db, token("t3", a), 2, :infinity) == {:error, :too_many_tokens}

    assert {:ok, %{user_id: ^a, key: key}} = SQLite.token(db, "t1")
    assert key == :crypto.hash(:sha256, "t1")
    assert {:ok, [%{id: "t1"}, %{id: "t2"}] = infos} = SQLite.tokens(db, a)
    refute Enum.any?(infos, &Map.has_key?(&1, :key))

    # Oldest first, in the order of insert within one second.
    :ok = SQLite.add_token(db, token("zz", b), 4, :infinity)
    :ok = SQLite.add_token(db, token("aa", b), 4, :infinity)
    assert {:ok, [%{id: "zz"}, %{id: "aa"}]} = SQLite.tokens(db, b)

    for {label, scope, id, expected} <- [
          {"wrong user", b, "t1", {:error, :not_found}},
          {"missing", b, "missing", {:error, :not_found}},
          {"owner revoke", a, "t1", :ok},
          {"any revoke", :any, "t2", :ok},
          {"repeat revoke", :any, "t2", {:error, :not_found}}
        ] do
      assert SQLite.revoke_token(db, scope, id, :infinity) == expected, label
    end

    assert SQLite.token(db, "t1") == {:error, :not_found}

    # Removing a user cascades its tokens.
    :ok = SQLite.add_token(db, token("t4", a), 16, :infinity)
    assert SQLite.remove_user(db, a, :infinity) == :ok
    assert SQLite.token(db, "t4") == {:error, :not_found}
    assert SQLite.remove_user(db, a, :infinity) == {:error, :not_found}
    :ok = SQLite.close(db)
  end

  test "projects keep icons and enforce unique names on update" do
    db = open_mem(["ann"])
    owner = user("ann").id
    a = %{id: "Axxxxxxxxxxx", owner: owner, name: "a", icon: "🚀", created_at: 1}
    b = %{id: "Bxxxxxxxxxxx", owner: owner, name: "b", icon: nil, created_at: 1}
    upd = &SQLite.update_project(db, owner, &1, &2, :infinity)

    :ok = SQLite.put_project(db, a, 64, :infinity)
    :ok = SQLite.put_project(db, b, 64, :infinity)
    assert {:ok, [%{name: "a", icon: "🚀"}, %{name: "b", icon: nil}]} = SQLite.projects(db, owner)

    assert :ok = upd.(a.id, %{name: "c"})
    assert {:ok, %{name: "c", icon: "🚀"}} = SQLite.project(db, owner, a.id)
    assert :ok = upd.(a.id, %{name: "d", icon: nil})
    assert {:ok, %{name: "d", icon: nil}} = SQLite.project(db, owner, a.id)
    assert upd.(a.id, %{name: "b", icon: "x"}) == {:error, :name_taken}
    assert {:ok, %{name: "d", icon: nil}} = SQLite.project(db, owner, a.id)
    assert upd.("AAAAAAAAAAAA", %{icon: "x"}) == {:error, :not_found}
    :ok = SQLite.close(db)
  end

  test "peers enforce cap, 64-byte names, key replacement, kind isolation, and delete" do
    db = open_mem()
    long = String.duplicate("a", 64)
    new_key = :crypto.strong_rand_bytes(32)

    assert :ok = SQLite.put_peer(db, peer(long), 1, :infinity)
    assert SQLite.put_peer(db, peer("b"), 1, :infinity) == {:error, :too_many_peers}
    assert {:ok, %{name: ^long}} = SQLite.peer(db, "hands", long)

    assert :ok = SQLite.put_peer(db, peer("mac"), 64, :infinity)
    assert :ok = SQLite.put_peer(db, peer("mac", "hands", new_key), 64, :infinity)
    assert {:ok, %{public_key: ^new_key, kind: "hands"}} = SQLite.peer(db, "hands", "mac")

    assert :ok = SQLite.put_peer(db, peer("mac", "client"), 64, :infinity)
    assert {:ok, peers} = SQLite.peers(db)
    assert length(peers) == 3

    assert :ok = SQLite.delete_peer(db, "hands", "mac", :infinity)
    assert SQLite.peer(db, "hands", "mac") == {:error, :not_found}
    assert SQLite.delete_peer(db, "hands", "mac", :infinity) == {:error, :not_found}

    # 64-row cap per kind: `long` is #1, `r2..r63` under cap, `r64` at cap, `r65` over.
    for n <- 2..63, do: assert(:ok = SQLite.put_peer(db, peer("r#{n}"), 64, :infinity))
    assert :ok = SQLite.put_peer(db, peer("r64"), 64, :infinity)
    assert SQLite.put_peer(db, peer("r65"), 64, :infinity) == {:error, :too_many_peers}
    :ok = SQLite.close(db)
  end

  test "records upsert, organize, enforce parent pairs, and preserve ownership" do
    db = open_mem(["ann", "bob"])
    {ann, bob} = {user("ann").id, user("bob").id}
    get = &SQLite.record(db, &1)

    # seen_record inserts with parent link and later updates only model and active_at.
    first = rec("SEENxxxxxxxx", ann, %{parent_id: "PARENTxxxxxx", parent_kind: "child"})
    assert :ok = SQLite.seen_record(db, first, :infinity)

    assert {:ok,
            %{
              owner: ^ann,
              model: "fake/echo",
              active_at: 10,
              parent_id: "PARENTxxxxxx",
              parent_kind: "child"
            }} = get.("SEENxxxxxxxx")

    :ok = SQLite.update_record(db, "SEENxxxxxxxx", %{title: "mine", labels: ["l"]}, :infinity)
    moved = rec("SEENxxxxxxxx", bob, %{model: "b/two", active_at: 20, created_at: 20})
    assert :ok = SQLite.seen_record(db, moved, :infinity)

    assert {:ok, row} = get.("SEENxxxxxxxx")
    assert %{owner: ^ann, cwd: "/w", model: "b/two", prompt: "", active_at: 20} = row
    assert %{title: "mine", created_at: 10, parent_id: "PARENTxxxxxx", parent_kind: "child"} = row
    assert SQLite.labels(db, ["SEENxxxxxxxx"]) == {:ok, %{"SEENxxxxxxxx" => ["l"]}}

    # Thread parent, plain nil pair, and schema CHECK refusal on half-pair.
    thread = rec("THREADxxxxxx", ann, %{parent_id: "SESSIONxxxxx", parent_kind: "thread"})
    :ok = SQLite.put_record(db, thread, 10_000, :infinity)
    assert {:ok, %{parent_id: "SESSIONxxxxx", parent_kind: "thread"}} = get.("THREADxxxxxx")
    :ok = SQLite.seen_record(db, rec("PLAINxxxxxxx", ann), :infinity)
    assert {:ok, %{parent_id: nil, parent_kind: nil}} = get.("PLAINxxxxxxx")

    half_sql =
      "INSERT INTO records (session_id, owner, cwd, model, active_at, created_at, " <>
        "updated_at, parent_id) VALUES ('HALFxxxxxxxx', '#{ann}', '/w', 'fake/echo', " <>
        "1, 1, 1, 'PARENTxxxxxx')"

    assert {:error, _} = Exqlite.Sqlite3.execute(db.db, half_sql)

    # ensure_records inserts missing rows and leaves existing rows unchanged.
    a = rec("Axxxxxxxxxxx", ann, %{cwd: "/a", prompt: "pa"})
    b = rec("Bxxxxxxxxxxx", ann, %{cwd: "/b", prompt: "pb", active_at: 20, created_at: 20})
    assert :ok = SQLite.ensure_records(db, [a], :infinity)
    :ok = SQLite.update_record(db, "Axxxxxxxxxxx", %{title: "t"}, :infinity)
    changed = %{a | prompt: "other", model: "b/two", active_at: 99}
    assert :ok = SQLite.ensure_records(db, [changed, b], :infinity)
    assert {:ok, a_row} = get.("Axxxxxxxxxxx")
    assert %{prompt: "pa", model: "fake/echo", active_at: 10, title: "t"} = a_row
    assert {:ok, %{prompt: "pb", active_at: 20, cwd: "/b"}} = get.("Bxxxxxxxxxxx")

    # put_record after a feed row sets the start's owner.
    assert :ok = SQLite.seen_record(db, rec("RACExxxxxxxx", bob), :infinity)
    start = rec("RACExxxxxxxx", ann, %{active_at: 20, created_at: 20})
    assert :ok = SQLite.put_record(db, start, 10_000, :infinity)
    assert {:ok, %{owner: ^ann, cwd: "/w", model: "fake/echo"}} = get.("RACExxxxxxxx")

    # organize_record sets inbox columns without touching updated_at; missing row is :not_found.
    org = &SQLite.organize_record(db, &1, &2, :infinity)
    changes = %{pinned: true, snoozed_until: 900, settled_at: 50, last_read_seq: 7}
    assert :ok = org.("Bxxxxxxxxxxx", changes)
    assert {:ok, %{updated_at: 20} = org_row} = get.("Bxxxxxxxxxxx")
    assert Map.take(org_row, Map.keys(changes)) == changes
    assert :ok = org.("Bxxxxxxxxxxx", %{})
    assert org.("AAAAAAAAAAAA", %{pinned: true}) == {:error, :not_found}
    :ok = SQLite.close(db)
  end

  test "owned/3 and search_scope/3 enforce visibility and index query plans" do
    db = open_mem(["own"])
    {own, ann, bob} = {user("own").id, user("ann").id, user("bob").id}

    owned_sql =
      "SELECT * FROM records WHERE owner = ?1 ORDER BY active_at DESC, session_id ASC LIMIT ?2"

    owned_details = plan_details(db, owned_sql, [own, 50])
    assert Enum.any?(owned_details, &String.contains?(&1, "records_owner_active_all"))
    refute Enum.any?(owned_details, &String.contains?(&1, "TEMP B-TREE"))

    # Single-user hub: default owner excludes nothing without enumerating its own records.
    :ok = SQLite.put_record(db, rec("OWN_PRIVxxxx", own), :none, :infinity)
    :ok = SQLite.put_record(db, rec("OWN_HUBxxxxx", own), :none, :infinity)
    :ok = SQLite.update_record(db, "OWN_HUBxxxxx", %{visibility: "hub"}, :infinity)
    assert SQLite.search_scope(db, own, true) == {:ok, {:except, []}}

    # Multi-user hub: default excludes foreign private; non-default sees own + shared 'hub'.
    for name <- ["ann", "bob"], do: :ok = SQLite.add_user(db, user(name), 64, :infinity)

    for {id, owner} <- [{"ANN_PRIVxxxx", ann}, {"ANN_HUBxxxxx", ann}, {"BOB_PRIVxxxx", bob}] do
      :ok = SQLite.put_record(db, rec(id, owner), :none, :infinity)
    end

    :ok = SQLite.update_record(db, "ANN_HUBxxxxx", %{visibility: "hub"}, :infinity)

    assert {:ok, {:except, excluded}} = SQLite.search_scope(db, own, true)
    assert MapSet.new(excluded) == MapSet.new(["ANN_PRIVxxxx", "BOB_PRIVxxxx"])

    assert {:ok, {:only, ann_allowed}} = SQLite.search_scope(db, ann, false)
    assert MapSet.new(ann_allowed) == MapSet.new(["ANN_PRIVxxxx", "ANN_HUBxxxxx", "OWN_HUBxxxxx"])

    assert {:ok, {:only, bob_allowed}} = SQLite.search_scope(db, bob, false)
    assert MapSet.new(bob_allowed) == MapSet.new(["BOB_PRIVxxxx", "ANN_HUBxxxxx", "OWN_HUBxxxxx"])

    scope_sql =
      "SELECT r.session_id FROM users u CROSS JOIN records r ON r.owner = u.id " <>
        "WHERE u.id != ?1 AND r.visibility != 'hub'"

    scope_details = plan_details(db, scope_sql, [own])
    refute Enum.any?(scope_details, &String.starts_with?(&1, "SCAN r"))
    assert Enum.any?(scope_details, &String.contains?(&1, "SEARCH r USING INDEX"))
    :ok = SQLite.close(db)
  end
end
