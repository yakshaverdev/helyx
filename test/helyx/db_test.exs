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
  end
end
