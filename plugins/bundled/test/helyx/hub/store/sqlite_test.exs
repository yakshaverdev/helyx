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

  defp check_v1(path, fun) do
    {:ok, db} = SQLite.open(path: path)

    assert Query.one(db, "SELECT version FROM _helyx_meta WHERE component = 'hub'", []) ==
             {:ok, [1]}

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

    check_v1(path, fn db -> assert {:ok, [%{name: "ann"}]} = SQLite.users(db) end)

    # In-memory store ends with its connection.
    :ok = SQLite.close(open_mem(["ann"]))
    mem = open_mem()
    assert SQLite.users(mem) == {:ok, []}
    :ok = SQLite.close(mem)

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
    assert SQLite.open(path: incomplete) == {:error, {:store_version, 1}}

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
             {:ok, [["core", 1], ["hub", 1]]}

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

    # Thread parent, NULL cwd, label cascade, and schema CHECK refusal on half-pair.
    thread = rec("THREADxxxxxx", ann, %{parent_id: "SESSIONxxxxx", parent_kind: "thread"})
    :ok = SQLite.put_record(db, thread, 10_000, :infinity)
    assert {:ok, %{parent_id: "SESSIONxxxxx", parent_kind: "thread"}} = get.("THREADxxxxxx")
    :ok = SQLite.put_record(db, rec("NULLxxxxxxxx", ann, %{cwd: nil}), :none, :infinity)
    :ok = SQLite.update_record(db, "NULLxxxxxxxx", %{labels: ["important"]}, :infinity)
    assert {:ok, %{cwd: nil}} = get.("NULLxxxxxxxx")
    assert {:ok, %{"NULLxxxxxxxx" => ["important"]}} = SQLite.labels(db, ["NULLxxxxxxxx"])
    :ok = SQLite.delete_record(db, "NULLxxxxxxxx", :infinity)
    assert {:ok, %{}} = SQLite.labels(db, ["NULLxxxxxxxx"])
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
