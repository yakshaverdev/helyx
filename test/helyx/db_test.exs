defmodule Helyx.DBTest do
  use ExUnit.Case, async: true

  alias Helyx.DB
  alias Helyx.DB.Server

  @moduletag :tmp_dir

  test "Helyx.DB.Server isolates app.db, runs init schema, rolls back missing tables, and serves concurrent WAL reads",
       %{tmp_dir: dir} do
    db_name = :"test_product_db_#{System.unique_integer([:positive])}"
    ddl = "CREATE TABLE app_notes (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT NOT NULL);"

    init_fn = fn conn -> DB.ensure_schema(conn, "app.notes", ["app_notes"], 1, ddl) end
    pid = start_supervised!({Server, data_dir: dir, name: db_name, init: init_fn})

    db_file = Path.join(dir, "app.db")
    assert File.regular?(db_file)
    assert Bitwise.band(File.stat!(db_file).mode, 0o777) == 0o600

    # Schema initialized at boot; re-running ensure_schema is idempotent and version mismatch errors.
    assert :ok = DB.ensure_schema(db_name, "app.notes", ["app_notes"], 1, ddl)
    assert {:error, {:version, 1}} = DB.ensure_schema(db_name, "app.notes", ["app_notes"], 2, ddl)

    # Mismatched required_tables returns {:missing_tables, ...} and rolls back the partial DDL.
    assert {:error, {:missing_tables, ["missing_table"]}} =
             DB.ensure_schema(
               db_name,
               "app.bad",
               ["missing_table"],
               1,
               "CREATE TABLE wrong_name (id INTEGER PRIMARY KEY);"
             )

    assert {:ok, []} =
             DB.all(db_name, "SELECT name FROM sqlite_schema WHERE name = 'wrong_name'", [])

    assert {:ok, 1} =
             DB.transaction(db_name, fn conn ->
               with :ok <- DB.run(conn, "INSERT INTO app_notes (body) VALUES (?1)", ["first"]),
                    {:ok, [id]} <- DB.one(conn, "SELECT last_insert_rowid()", []) do
                 {:ok, id}
               end
             end)

    # Reads work by registered name, pid, or direct file path.
    for target <- [db_name, pid, db_file] do
      assert {:ok, [[1, "first"]]} = DB.all(target, "SELECT id, body FROM app_notes", [])
    end

    # WAL concurrent read succeeds while a write transaction is actively held open.
    parent = self()

    writer =
      Task.async(fn ->
        DB.transaction(db_name, fn conn ->
          :ok = DB.run(conn, "INSERT INTO app_notes (body) VALUES (?1)", ["in_flight"])
          send(parent, {:writer_holding_tx, self()})

          receive do
            :release_writer -> :ok
          after
            2_000 -> {:error, :timed_out}
          end
        end)
      end)

    assert_receive {:writer_holding_tx, tx_pid}, 2_000
    assert {:ok, [[1, "first"]]} = DB.all(db_name, "SELECT id, body FROM app_notes", [])
    send(tx_pid, :release_writer)
    assert :ok = Task.await(writer, 2_000)

    assert {:ok, [[1, "first"], [2, "in_flight"]]} =
             DB.all(db_name, "SELECT id, body FROM app_notes ORDER BY id", [])

    # Rejects Core's reserved database name (case-insensitively), hard links, and invalid options.
    assert {:error, :reserved_database_name} =
             Server.start_link(path: Path.join(dir, "helyx.db"))

    assert {:error, :reserved_database_name} =
             Server.start_link(path: Path.join(dir, "HELYX.DB"))

    assert {:error, {:invalid_option, :path}} =
             Server.start_link(path: db_file, data_dir: dir)

    assert {:error, {:invalid_option, :path}} = Server.start_link([])
    assert {:error, {:invalid_option, :init}} = Server.start_link(data_dir: dir, init: :bad)

    core_db = Path.join(dir, "helyx.db")
    hardlink = Path.join(dir, "alias.db")
    File.write!(core_db, "")
    File.ln!(core_db, hardlink)
    assert {:error, :hardlinked_database} = Server.start_link(path: hardlink)

    # Restoring a 0400 read-only DB file reopens the writer so writes succeed immediately.
    ro_dir = Path.join(dir, "readonly_recovery")
    File.mkdir_p!(ro_dir)
    ro_file = Path.join(ro_dir, "app.db")
    ro_pid1 = start_supervised!({Server, data_dir: ro_dir}, id: :ro_seed)
    assert :ok = DB.ensure_schema(ro_pid1, "app.notes", ["app_notes"], 1, ddl)
    stop_supervised!(:ro_seed)
    File.chmod!(ro_file, 0o400)

    ro_pid2 = start_supervised!({Server, data_dir: ro_dir}, id: :ro_reopen)
    assert Bitwise.band(File.stat!(ro_file).mode, 0o777) == 0o600

    assert :ok =
             DB.transaction(ro_pid2, fn conn ->
               DB.run(conn, "INSERT INTO app_notes (body) VALUES (?1)", ["after_chmod"])
             end)

    assert {:ok, [["after_chmod"]]} = DB.all(ro_pid2, "SELECT body FROM app_notes", [])

    # Declarative migrations track PRAGMA user_version, run atomically, and snapshot on upgrade.
    mig_dir = Path.join(dir, "migrations_test")
    mig1 = "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL);"
    mig2 = "ALTER TABLE items ADD COLUMN tag TEXT NOT NULL DEFAULT 'none';"

    m1 = start_supervised!({Server, data_dir: mig_dir, migrations: [mig1]}, id: :mig_v1)
    assert {:ok, mig_path} = Server.path(m1)
    assert Server.list_snapshots(mig_path) == []
    assert {:ok, [1]} = DB.one(m1, "PRAGMA user_version", [])

    assert :ok =
             DB.transaction(m1, fn conn ->
               DB.run(conn, "INSERT INTO items (name) VALUES (?1)", ["alpha"])
             end)

    # exec_serialized re-raises exceptions without crashing the server.
    assert_raise RuntimeError, "boom", fn ->
      Server.exec_serialized(m1, fn _conn, _path -> raise "boom" end)
    end

    assert {:ok, [["alpha"]]} = DB.all(m1, "SELECT name FROM items", [])
    stop_supervised!(:mig_v1)

    # Upgrading v1 -> v2 snapshots pre-migration state and advances user_version.
    m2 = start_supervised!({Server, data_dir: mig_dir, migrations: [mig1, mig2]}, id: :mig_v2)
    assert {:ok, [2]} = DB.one(m2, "PRAGMA user_version", [])
    assert {:ok, [["alpha", "none"]]} = DB.all(m2, "SELECT name, tag FROM items", [])
    assert [pre_mig_snap] = Server.list_snapshots(mig_path)
    assert Bitwise.band(File.stat!(pre_mig_snap).mode, 0o777) == 0o600
    assert {:ok, [1]} = DB.one(pre_mig_snap, "PRAGMA user_version", [])
    stop_supervised!(:mig_v2)

    # Invalid options, mutual exclusion with :init, downgrades, and bad SQL fail closed.
    assert {:error, {:invalid_option, :migrations}} =
             Server.start_link(data_dir: mig_dir, migrations: ["", "SELECT 1"])

    assert {:error, {:invalid_option, :migrations}} =
             Server.start_link(data_dir: mig_dir, migrations: [mig1], init: fn _ -> :ok end)

    assert {:error, {{:schema_version_ahead, 2, 1}, _}} =
             start_supervised({Server, data_dir: mig_dir, migrations: [mig1]}, id: :mig_downgrade)

    assert {:error, {{:schema_version_ahead, 2, 0}, _}} =
             start_supervised({Server, data_dir: mig_dir, migrations: []},
               id: :mig_empty_downgrade
             )

    snaps_before_fail = Server.list_snapshots(mig_path)

    # Multi-step migration failure (including COMMIT or PRAGMA escape) rolls back atomically.
    assert {:error, {{:migration_failed, 3, _reason}, _}} =
             start_supervised(
               {Server,
                data_dir: mig_dir,
                migrations: [mig1, mig2, "DELETE FROM items; COMMIT;", "NOT VALID SQL"]},
               id: :mig_commit_escape
             )

    assert Server.list_snapshots(mig_path) == snaps_before_fail
    assert {:ok, [["alpha", "none"]]} = DB.all(mig_path, "SELECT name, tag FROM items", [])

    assert {:error, {{:migration_failed, 4, _reason}, _}} =
             start_supervised(
               {Server,
                data_dir: mig_dir, migrations: [mig1, mig2, "DELETE FROM items;", "NOT VALID SQL"]},
               id: :mig_bad_sql
             )

    assert Server.list_snapshots(mig_path) == snaps_before_fail
    assert {:ok, [["alpha", "none"]]} = DB.all(mig_path, "SELECT name, tag FROM items", [])

    # Refuses non-empty :migrations on _helyx_meta (case-insensitive), while migrations: []
    # stays compatible with DB.ensure_schema across restarts.
    meta_dir = Path.join(dir, "ensure_schema_db")

    u0 = start_supervised!({Server, data_dir: meta_dir, migrations: []}, id: :u0)

    assert :ok =
             DB.ensure_schema(
               u0,
               "app.legacy",
               ["legacy_t"],
               1,
               "CREATE TABLE legacy_t (id INT);"
             )

    stop_supervised!(:u0)

    u1 = start_supervised!({Server, data_dir: meta_dir, migrations: []}, id: :u1)
    assert {:ok, []} = DB.all(u1, "SELECT id FROM legacy_t", [])
    stop_supervised!(:u1)

    assert {:error, {:incompatible_schema_metadata, _}} =
             start_supervised({Server, data_dir: meta_dir, migrations: [mig1]}, id: :u2_reject)

    upper_dir = Path.join(dir, "upper_meta_db")

    _ =
      start_supervised!(
        {Server,
         data_dir: upper_dir,
         init: fn conn -> DB.run(conn, "CREATE TABLE _HELYX_META (component TEXT)") end},
        id: :u_up
      )

    stop_supervised!(:u_up)

    assert {:error, {:incompatible_schema_metadata, _}} =
             start_supervised({Server, data_dir: upper_dir, migrations: [mig1]}, id: :u_up_reject)

    # Migrations allow PRAGMA/FTS5 while still enforcing authoritative user_version, and
    # concurrent startups re-check user_version inside BEGIN IMMEDIATE so steps run once.
    fts_dir = Path.join(dir, "fts_race_db")

    fts_mig1 = """
    PRAGMA defer_foreign_keys = ON;
    CREATE TABLE counter (n INTEGER NOT NULL);
    INSERT INTO counter (n) VALUES (1);
    CREATE VIRTUAL TABLE docs_fts USING fts5(body);
    INSERT INTO docs_fts (body) VALUES ('hello world');
    INSERT INTO docs_fts (docs_fts) VALUES ('rebuild');
    PRAGMA user_version = 99;
    """

    # Exclusive per-path ownership: a second Helyx.DB.Server on the same path is rejected
    # immediately with :already_open, and releases cleanly on stop.
    f1 = start_supervised!({Server, data_dir: fts_dir, migrations: [fts_mig1]}, id: :fts_v1)
    assert {:ok, [1]} = DB.one(f1, "PRAGMA user_version", [])

    assert {:error, {:already_open, _}} =
             start_supervised({Server, data_dir: fts_dir, migrations: [fts_mig1]}, id: :fts_dup)

    assert {:ok, [["hello world"]]} =
             DB.all(f1, "SELECT body FROM docs_fts WHERE docs_fts MATCH 'hello'", [])

    stop_supervised!(:fts_v1)

    fts_mig2 = "UPDATE counter SET n = n + 1;"

    parent = self()

    race_tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          Process.flag(:trap_exit, true)

          case Server.start_link(data_dir: fts_dir, migrations: [fts_mig1, fts_mig2]) do
            {:ok, pid} ->
              send(parent, :fts_started)

              receive do
                :release_fts -> GenServer.stop(pid, :normal, 5_000)
              after
                2_000 -> GenServer.stop(pid, :normal, 5_000)
              end

              :ok

            {:error, :already_open} ->
              send(parent, :fts_rejected)
              :already_open
          end
        end)
      end

    assert_receive :fts_started, 2_000
    assert_receive :fts_rejected, 2_000
    Enum.each(race_tasks, &send(&1.pid, :release_fts))
    race_results = Enum.map(race_tasks, &Task.await(&1, 5_000))
    assert Enum.sort(race_results) == [:already_open, :ok]
    fts_path = Path.join(fts_dir, "app.db")
    assert {:ok, [2]} = DB.one(fts_path, "PRAGMA user_version", [])
    assert {:ok, [[2]]} = DB.all(fts_path, "SELECT n FROM counter", [])

    # Databases in the same directory isolate their snapshot directories and retention.
    shared_dir = Path.join(dir, "shared_snaps")
    File.mkdir_p!(shared_dir)
    a_path = Path.join(shared_dir, "a.db")
    b_path = Path.join(shared_dir, "b.db")
    a_pid = start_supervised!({Server, path: a_path, migrations: [mig1]}, id: :shared_a)
    b_pid = start_supervised!({Server, path: b_path, migrations: [mig1]}, id: :shared_b)

    assert {:ok, a_snap} =
             Server.exec_serialized(a_pid, &Server.create_snapshot(&1, &2, max_snapshots: 1))

    assert {:ok, b_snap} =
             Server.exec_serialized(b_pid, &Server.create_snapshot(&1, &2, max_snapshots: 1))

    assert Server.list_snapshots(a_path) == [a_snap]
    assert Server.list_snapshots(b_path) == [b_snap]

    # Server traps exits without crashing on Task.async/await {:EXIT, pid, :normal}, and bounded
    # exec_serialized delivers the true result once an operation has started even past its queue deadline.
    assert :ok =
             DB.transaction(a_pid, fn _conn ->
               assert :done == Task.await(Task.async(fn -> :done end), 1_000)
               :ok
             end)

    deadline = System.monotonic_time(:millisecond) + 30

    assert {:ok, :committed_after_deadline} =
             Server.exec_serialized(
               a_pid,
               fn _conn, _path ->
                 Process.sleep(80)
                 {:ok, :committed_after_deadline}
               end,
               deadline: deadline
             )
  end
end
