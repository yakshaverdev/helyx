defmodule Helyx.Hub.Store.SQLiteTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub.Store.SQLite
  alias Helyx.Hub.Store.SQLite.{Query, Records}

  @moduletag :tmp_dir

  defp peer(name, kind \\ "hands", key \\ nil) do
    %{name: name, kind: kind, public_key: key || :crypto.strong_rand_bytes(32), created_at: 1}
  end

  defp open_shared(dir) do
    path = Path.join(dir, "shared_#{System.unique_integer([:positive])}.db")
    {:ok, cdb, cstmts} = Helyx.Store.Sqlite.open_and_prepare(path)
    :ok = Helyx.Store.Sqlite.release_and_close(cdb, cstmts)
    {:ok, db} = SQLite.open(path: path)
    :ok = SQLite.sync_sessions(db)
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

  defp plan_details(db, sql, args) do
    {:ok, plan} = Query.all(db, "EXPLAIN QUERY PLAN " <> sql, args)
    Enum.map(plan, &List.last/1)
  end

  test "file mode, WAL pragmas, persistence, and version guard", %{tmp_dir: dir} do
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
    :ok = SQLite.put_peer(db1, peer("phone", "client"), 64, :infinity)
    assert mode(path <> "-wal") == 0o600
    {:ok, db2} = SQLite.open(path: path)
    assert {:ok, [%{name: "phone"}]} = SQLite.peers(db2)
    :ok = SQLite.close(db2)
    :ok = SQLite.close(db1)

    {:ok, db3} = SQLite.open(path: path)

    assert Query.one(db3, "SELECT version FROM _helyx_meta WHERE component = 'hub'", []) ==
             {:ok, [3]}

    assert {:ok, [%{name: "phone"}]} = SQLite.peers(db3)
    :ok = SQLite.close(db3)

    # Prior Hub schema versions (v1, v2) and unknown versions are refused cleanly.
    for v <- [1, 2, 99] do
      old_db = Path.join(dir, "old_v#{v}.db")
      {:ok, raw} = Exqlite.Sqlite3.open(old_db)

      :ok =
        Exqlite.Sqlite3.execute(
          raw,
          "CREATE TABLE _helyx_meta (component TEXT PRIMARY KEY, version INTEGER NOT NULL) STRICT;" <>
            "INSERT INTO _helyx_meta (component, version) VALUES ('hub', #{v})"
        )

      :ok = Exqlite.Sqlite3.close(raw)
      assert SQLite.open(path: old_db) == {:error, {:store_version, v}}
    end

    assert SQLite.open(path: nil) == {:error, {:invalid_option, :path}}
    assert SQLite.open(path: "") == {:error, {:invalid_option, :path}}

    foreign = Path.join(dir, "foreign.db")
    {:ok, fraw} = Exqlite.Sqlite3.open(foreign)
    :ok = Exqlite.Sqlite3.execute(fraw, "CREATE TABLE other (x INTEGER)")
    :ok = Exqlite.Sqlite3.close(fraw)
    assert SQLite.open(path: foreign) == {:error, {:store_version, 0}}

    # Incomplete Hub schema (e.g. missing `peers`) is refused.
    incomplete = Path.join(dir, "incomplete.db")
    {:ok, idb} = SQLite.open(path: incomplete)
    :ok = Exqlite.Sqlite3.execute(idb.db, "DROP TABLE peers")
    :ok = SQLite.close(idb)
    assert SQLite.open(path: incomplete) == {:error, {:store_version, 3}}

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
      assert :ok = SQLite.put_peer(ro_db, peer("ro#{idx}", "client"), 64, :infinity)
      :ok = SQLite.close(ro_db)
    end

    File.write!(path <> "-wal", "")
    File.chmod!(path <> "-wal", 0o444)
    {:ok, wal_db} = SQLite.open(path: path)
    assert mode(path <> "-wal") == 0o600
    assert :ok = SQLite.put_peer(wal_db, peer("wal", "client"), 64, :infinity)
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
          assert {:ok, _} = SQLite.peers(db)
          :ok = SQLite.close(db)

        {:core, {:ok, db, stmts}} ->
          :ok = Helyx.Store.Sqlite.release_and_close(db, stmts)

        other ->
          flunk("unexpected open result: #{inspect(other)}")
      end
    end

    {:ok, db} = SQLite.open(path: path)

    assert Query.all(db, "SELECT component, version FROM _helyx_meta ORDER BY component", []) ==
             {:ok, [["core", 1], ["hub", 3]]}

    :ok = SQLite.close(db)
  end

  test "expired deadlines roll back writes and failed queries return :failed", %{tmp_dir: dir} do
    db = open_shared(dir)
    past = System.monotonic_time(:millisecond)

    assert SQLite.put_peer(db, peer("phone", "client"), 64, past) == {:error, :timeout}
    assert SQLite.peers(db) == {:ok, []}

    :ok = SQLite.put_peer(db, peer("phone", "client"), 64, past + 60_000)
    assert SQLite.delete_peer(db, "client", "phone", past) == {:error, :timeout}
    assert {:ok, [%{name: "phone"}]} = SQLite.peers(db)

    :ok = Exqlite.Sqlite3.execute(db.db, "DROP TABLE peers")
    assert SQLite.peers(db) == {:error, :failed}
    :ok = SQLite.close(db)
  end

  test "projects keep icons and enforce unique names on update", %{tmp_dir: dir} do
    db = open_shared(dir)
    a = %{id: "Axxxxxxxxxxx", name: "a", icon: "🚀", created_at: 1}
    b = %{id: "Bxxxxxxxxxxx", name: "b", icon: nil, created_at: 1}
    upd = &SQLite.update_project(db, &1, &2, :infinity)

    :ok = SQLite.put_project(db, a, 64, :infinity)
    :ok = SQLite.put_project(db, b, 64, :infinity)
    assert {:ok, [%{name: "a", icon: "🚀"}, %{name: "b", icon: nil}]} = SQLite.projects(db)

    assert :ok = upd.(a.id, %{name: "c"})
    assert {:ok, %{name: "c", icon: "🚀"}} = SQLite.project(db, a.id)
    assert :ok = upd.(a.id, %{name: "d", icon: nil})
    assert {:ok, %{name: "d", icon: nil}} = SQLite.project(db, a.id)
    assert upd.(a.id, %{name: "b", icon: "x"}) == {:error, :name_taken}
    assert {:ok, %{name: "d", icon: nil}} = SQLite.project(db, a.id)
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

    for n <- 2..63, do: assert(:ok = SQLite.put_peer(db, peer("r#{n}"), 64, :infinity))
    assert :ok = SQLite.put_peer(db, peer("r64"), 64, :infinity)
    assert SQLite.put_peer(db, peer("r65"), 64, :infinity) == {:error, :too_many_peers}
    :ok = SQLite.close(db)
  end

  test "records track sessions 1:1 via trigger, cascade on session delete, reset on delete, and organize",
       %{tmp_dir: dir} do
    path = Path.join(dir, "trigger.db")
    {:ok, cdb, cstmts} = Helyx.Store.Sqlite.open_and_prepare(path)
    :ok = Helyx.Store.Sqlite.release_and_close(cdb, cstmts)
    {:ok, db} = SQLite.open(path: path)

    # Pre-existing sessions inserted before sync_sessions are backfilled atomically.
    insert_session(db, "PRExxxxxxxxx", prompt: "pre")
    :ok = SQLite.sync_sessions(db)
    get = &SQLite.record(db, &1)
    assert {:ok, %{prompt: "pre"}} = get.("PRExxxxxxxxx")

    # New sessions automatically get a 1:1 record via the `sessions` insert trigger.
    insert_session(db, "CHILDxxxxxxx", parent_session_id: "PARENTxxxxxx", prompt: "hi")

    assert {:ok,
            %{
              model: "fake/echo",
              prompt: "hi",
              active_at: 10,
              created_at: 10,
              updated_at: 10,
              parent_id: "PARENTxxxxxx",
              parent_kind: "child"
            }} = get.("CHILDxxxxxxx")

    # set_thread_of sets thread link and rejects missing session rows.
    assert SQLite.set_thread_of(db, "MISSINGxxxxx", "PARENTxxxxxx", :infinity) ==
             {:error, :not_found}

    insert_session(db, "THREADxxxxxx")
    :ok = SQLite.set_thread_of(db, "THREADxxxxxx", "SESSIONxxxxx", :infinity)
    assert {:ok, %{parent_id: "SESSIONxxxxx", parent_kind: "thread"}} = get.("THREADxxxxxx")

    # delete_record resets Hub metadata & labels while preserving the 1:1 row.
    :ok = SQLite.update_record(db, "THREADxxxxxx", %{title: "t", labels: ["l"]}, :infinity)
    assert :ok = SQLite.delete_record(db, "THREADxxxxxx", :infinity)
    assert {:ok, %{title: "", parent_id: nil}} = get.("THREADxxxxxx")
    assert {:ok, %{}} = SQLite.labels(db, ["THREADxxxxxx"])

    # Deleting a session cascades its Hub record and labels via ON DELETE CASCADE.
    insert_session(db, "NULLxxxxxxxx", cwd: nil)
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
    :ok = SQLite.close(db)
  end

  test "owned and search query plans use indexes without temp B-trees and break ties ascending",
       %{tmp_dir: dir} do
    db = open_shared(dir)

    :ok =
      Query.transaction(db, :infinity, fn ->
        for id <- ["000000000001", "000000000002", "000000000003"] do
          insert_session(db, id, cwd: "/w", created_at: 100, updated_at: 100)
        end

        for i <- 1..255 do
          id = "NEW" <> String.pad_leading(Integer.to_string(i), 9, "0")
          insert_session(db, id, cwd: "/w", created_at: 200, updated_at: 200)
        end

        :ok
      end)

    {owned_sql, owned_args} = Records.owned_query(257)
    owned_plan = plan_details(db, owned_sql, owned_args)
    assert Enum.any?(owned_plan, &String.contains?(&1, "idx_sessions_updated"))
    refute Enum.any?(owned_plan, &String.contains?(&1, "TEMP B-TREE"))

    {tie_sql, tie_args} = Records.owned_tie_query(100, 2)
    tie_plan = plan_details(db, tie_sql, tie_args)
    assert Enum.any?(tie_plan, &String.contains?(&1, "idx_sessions_updated"))
    refute Enum.any?(tie_plan, &String.contains?(&1, "TEMP B-TREE"))

    search_sql =
      "SELECT s.id FROM records r JOIN sessions s ON s.id = r.session_id " <>
        "ORDER BY r.updated_at DESC, r.session_id ASC LIMIT 51"

    search_plan = plan_details(db, search_sql, [])
    assert Enum.any?(search_plan, &String.contains?(&1, "records_updated"))
    refute Enum.any?(search_plan, &String.contains?(&1, "TEMP B-TREE"))

    assert {:ok, owned} = SQLite.owned(db, 257)
    assert length(owned) == 257
    assert Enum.at(owned, 255).session_id == "000000000001"
    assert Enum.at(owned, 256).session_id == "000000000002"
    :ok = SQLite.close(db)
  end
end
