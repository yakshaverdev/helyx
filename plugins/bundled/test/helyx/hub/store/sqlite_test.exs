defmodule Helyx.Hub.Store.SQLiteTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub.Store.SQLite
  alias Helyx.Hub.Store.SQLite.{Query, Records}

  @moduletag :tmp_dir

  defp user(name),
    do: %{id: name <> String.duplicate("x", 12 - byte_size(name)), name: name, created_at: 1}

  defp token(id, user_id),
    do: %{id: id, user_id: user_id, name: "t", key: :crypto.hash(:sha256, id), created_at: 1}

  defp peer(name, kind \\ "hands", key \\ nil) do
    %{name: name, kind: kind, public_key: key || :crypto.strong_rand_bytes(32), created_at: 1}
  end

  defp open_shared(dir, users \\ []) do
    path = Path.join(dir, "shared_#{System.unique_integer([:positive])}.db")
    {:ok, cdb, cstmts} = Helyx.Store.Sqlite.open_and_prepare(path)
    :ok = Helyx.Store.Sqlite.release_and_close(cdb, cstmts)
    {:ok, db} = SQLite.open(path: path)
    for name <- users, do: :ok = SQLite.add_user(db, user(name), 64, :infinity)
    if users != [], do: :ok = SQLite.sync_sessions(db, user(hd(users)).id)
    db
  end

  defp insert_session(db, id, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, "/w")
    model = Keyword.get(opts, :model, "fake/echo")
    parent = Keyword.get(opts, :parent_session_id)
    prompt = Keyword.get(opts, :prompt)
    created_at = Keyword.get(opts, :created_at, 10)
    updated_at = Keyword.get(opts, :updated_at, created_at)

    sql =
      "INSERT INTO sessions (id, cwd, model, parent_session_id, prompt, created_at, updated_at) " <>
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)"

    :ok = Query.run(db, sql, [id, cwd, model, parent, prompt, created_at, updated_at])
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp check_v2(path, fun) do
    {:ok, db} = SQLite.open(path: path)

    assert Query.one(db, "SELECT version FROM _helyx_meta WHERE component = 'hub'", []) ==
             {:ok, [2]}

    fun.(db)
    :ok = SQLite.close(db)
  end

  defp plan_details(db, sql, args) do
    {:ok, plan} = Query.all(db, "EXPLAIN QUERY PLAN " <> sql, args)
    Enum.map(plan, &List.last/1)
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

    check_v2(path, fn db -> assert {:ok, [%{name: "ann"}]} = SQLite.users(db) end)

    # Old v1 mirrored Hub DBs are refused cleanly at open time.
    v1_db = Path.join(dir, "old_v1.db")
    {:ok, v1_raw} = Exqlite.Sqlite3.open(v1_db)

    :ok =
      Exqlite.Sqlite3.execute(
        v1_raw,
        "CREATE TABLE _helyx_meta (component TEXT PRIMARY KEY, version INTEGER NOT NULL) STRICT;" <>
          "INSERT INTO _helyx_meta (component, version) VALUES ('hub', 1)"
      )

    :ok = Exqlite.Sqlite3.close(v1_raw)
    assert SQLite.open(path: v1_db) == {:error, {:store_version, 1}}

    # Nil/empty path is rejected; Hub requires a file DB shared with Core.
    assert SQLite.open(path: nil) == {:error, {:invalid_option, :path}}
    assert SQLite.open(path: "") == {:error, {:invalid_option, :path}}

    # Unknown schema versions and unrecognized databases refuse to open.
    bad = Path.join(dir, "bad.db")
    {:ok, raw} = Exqlite.Sqlite3.open(bad)
    :ok = Exqlite.Sqlite3.execute(raw, "PRAGMA user_version = 2")
    :ok = Exqlite.Sqlite3.close(raw)
    assert SQLite.open(path: bad) == {:error, {:store_version, 2}}

    bad_meta = Path.join(dir, "bad_meta.db")
    {:ok, mraw} = Exqlite.Sqlite3.open(bad_meta)

    :ok =
      Exqlite.Sqlite3.execute(
        mraw,
        "CREATE TABLE _helyx_meta (component TEXT PRIMARY KEY, version INTEGER NOT NULL) STRICT;" <>
          "INSERT INTO _helyx_meta (component, version) VALUES ('hub', 99)"
      )

    :ok = Exqlite.Sqlite3.close(mraw)
    assert SQLite.open(path: bad_meta) == {:error, {:store_version, 99}}

    foreign = Path.join(dir, "foreign.db")
    {:ok, fraw} = Exqlite.Sqlite3.open(foreign)
    :ok = Exqlite.Sqlite3.execute(fraw, "CREATE TABLE other (x INTEGER)")
    :ok = Exqlite.Sqlite3.close(fraw)
    assert SQLite.open(path: foreign) == {:error, {:store_version, 0}}

    # Legacy PRAGMA user_version database without `_helyx_meta` is refused.
    legacy = Path.join(dir, "legacy.db")
    {:ok, lraw} = Exqlite.Sqlite3.open(legacy)

    :ok =
      Exqlite.Sqlite3.execute(lraw, "CREATE TABLE sessions (id TEXT); PRAGMA user_version = 1")

    :ok = Exqlite.Sqlite3.close(lraw)
    assert SQLite.open(path: legacy) == {:error, {:store_version, 1}}

    # Malformed non-STRICT `_helyx_meta` is refused without crashing.
    malformed = Path.join(dir, "malformed_meta.db")
    {:ok, mal_raw} = Exqlite.Sqlite3.open(malformed)

    :ok =
      Exqlite.Sqlite3.execute(
        mal_raw,
        "CREATE TABLE _helyx_meta (component, version); CREATE TABLE other (x INTEGER);"
      )

    :ok = Exqlite.Sqlite3.close(mal_raw)
    assert SQLite.open(path: malformed) == {:error, {:store_version, 0}}

    # Incomplete Hub schema (e.g. missing `tokens`) is refused.
    incomplete = Path.join(dir, "incomplete.db")
    {:ok, idb} = SQLite.open(path: incomplete)
    :ok = Exqlite.Sqlite3.execute(idb.db, "DROP TABLE tokens")
    :ok = SQLite.close(idb)
    assert SQLite.open(path: incomplete) == {:error, {:store_version, 2}}

    # Non-regular sidecar (e.g. directory at `-shm`) is refused without altering its mode.
    bad_sidecar = Path.join(dir, "sidecar.db")
    File.mkdir!(bad_sidecar <> "-shm")
    File.chmod!(bad_sidecar <> "-shm", 0o750)
    assert SQLite.open(path: bad_sidecar) == {:error, {:invalid_option, :path}}
    assert mode(bad_sidecar <> "-shm") == 0o750

    # Read-only valid Hub DB (even opened concurrently) and read-only WAL recover to writable 0600.
    File.chmod!(path, 0o444)

    ro_results =
      1..4
      |> Enum.map(fn _ -> Task.async(fn -> SQLite.open(path: path) end) end)
      |> Task.await_many(10_000)

    assert mode(path) == 0o600
    assert Enum.all?(ro_results, &match?({:ok, _}, &1)), inspect(ro_results)

    for {{:ok, ro_db}, idx} <- Enum.with_index(ro_results) do
      assert :ok = SQLite.add_user(ro_db, user("ro#{idx}"), 64, :infinity)
      :ok = SQLite.close(ro_db)
    end

    File.write!(path <> "-wal", "")
    File.chmod!(path <> "-wal", 0o444)
    {:ok, wal_db} = SQLite.open(path: path)
    assert mode(path <> "-wal") == 0o600
    assert :ok = SQLite.add_user(wal_db, user("wal"), 64, :infinity)
    :ok = SQLite.close(wal_db)
  end

  test "concurrent Core and Hub opens on a brand-new shared helyx.db all succeed", %{tmp_dir: dir} do
    path = Path.join(dir, "helyx.db")

    hub_tasks = Enum.map(1..4, fn _ -> Task.async(fn -> {:hub, SQLite.open(path: path)} end) end)

    core_tasks =
      Enum.map(1..4, fn _ ->
        Task.async(fn -> {:core, Helyx.Store.Sqlite.open_and_prepare(path)} end)
      end)

    results = Task.await_many(hub_tasks ++ core_tasks, 10_000)

    for result <- results do
      case result do
        {:hub, {:ok, db}} ->
          assert {:ok, _} = SQLite.users(db)
          :ok = SQLite.close(db)

        {:core, {:ok, db, stmts}} ->
          :ok = Helyx.Store.Sqlite.release_and_close(db, stmts)

        other ->
          flunk("unexpected open result: #{inspect(other)}")
      end
    end

    {:ok, db} = SQLite.open(path: path)

    assert Query.all(db, "SELECT component, version FROM _helyx_meta ORDER BY component", []) ==
             {:ok, [["core", 1], ["hub", 2]]}

    :ok = SQLite.close(db)

    # Core-first followed by 8 concurrent Hub opens never hits a split-snapshot version error.
    core_first = Path.join(dir, "core_first.db")
    {:ok, cdb, cstmts} = Helyx.Store.Sqlite.open_and_prepare(core_first)
    :ok = Helyx.Store.Sqlite.release_and_close(cdb, cstmts)

    hub_results =
      1..8
      |> Enum.map(fn _ -> Task.async(fn -> SQLite.open(path: core_first) end) end)
      |> Task.await_many(10_000)

    assert Enum.all?(hub_results, &match?({:ok, _}, &1)), inspect(hub_results)
    for {:ok, hdb} <- hub_results, do: :ok = SQLite.close(hdb)
  end

  test "expired deadlines roll back writes and failed queries return :failed", %{tmp_dir: dir} do
    db = open_shared(dir)
    past = System.monotonic_time(:millisecond)
    ann = user("ann").id

    assert SQLite.add_user(db, user("ann"), 64, past) == {:error, :timeout}
    assert SQLite.users(db) == {:ok, []}

    :ok = SQLite.add_user(db, user("ann"), 64, past + 60_000)
    assert SQLite.add_token(db, token("t1", ann), 16, past) == {:error, :timeout}
    assert SQLite.tokens(db, ann) == {:ok, []}

    :ok = SQLite.add_token(db, token("t1", ann), 16, :infinity)
    assert SQLite.revoke_token(db, :any, "t1", past) == {:error, :timeout}
    assert SQLite.remove_user(db, ann, ann, past) == {:error, :timeout}
    assert {:ok, %{id: "t1"}} = SQLite.token(db, "t1")

    :ok = Exqlite.Sqlite3.execute(db.db, "DROP TABLE tokens")
    assert SQLite.tokens(db, "u") == {:error, :failed}
    assert SQLite.add_token(db, token("t2", "u"), 2, :infinity) == {:error, :failed}
    :ok = SQLite.close(db)
  end

  test "users and tokens enforce caps, uniqueness, scoping, ordering, and cascade",
       %{tmp_dir: dir} do
    db = open_shared(dir)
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
    assert SQLite.remove_user(db, a, b, :infinity) == :ok
    assert SQLite.token(db, "t4") == {:error, :not_found}
    assert SQLite.remove_user(db, a, b, :infinity) == {:error, :not_found}
    :ok = SQLite.close(db)
  end

  test "projects keep icons and enforce unique names on update", %{tmp_dir: dir} do
    db = open_shared(dir, ["ann"])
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

  test "peers enforce cap, 64-byte names, key replacement, kind isolation, and delete",
       %{tmp_dir: dir} do
    db = open_shared(dir)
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

  test "records track sessions 1:1 via trigger, cascade on session delete, reset on delete/remove_user, and organize",
       %{tmp_dir: dir} do
    db = open_shared(dir)
    {own, ann} = {user("own").id, user("ann").id}

    # Pre-existing sessions inserted before sync_sessions are backfilled atomically.
    insert_session(db, "PRExxxxxxxxx", prompt: "pre")
    for name <- ["own", "ann"], do: :ok = SQLite.add_user(db, user(name), 64, :infinity)
    :ok = SQLite.sync_sessions(db, own)
    get = &SQLite.record(db, &1)
    assert {:ok, %{owner: ^own, prompt: "pre"}} = get.("PRExxxxxxxxx")

    # New sessions automatically get a 1:1 record via the `sessions` insert trigger.
    insert_session(db, "CHILDxxxxxxx", parent_session_id: "PARENTxxxxxx", prompt: "hi")

    assert {:ok,
            %{
              owner: ^own,
              model: "fake/echo",
              prompt: "hi",
              active_at: 10,
              created_at: 10,
              updated_at: 10,
              parent_id: "PARENTxxxxxx",
              parent_kind: "child"
            }} = get.("CHILDxxxxxxx")

    # put_record sets explicit owner & thread_of, and rejects missing session rows.
    assert SQLite.put_record(db, "MISSINGxxxxx", ann, nil, 10_000, :infinity) ==
             {:error, :not_found}

    insert_session(db, "THREADxxxxxx")
    :ok = SQLite.put_record(db, "THREADxxxxxx", ann, "SESSIONxxxxx", 10_000, :infinity)

    assert {:ok, %{owner: ^ann, parent_id: "SESSIONxxxxx", parent_kind: "thread"}} =
             get.("THREADxxxxxx")

    # delete_record resets Hub metadata & labels and returns ownership to default owner.
    :ok =
      SQLite.update_record(
        db,
        "THREADxxxxxx",
        %{title: "t", visibility: "hub", labels: ["l"]},
        :infinity
      )

    assert :ok = SQLite.delete_record(db, "THREADxxxxxx", own, :infinity)

    assert {:ok, %{owner: ^own, title: "", visibility: "private", parent_id: nil}} =
             get.("THREADxxxxxx")

    assert {:ok, %{}} = SQLite.labels(db, ["THREADxxxxxx"])

    # Deleting a session cascades its Hub record and labels via ON DELETE CASCADE.
    insert_session(db, "NULLxxxxxxxx", cwd: nil)
    :ok = SQLite.put_record(db, "NULLxxxxxxxx", ann, nil, :none, :infinity)
    :ok = SQLite.update_record(db, "NULLxxxxxxxx", %{labels: ["important"]}, :infinity)
    assert {:ok, %{cwd: nil}} = get.("NULLxxxxxxxx")
    assert {:ok, %{"NULLxxxxxxxx" => ["important"]}} = SQLite.labels(db, ["NULLxxxxxxxx"])
    :ok = Query.run(db, "DELETE FROM sessions WHERE id = ?1", ["NULLxxxxxxxx"])
    assert get.("NULLxxxxxxxx") == {:error, :not_found}
    assert {:ok, %{}} = SQLite.labels(db, ["NULLxxxxxxxx"])

    # organize_record updates inbox columns without touching updated_at; missing session is :not_found.
    insert_session(db, "Bxxxxxxxxxxx", cwd: "/b", prompt: "pb", created_at: 20, updated_at: 20)
    org = &SQLite.organize_record(db, &1, &2, :infinity)
    changes = %{pinned: true, snoozed_until: 900, settled_at: 50, last_read_seq: 7}
    assert :ok = org.("Bxxxxxxxxxxx", changes)
    assert {:ok, %{updated_at: 20} = org_row} = get.("Bxxxxxxxxxxx")
    assert Map.take(org_row, Map.keys(changes)) == changes
    assert :ok = SQLite.reset_read_seq(db, "Bxxxxxxxxxxx", :infinity)
    assert {:ok, %{last_read_seq: 0}} = get.("Bxxxxxxxxxxx")
    assert :ok = org.("Bxxxxxxxxxxx", %{})
    assert org.("AAAAAAAAAAAA", %{pinned: true}) == {:error, :not_found}

    # remove_user resets owned records & labels back to default owner before deleting the user.
    insert_session(db, "ANN_KEEPxxxx", created_at: 30, updated_at: 30)
    :ok = SQLite.put_record(db, "ANN_KEEPxxxx", ann, nil, :none, :infinity)
    :ok = SQLite.update_record(db, "ANN_KEEPxxxx", %{title: "ann", labels: ["x"]}, :infinity)
    assert :ok = SQLite.remove_user(db, ann, own, :infinity)
    assert {:ok, %{owner: ^own, title: "", updated_at: 30}} = get.("ANN_KEEPxxxx")
    assert {:ok, %{}} = SQLite.labels(db, ["ANN_KEEPxxxx"])
    :ok = SQLite.close(db)
  end

  test "search_scope/3 enforces visibility and index query plans", %{tmp_dir: dir} do
    db = open_shared(dir, ["own"])
    {own, ann, bob} = {user("own").id, user("ann").id, user("bob").id}

    # Single-user hub: default owner excludes nothing without enumerating its own records.
    insert_session(db, "OWN_PRIVxxxx")
    insert_session(db, "OWN_HUBxxxxx")
    :ok = SQLite.update_record(db, "OWN_HUBxxxxx", %{visibility: "hub"}, :infinity)
    assert SQLite.search_scope(db, own, true) == {:ok, {:except, []}}

    # Multi-user hub: default excludes foreign private; non-default sees own + shared 'hub'.
    for name <- ["ann", "bob"], do: :ok = SQLite.add_user(db, user(name), 64, :infinity)

    for {id, owner} <- [{"ANN_PRIVxxxx", ann}, {"ANN_HUBxxxxx", ann}, {"BOB_PRIVxxxx", bob}] do
      insert_session(db, id)
      :ok = SQLite.put_record(db, id, owner, nil, :none, :infinity)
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

    # Search streams use `records_owner` and `records_visibility` without temp B-tree sorts.
    own_sql =
      "SELECT s.id FROM records r JOIN sessions s ON s.id = r.session_id " <>
        "WHERE r.owner = ?1 ORDER BY r.updated_at DESC, r.session_id ASC LIMIT 51"

    own_details = plan_details(db, own_sql, [own])
    assert Enum.any?(own_details, &String.contains?(&1, "records_owner"))
    refute Enum.any?(own_details, &String.contains?(&1, "TEMP B-TREE"))

    hub_sql =
      "SELECT s.id FROM records r JOIN sessions s ON s.id = r.session_id " <>
        "WHERE r.visibility = 'hub' ORDER BY r.updated_at DESC, r.session_id ASC LIMIT 51"

    hub_details = plan_details(db, hub_sql, [])
    assert Enum.any?(hub_details, &String.contains?(&1, "records_visibility"))
    refute Enum.any?(hub_details, &String.contains?(&1, "TEMP B-TREE"))

    # Dense queries drive from `sessions` indexes without temp B-tree sorts; sparse queries drive
    # from `records` indexes (including MULTI-INDEX OR when shared `"hub"` rows exist).
    {owned_dense_sql, owned_dense_args} = Records.owned_query(false, own, 257)
    owned_dense_plan = plan_details(db, owned_dense_sql, owned_dense_args)
    assert Enum.any?(owned_dense_plan, &String.contains?(&1, "idx_sessions_updated"))
    refute Enum.any?(owned_dense_plan, &String.contains?(&1, "TEMP B-TREE"))

    {owned_tie_sql, owned_tie_args} = Records.owned_tie_query(100, own, 2)
    owned_tie_plan = plan_details(db, owned_tie_sql, owned_tie_args)
    assert Enum.any?(owned_tie_plan, &String.contains?(&1, "idx_sessions_updated"))
    refute Enum.any?(owned_tie_plan, &String.contains?(&1, "TEMP B-TREE"))

    {owned_sparse_sql, owned_sparse_args} = Records.owned_query(true, ann, 257)
    owned_sparse_plan = plan_details(db, owned_sparse_sql, owned_sparse_args)
    assert Enum.any?(owned_sparse_plan, &String.contains?(&1, "records_owner"))

    {saved_dense_sql, saved_dense_args} = Records.saved_query(false, own, nil, nil, 51)
    saved_dense_plan = plan_details(db, saved_dense_sql, saved_dense_args)
    assert Enum.any?(saved_dense_plan, &String.contains?(&1, "idx_sessions_updated"))
    refute Enum.any?(saved_dense_plan, &String.contains?(&1, "TEMP B-TREE"))

    {saved_cwd_sql, saved_cwd_args} = Records.saved_query(false, own, "/w", nil, 51)
    saved_cwd_plan = plan_details(db, saved_cwd_sql, saved_cwd_args)
    assert Enum.any?(saved_cwd_plan, &String.contains?(&1, "idx_sessions_cwd_updated"))
    refute Enum.any?(saved_cwd_plan, &String.contains?(&1, "TEMP B-TREE"))

    {saved_sparse_sql, saved_sparse_args} = Records.saved_query(true, bob, nil, nil, 51)
    saved_sparse_plan = plan_details(db, saved_sparse_sql, saved_sparse_args)
    assert Enum.any?(saved_sparse_plan, &String.contains?(&1, "MULTI-INDEX OR"))
    assert Enum.any?(saved_sparse_plan, &String.contains?(&1, "records_owner"))
    assert Enum.any?(saved_sparse_plan, &String.contains?(&1, "records_visibility"))
    refute Enum.any?(saved_sparse_plan, &String.starts_with?(&1, "SCAN s"))

    {newest_dense_sql, newest_dense_args} = Records.newest_query(false, own, "/w")
    newest_dense_plan = plan_details(db, newest_dense_sql, newest_dense_args)
    assert Enum.any?(newest_dense_plan, &String.contains?(&1, "idx_sessions_cwd_updated"))
    refute Enum.any?(newest_dense_plan, &String.contains?(&1, "TEMP B-TREE"))

    {newest_sparse_sql, newest_sparse_args} = Records.newest_query(true, ann, "/w")
    newest_sparse_plan = plan_details(db, newest_sparse_sql, newest_sparse_args)
    assert Enum.any?(newest_sparse_plan, &String.contains?(&1, "records_owner"))

    :ok = SQLite.close(db)
  end

  test "dense owned breaks timestamp ties ascending at page boundary and sparse ratio holds above 1,000 rows",
       %{tmp_dir: dir} do
    db = open_shared(dir, ["own", "ann", "bob"])
    {own, ann, bob} = {user("own").id, user("ann").id, user("bob").id}

    # Exceed `@sparse_low` (1_000) so `own` takes the dense `idx_sessions_updated` two-step path.
    :ok =
      Query.transaction(db, :infinity, fn ->
        for i <- 1..1_005 do
          id = "OLD" <> String.pad_leading(Integer.to_string(i), 9, "0")
          insert_session(db, id, cwd: "/w", created_at: 50, updated_at: 50)
        end

        for id <- ["000000000001", "000000000002", "000000000003"] do
          insert_session(db, id, cwd: "/w", created_at: 100, updated_at: 100)
        end

        for i <- 1..255 do
          id = "NEW" <> String.pad_leading(Integer.to_string(i), 9, "0")
          insert_session(db, id, cwd: "/w", created_at: 200, updated_at: 200)
        end

        :ok
      end)

    assert Records.sparse_owned?(db, own) == {:ok, false}
    assert {:ok, owned} = SQLite.owned(db, own, 257)
    assert length(owned) == 257
    assert Enum.at(owned, 255).session_id == "000000000001"
    assert Enum.at(owned, 256).session_id == "000000000002"

    # Sparse non-default user with one own session and one shared `"hub"` session.
    insert_session(db, "ANN_OWNxxxxx", cwd: "/w", created_at: 150, updated_at: 150)
    :ok = SQLite.put_record(db, "ANN_OWNxxxxx", ann, nil, 10_000, :infinity)
    :ok = SQLite.update_record(db, "NEW000000001", %{visibility: "hub"}, :infinity)

    for id <- ["ANN_OWNxxxxx", "NEW000000001"] do
      :ok =
        Query.run(
          db,
          "INSERT INTO session_entries (session_id, type, timestamp, payload) VALUES (?1, 'message', '2026-01-01T00:00:00Z', '{}')",
          [id]
        )
    end

    assert {:ok, [%{session_id: "NEW000000001"}, %{session_id: "ANN_OWNxxxxx"}]} =
             SQLite.saved(db, ann, "/w", nil, 10)

    assert {:ok, %{session_id: "ANN_OWNxxxxx"}} = SQLite.newest(db, ann, "/w")

    # Above `@sparse_low` (1,001 own rows or 1 own + 1,000 shared rows) still selects records-first
    # when those rows are <= 25% of the database.
    :ok =
      Query.transaction(db, :infinity, fn ->
        :ok =
          Query.exec(db, """
          WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 3000)
          INSERT INTO sessions (id, cwd, model, prompt, created_at, updated_at)
          SELECT printf('OWN%09d', x), '/w', 'm', '', 300, 300 FROM cnt
          """)

        :ok =
          Query.run(
            db,
            "UPDATE records SET owner = ?1 WHERE session_id LIKE 'OLD%' AND session_id <= 'OLD000001000'",
            [ann]
          )

        :ok =
          Query.run(
            db,
            "UPDATE records SET visibility = 'hub' WHERE session_id LIKE 'OWN%' AND session_id <= 'OWN000000999'",
            []
          )

        insert_session(db, "BOB_OWNxxxxx", cwd: "/w", created_at: 10, updated_at: 10)

        :ok =
          Query.run(db, "UPDATE records SET owner = ?1 WHERE session_id = 'BOB_OWNxxxxx'", [bob])

        :ok
      end)

    assert Records.sparse_owned?(db, ann) == {:ok, true}
    assert Records.sparse_readable?(db, bob) == {:ok, true}
    assert Records.sparse_owned?(db, own) == {:ok, false}

    :ok = SQLite.close(db)
  end

  test "saved and newest exclude 0-message and child sessions and cut prompts on UTF-8 boundary",
       %{tmp_dir: dir} do
    db = open_shared(dir, ["own"])
    own = user("own").id

    for {id, at} <- [{"VAL1xxxxxxxx", 10}, {"VAL2xxxxxxxx", 20}] do
      insert_session(db, id,
        cwd: "/w",
        prompt: String.duplicate("a", 1_021) <> "😀tail",
        created_at: at,
        updated_at: at
      )

      :ok =
        Query.run(
          db,
          "INSERT INTO session_entries (session_id, type, timestamp, payload) VALUES (?1, 'message', '2026-01-01T00:00:00Z', '{}')",
          [id]
        )
    end

    insert_session(db, "EMPTYxxxxxxx", cwd: "/w", created_at: 50, updated_at: 50)

    insert_session(db, "CHILDxxxxxxx",
      cwd: "/w",
      parent_session_id: "VAL2xxxxxxxx",
      created_at: 60,
      updated_at: 60
    )

    :ok =
      Query.run(
        db,
        "INSERT INTO session_entries (session_id, type, timestamp, payload) VALUES ('CHILDxxxxxxx', 'message', '2026-01-01T00:00:00Z', '{}')",
        []
      )

    expected_prompt = String.duplicate("a", 1_021)

    assert {:ok,
            [
              %{session_id: "VAL2xxxxxxxx", prompt: ^expected_prompt},
              %{session_id: "VAL1xxxxxxxx"}
            ]} = SQLite.saved(db, own, "/w", nil, 2)

    assert {:ok, %{session_id: "VAL2xxxxxxxx"}} = SQLite.newest(db, own, "/w")

    assert {:ok, [%{session_id: "CHILDxxxxxxx"}, %{session_id: "EMPTYxxxxxxx"}]} =
             SQLite.search(db, own, %{limit: 1})

    assert {:ok, owned} = SQLite.owned(db, own, 4)

    assert Enum.map(owned, & &1.session_id) ==
             ~w(CHILDxxxxxxx EMPTYxxxxxxx VAL2xxxxxxxx VAL1xxxxxxxx)

    :ok = SQLite.close(db)
  end
end
