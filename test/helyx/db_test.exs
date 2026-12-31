defmodule Helyx.DBTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Helyx.DB
  alias Helyx.DB.Server

  test "Helyx.DB.Server isolates product SQLite state, auto-records _helyx_meta, and rejects helyx.db",
       %{tmp_dir: dir} do
    # Never allow a product DB server to open Core's kernel database.
    assert {:error, :reserved_database_name} =
             Server.start_link(path: Path.join(dir, "helyx.db"))

    assert {:error, {:invalid_option, :path}} = Server.start_link([])

    db_name = :"product_db_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Server, data_dir: dir, name: db_name})
    app_db_path = Path.join(dir, "app.db")
    assert File.regular?(app_db_path)

    # First ensure_schema initializes tables and records _helyx_meta automatically;
    # second call confirms :ready without manual _helyx_meta boilerplate.
    ddl = "CREATE TABLE app_notes (id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL);"
    assert :ok = DB.ensure_schema(db_name, "app.notes", ["app_notes"], 1, ddl)
    assert :ok = DB.ensure_schema(db_name, "app.notes", ["app_notes"], 1, ddl)
    assert {:error, {:version, 1}} = DB.ensure_schema(db_name, "app.notes", ["app_notes"], 2, ddl)

    # Mismatched required_tables fails immediately on init and rolls back.
    assert {:error, {:version, 1}} =
             DB.ensure_schema(
               db_name,
               "app.broken",
               ["app_missing_table"],
               1,
               "CREATE TABLE app_other (id INTEGER PRIMARY KEY);"
             )

    assert {:ok, id} =
             DB.transaction(db_name, fn conn ->
               with :ok <- DB.run(conn, "INSERT INTO app_notes (text) VALUES (?1)", ["first"]),
                    {:ok, [row_id]} <- DB.one(conn, "SELECT last_insert_rowid()", []) do
                 {:ok, row_id}
               end
             end)

    # Concurrent read works via server name, pid, and direct file path.
    assert {:ok, [[id, "first"]]} ==
             DB.all(db_name, "SELECT id, text FROM app_notes ORDER BY id", [])

    assert {:ok, [id, "first"]} == DB.one(pid, "SELECT id, text FROM app_notes", [])
    assert {:ok, [id, "first"]} == DB.one(app_db_path, "SELECT id, text FROM app_notes", [])
  end
end
