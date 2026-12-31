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

    # Declarative migrations track PRAGMA user_version, snapshot on upgrade, fail closed on bad SQL or downgrade.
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

    # Downgrade (version ahead of migration list) and bad SQL fail closed without advancing user_version.
    assert {:error, {:invalid_option, :migrations}} =
             Server.start_link(data_dir: mig_dir, migrations: ["", "SELECT 1"])

    assert {:error, {{:schema_version_ahead, 2, 1}, _}} =
             start_supervised({Server, data_dir: mig_dir, migrations: [mig1]}, id: :mig_downgrade)

    assert {:error, {{:migration_failed, 3, _reason}, _}} =
             start_supervised(
               {Server, data_dir: mig_dir, migrations: [mig1, mig2, "NOT VALID SQL"]},
               id: :mig_bad_sql
             )

    m2_again =
      start_supervised!({Server, data_dir: mig_dir, migrations: [mig1, mig2]}, id: :mig_v2_again)

    assert {:ok, [2]} = DB.one(m2_again, "PRAGMA user_version", [])
  end
end
