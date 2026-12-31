defmodule Helyx.ProductDBTest do
  use ExUnit.Case, async: true

  alias Helyx.{Changes, Core, DB, ProductControl, ProductDB, ProductSupervisor}
  alias Helyx.DB.Server, as: DBServer
  alias Helyx.Hook.Approval
  alias Helyx.ProductDB.Extension, as: ProductDBExtension
  alias Helyx.Tool.{DataQuery, DataWrite}
  alias Helyx.Transport.WebSocket.Extension, as: WSExtension

  @moduletag :tmp_dir

  @lot_migration """
  CREATE TABLE green_lots (
    id TEXT PRIMARY KEY,
    origin TEXT NOT NULL,
    stock_kg REAL NOT NULL,
    meta TEXT NOT NULL DEFAULT '{}'
  );
  """

  @batch_migration """
  CREATE TABLE roast_batches (
    id TEXT PRIMARY KEY,
    lot_id TEXT NOT NULL REFERENCES green_lots(id),
    drop_temp_c REAL NOT NULL,
    weight_loss_pct REAL NOT NULL,
    cupping_score REAL,
    raw_blob BLOB,
    meta TEXT NOT NULL DEFAULT '{}'
  );
  """

  defmodule FakeAdapter do
    def schema({:fake, id}, _opts),
      do: {:ok, %{columns: ["adapter"], rows: [[id]], truncated: false}}

    def query({:fake, id}, sql, params, _opts),
      do: {:ok, %{columns: ["id", "sql", "params"], rows: [[id, sql, params]], truncated: false}}

    def write({:fake, _id}, _sql, _params, _opts),
      do: {:ok, %{rows_affected: 7, snapshot: nil}}
  end

  defmodule RoastProduct do
    def bare_plugins, do: [Helyx.Provider.Fake, DataQuery, DataWrite]
    def plugins, do: []

    def children(%{data_dir: data_dir, core: core}) do
      [
        {DBServer,
         data_dir: data_dir,
         name: db_name(core),
         migrations: [
           """
           CREATE TABLE green_lots (
             id TEXT PRIMARY KEY,
             origin TEXT NOT NULL,
             stock_kg REAL NOT NULL,
             meta TEXT NOT NULL DEFAULT '{}'
           );
           """,
           """
           CREATE TABLE roast_batches (
             id TEXT PRIMARY KEY,
             lot_id TEXT NOT NULL REFERENCES green_lots(id),
             drop_temp_c REAL NOT NULL,
             weight_loss_pct REAL NOT NULL,
             cupping_score REAL,
             meta TEXT NOT NULL DEFAULT '{}'
           );
           """
         ]}
      ]
    end

    def wire_extensions, do: [ProductDBExtension]

    def db_name(core), do: Module.concat(core, DB)
  end

  defp unique_name(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  test "isolates app.db from helyx.db, enforces authorizer, DDL policies, limits, snapshots, and cancellation",
       %{tmp_dir: dir} do
    core_name = unique_name(:pdb_core)
    db_name = unique_name(:pdb_db)
    data_dir = Path.join(dir, "data")

    start_supervised!(
      {Core,
       name: core_name,
       sessions_dir: data_dir,
       plugins: [Helyx.Provider.Fake, DataQuery, DataWrite],
       plugin_config: %{
         product_db: [db: db_name, data_dir: data_dir, ddl: :views_and_indexes]
       },
       model: "fake/echo"}
    )

    start_supervised!(
      {DBServer,
       data_dir: data_dir, name: db_name, migrations: [@lot_migration, @batch_migration]}
    )

    # app.db is isolated from Core's helyx.db.
    assert {:ok, app_db_path} = ProductDB.db_path(core_name)
    assert Path.basename(app_db_path) == "app.db"
    assert File.regular?(app_db_path)
    assert File.regular?(Path.join(data_dir, "helyx.db"))

    # Empty/missing DB path returns clean schema/rows without crashing.
    missing_path = Path.join(dir, "does_not_exist.db")

    assert {:ok, %{columns: ["type", "name", "tbl_name", "sql"], rows: [], truncated: false}} =
             ProductDB.schema(missing_path)

    assert {:ok, %{columns: [], rows: [], truncated: false}} =
             ProductDB.query(missing_path, "SELECT 1")

    # Reserved helyx.db and hardlinks are rejected.
    assert {:error, :reserved_database_name} =
             ProductDB.query(Path.join(data_dir, "helyx.db"), "SELECT 1")

    hardlink = Path.join(dir, "alias.db")
    File.ln!(Path.join(data_dir, "helyx.db"), hardlink)
    assert {:error, :hardlinked_database} = ProductDB.query(hardlink, "SELECT 1")

    # Trusted transaction commits and touches "app.data"; rollback does not touch.
    cursor0 = Changes.snapshot(core_name)
    assert {:error, :nope} = ProductDB.transaction(core_name, fn _conn -> {:error, :nope} end)
    assert Changes.snapshot(core_name).revs == cursor0.revs

    assert :ok =
             ProductDB.transaction(core_name, fn conn ->
               with :ok <-
                      DB.run(
                        conn,
                        "INSERT INTO green_lots (id, origin, stock_kg) VALUES (?1, ?2, ?3)",
                        ["eth1", "Ethiopia", 25.0]
                      ),
                    :ok <-
                      DB.run(
                        conn,
                        "INSERT INTO roast_batches (id, lot_id, drop_temp_c, weight_loss_pct, cupping_score, raw_blob) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                        ["b1", "eth1", 203.0, 12.8, 88.5, <<0xFF, 0xFE, 0x00, 0x01>>]
                      ) do
                 DB.run(
                   conn,
                   "INSERT INTO roast_batches (id, lot_id, drop_temp_c, weight_loss_pct, cupping_score) VALUES (?1, ?2, ?3, ?4, ?5)",
                   ["b2", "eth1", 216.0, 14.5, 86.0]
                 )
               end
             end)

    cursor1 = Changes.snapshot(core_name)
    assert Map.get(cursor1.revs, "app.data", 0) > Map.get(cursor0.revs, "app.data", 0)

    # Read authorizer & multi-statement rejection (table-driven).
    helyx_db = Path.join(data_dir, "helyx.db")
    vac_dest = Path.join(dir, "stolen.db")

    for bad_read <- [
          "ATTACH DATABASE '#{helyx_db}' AS k",
          "DETACH DATABASE main",
          "VACUUM INTO '#{vac_dest}'",
          "PRAGMA user_version",
          "INSERT INTO green_lots VALUES ('x', 'y', 1.0, '{}')",
          "DELETE FROM green_lots",
          "SELECT 1; SELECT 2",
          "; SELECT 1",
          "   "
        ] do
      assert {:error, _} = ProductDB.query(core_name, bad_read),
             "expected read rejection for: #{bad_read}"
    end

    refute File.exists?(vac_dest)

    # Semicolons inside quotes/comments and optional trailing semicolon are valid single statements.
    assert {:ok, %{rows: [[";", "ok"]]}} =
             ProductDB.query(core_name, "SELECT ';', 'ok' -- comment ;\n;", [])

    # Boolean parameter normalization (true -> 1, false -> 0).
    assert {:ok, %{rows: [[1, 0]]}} = ProductDB.query(core_name, "SELECT ?1, ?2", [true, false])

    # Non-UTF-8 BLOB encodes cleanly to valid JSON.
    assert {:ok, %{rows: [[%{"__blob_base64__" => b64}]]}} =
             ProductDB.query(core_name, "SELECT raw_blob FROM roast_batches WHERE id = ?1", ["b1"])

    assert Base.decode64!(b64) == <<0xFF, 0xFE, 0x00, 0x01>>
    assert is_binary(JSON.encode!(%{"blob" => b64}))

    # Row cap & encoded byte cap set truncated accurately.
    assert {:ok, %{rows: rows_exact, truncated: false}} =
             ProductDB.query(core_name, "SELECT id FROM roast_batches ORDER BY id", [],
               max_rows: 2
             )

    assert length(rows_exact) == 2

    assert {:ok, %{rows: rows_cut, truncated: true}} =
             ProductDB.query(core_name, "SELECT id FROM roast_batches ORDER BY id", [],
               max_rows: 1
             )

    assert length(rows_cut) == 1

    assert {:ok, %{rows: [], truncated: true}} =
             ProductDB.query(
               core_name,
               "SELECT printf('%.*c', 600, 'a') AS big",
               [],
               max_bytes: 256
             )

    # Invalid param count, out-of-range int64, and non-finite float return errors without raising.
    assert {:error, :invalid_params} = ProductDB.query(core_name, "SELECT ?1", [])

    assert {:error, :invalid_params} =
             ProductDB.query(core_name, "SELECT ?1", [Bitwise.bsl(1, 70)])

    assert {:error, :invalid_result_value} = ProductDB.query(core_name, "SELECT 9e999")

    # Oversized column headers fail with :result_too_large; huge raw blobs truncate fast without OOM.
    long_alias = String.duplicate("c", 300)

    assert {:error, :result_too_large} =
             ProductDB.query(core_name, "SELECT 1 AS #{long_alias}", [], max_bytes: 256)

    assert {:ok, %{rows: [], truncated: true}} =
             ProductDB.query(core_name, "SELECT zeroblob(10000000)", [], max_bytes: 1024)

    # Runaway recursive CTE is cancelled within timeout by Sqlite3.cancel/1.
    runaway_sql =
      "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c) SELECT count(*) FROM c"

    t0 = System.monotonic_time(:millisecond)
    assert {:error, :timeout} = ProductDB.query(core_name, runaway_sql, [], timeout_ms: 80)
    assert System.monotonic_time(:millisecond) - t0 < 2_000

    # Write authorizer + DDL policies reject read-only, EXPLAIN, PRAGMA, temp, and trigger SQL.
    assert {:error, :invalid_options} =
             ProductDB.write(core_name, "UPDATE green_lots SET stock_kg = 1", [],
               max_snapshots: -1
             )

    assert {:error, :invalid_options} =
             ProductDB.write(core_name, "UPDATE green_lots SET stock_kg = 1", [],
               max_snapshots: 0
             )

    for {bad_write, params} <- [
          {"SELECT 1", []},
          {<<0xEF, 0xBB, 0xBF>> <> "SELECT 1", []},
          {"-- c\n" <> <<0xEF, 0xBB, 0xBF>> <> "SELECT 1", []},
          {"-- c\n\fSELECT 1", []},
          {"EXPLAIN DELETE FROM green_lots", []},
          {"EXPLAIN QUERY PLAN UPDATE green_lots SET stock_kg = 99", []},
          {"WITH c(x) AS (SELECT 1) SELECT x FROM c", []},
          {"ATTACH DATABASE '#{helyx_db}' AS k", []},
          {"PRAGMA user_version = 99", []},
          {"COMMIT", []},
          {"ROLLBACK", []},
          {"SAVEPOINT s1", []},
          {"CREATE TEMP VIEW green_lots AS SELECT 'fake' AS id", []},
          {"CREATE VIEW temp.green_lots AS SELECT 'fake' AS id", []},
          {"CREATE TABLE rogue (id INTEGER)", []},
          {"ALTER TABLE green_lots ADD COLUMN bad TEXT", []},
          {"DROP TABLE roast_batches", []},
          {"CREATE TRIGGER tr AFTER INSERT ON green_lots BEGIN SELECT 1; END", []},
          {"UPDATE green_lots SET stock_kg = ?1", []},
          {"UPDATE green_lots SET stock_kg = ?1", [Bitwise.bsl(1, 70)]},
          {"UPDATE green_lots SET stock_kg = 0; DELETE FROM green_lots", []}
        ] do
      assert {:error, _} = ProductDB.write(core_name, bad_write, params),
             "expected write rejection under :views_and_indexes for: #{bad_write}"
    end

    # Even under :all, temp views and schema-qualified temp objects remain denied so shared
    # writer connections cannot be shadowed.
    for temp_sql <- [
          "CREATE TEMP VIEW green_lots AS SELECT 'fake' AS id",
          "CREATE VIEW temp.green_lots AS SELECT 'fake' AS id",
          "CREATE TABLE temp.green_lots (id TEXT)"
        ] do
      assert {:error, _} = ProductDB.write(core_name, temp_sql, [], ddl: :all),
             "expected temp rejection under :all for: #{temp_sql}"
    end

    # Raw file paths are rejected for writes (must go through Helyx.DB.Server or Core).
    assert {:error, :requires_db_server} =
             ProductDB.write(app_db_path, "UPDATE green_lots SET stock_kg = 1")

    assert {:error, :requires_db_server} =
             ProductDB.transaction(app_db_path, fn _conn -> :ok end)

    # Failed/rejected writes must not leave junk snapshots or touch "app.data".
    assert ProductDB.snapshots(core_name) == []
    assert Changes.snapshot(core_name).revs == cursor1.revs

    # Trusted write still hits the real green_lots table (not shadowed by any temp object).
    assert :ok =
             ProductDB.transaction(core_name, fn conn ->
               DB.run(conn, "UPDATE green_lots SET stock_kg = stock_kg WHERE id = 'lot1'")
             end)

    # No-op DDL (`DROP VIEW IF EXISTS` on missing view) succeeds cleanly with 0 rows_affected.
    assert {:ok, %{rows_affected: 0}} =
             ProductDB.write(core_name, "DROP VIEW IF EXISTS does_not_exist_view")

    # :none blocks even CREATE VIEW; :views_and_indexes allows CREATE VIEW & reports 0 rows_affected.
    assert {:error, _} =
             ProductDB.write(
               core_name,
               "CREATE VIEW v_nope AS SELECT id FROM green_lots",
               [],
               ddl: :none
             )

    assert {:ok, %{rows_affected: 0, snapshot: snap1}} =
             ProductDB.write(
               core_name,
               "CREATE VIEW IF NOT EXISTS top_lots_view AS SELECT b.id, l.origin, b.cupping_score FROM roast_batches b JOIN green_lots l ON l.id = b.lot_id WHERE b.cupping_score > 87"
             )

    assert is_binary(snap1) and File.regular?(snap1)

    # Pre-write snapshot captures state BEFORE the mutation; DDL right after a 2-row UPDATE reports 0 rows_affected.
    assert {:ok, %{rows_affected: 2, snapshot: snap2}} =
             ProductDB.write(
               core_name,
               "UPDATE roast_batches SET meta = json_set(meta, '$.roast_level', CASE WHEN drop_temp_c < 205 THEN 'light' ELSE 'dark' END)",
               [],
               max_snapshots: 2
             )

    assert {:ok, %{rows_affected: 0}} =
             ProductDB.write(
               core_name,
               "CREATE INDEX IF NOT EXISTS idx_batches_lot ON roast_batches(lot_id)",
               [],
               max_snapshots: 2
             )

    assert {:ok, [["{}"]]} = DB.all(snap2, "SELECT meta FROM roast_batches WHERE id = 'b1'", [])

    assert {:ok, %{rows: [[~s({"roast_level":"light"})]]}} =
             ProductDB.query(core_name, "SELECT meta FROM roast_batches WHERE id = 'b1'")

    # One more write triggers pruning to max_snapshots: 2; a subsequent failing write does not evict them.
    assert {:ok, %{snapshot: _snap3}} =
             ProductDB.write(
               core_name,
               "UPDATE green_lots SET stock_kg = stock_kg - 1 WHERE id = ?1",
               ["eth1"],
               max_snapshots: 2
             )

    kept_before_fail = ProductDB.snapshots(core_name)
    assert length(kept_before_fail) == 2

    assert {:error, _} =
             ProductDB.write(core_name, "UPDATE no_such_table SET x = 1", [], max_snapshots: 2)

    assert ProductDB.snapshots(core_name) == kept_before_fail

    # :all DDL allows creating scratch tables; writer remains healthy after a cancelled runaway write.
    assert {:ok, _} =
             ProductDB.write(core_name, "CREATE TABLE scratch (n INTEGER)", [], ddl: :all)

    assert {:error, :timeout} =
             ProductDB.write(
               core_name,
               "INSERT INTO scratch(n) WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c) SELECT n FROM c",
               [],
               timeout_ms: 80
             )

    assert {:ok, %{rows_affected: 1}} =
             ProductDB.write(core_name, "INSERT INTO scratch(n) VALUES (?1)", [42])

    assert {:ok, %{rows: [[42]]}} = ProductDB.query(core_name, "SELECT n FROM scratch")

    # Concurrent agent writes + trusted Elixir transactions serialize cleanly without SQLITE_BUSY.
    tasks =
      for i <- 1..10 do
        Task.async(fn ->
          if rem(i, 2) == 0 do
            ProductDB.write(core_name, "INSERT INTO scratch(n) VALUES (?1)", [i],
              max_snapshots: 5
            )
          else
            ProductDB.transaction(core_name, fn conn ->
              DB.run(conn, "INSERT INTO scratch(n) VALUES (?1)", [i])
            end)
          end
        end)
      end

    Enum.each(tasks, fn task ->
      res = Task.await(task, 10_000)
      assert res == :ok or match?({:ok, _}, res)
    end)

    assert {:ok, %{rows: [[11]]}} = ProductDB.query(core_name, "SELECT count(*) FROM scratch")

    # Queued write whose requester dies while waiting on the writer must NOT commit.
    parent = self()

    blocker =
      Task.async(fn ->
        DB.transaction(db_name, fn _conn ->
          send(parent, {:writer_locked, self()})

          receive do
            :release_writer -> :ok
          after
            2_000 -> :ok
          end
        end)
      end)

    assert_receive {:writer_locked, writer_pid}, 1_000

    doomed =
      spawn(fn ->
        ProductDB.write(core_name, "INSERT INTO scratch(n) VALUES (?1)", [999], timeout_ms: 2_000)
      end)

    Process.sleep(30)
    Process.exit(doomed, :kill)
    Process.sleep(20)
    send(writer_pid, :release_writer)
    assert :ok = Task.await(blocker, 2_000)
    # Flush writer queue before asserting the killed requester's write was skipped.
    assert :ok = DB.transaction(db_name, fn _conn -> :ok end)

    assert {:ok, %{rows: [[0]]}} =
             ProductDB.query(core_name, "SELECT count(*) FROM scratch WHERE n = 999")
  end

  test "matches literal sqlite_ prefix, supports {:global, name}, bounds server queue, and cleans up on caller kill",
       %{tmp_dir: dir} do
    # Literal `sqlite_` prefix does not hide tables like `sqlitecache` or skip snapshots.
    cache_srv =
      start_supervised!(
        {DBServer,
         path: Path.join(dir, "cache.db"), migrations: ["CREATE TABLE sqlitecache (v INT);"]},
        id: :cache_srv
      )

    assert {:ok, %{rows: rows}} = ProductDB.schema(cache_srv)
    assert Enum.any?(rows, fn [_t, name | _] -> name == "sqlitecache" end)

    assert {:ok, %{snapshot: cache_snap}} =
             ProductDB.write(cache_srv, "INSERT INTO sqlitecache VALUES (1)")

    assert is_binary(cache_snap) and File.regular?(cache_snap)

    # {:global, name} GenServer.server() refs work directly in ProductDB.
    global_name = {:global, unique_name(:pdb_global)}

    start_supervised!(
      {DBServer,
       data_dir: Path.join(dir, "global_db"),
       name: global_name,
       migrations: ["CREATE TABLE g (v TEXT); INSERT INTO g VALUES ('ok');"]},
      id: :global_srv
    )

    assert {:ok, _} = ProductDB.db_path(global_name)
    assert {:ok, %{rows: [["ok"]]}} = ProductDB.query(global_name, "SELECT v FROM g")

    # Killing a safe-mode (ephemeral server) INSERT...RETURNING mid-stream cleans up locks and snapshots.
    safe_core = unique_name(:safe_kill_core)
    safe_dir = Path.join(dir, "safe_kill")

    start_supervised!(
      {Core,
       name: safe_core,
       sessions_dir: safe_dir,
       plugins: [Helyx.Provider.Fake],
       plugin_config: %{product_db: [db: unique_name(:stopped_db), data_dir: safe_dir]},
       model: "fake/echo"}
    )

    assert {:ok, _} = ProductDB.write(safe_core, "CREATE TABLE nums (n INT)", [], ddl: :all)
    assert ProductDB.snapshots(safe_core) == []

    for delay <- [40, 150] do
      victim =
        spawn(fn ->
          ProductDB.write(
            safe_core,
            "INSERT INTO nums(n) WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 200000) SELECT n FROM c RETURNING n",
            [],
            timeout_ms: 5_000,
            max_snapshots: 1
          )
        end)

      Process.sleep(delay)
      Process.exit(victim, :kill)
      Process.sleep(80)
    end

    assert ProductDB.snapshots(safe_core) == []

    assert {:ok, %{rows_affected: 1}} =
             ProductDB.write(safe_core, "INSERT INTO nums(n) VALUES (?1)", [7], timeout_ms: 2_000)

    assert {:ok, %{rows: [[7]]}} = ProductDB.query(safe_core, "SELECT n FROM nums")

    # Read-only preflight rejects without creating a missing app.db in :safe mode.
    empty_safe_dir = Path.join(dir, "empty_safe_preflight")
    empty_safe_core = unique_name(:empty_safe_core)

    start_supervised!(
      {Core,
       name: empty_safe_core,
       sessions_dir: empty_safe_dir,
       plugins: [Helyx.Provider.Fake],
       plugin_config: %{
         product_db: [db: unique_name(:stopped_empty_db), data_dir: empty_safe_dir]
       },
       model: "fake/echo"},
      id: :empty_safe_core
    )

    assert {:error, :read_only_statement} = ProductDB.write(empty_safe_core, "SELECT 1")
    refute File.exists?(Path.join(empty_safe_dir, "app.db"))

    # Concurrent safe-mode writes serialize snapshot + commit + prune without scheduler stalls.
    conc_results =
      1..12
      |> Enum.map(fn i ->
        Task.async(fn ->
          ProductDB.write(safe_core, "INSERT INTO nums(n) VALUES (?1)", [100 + i],
            timeout_ms: 5_000,
            max_snapshots: 20
          )
        end)
      end)
      |> Enum.map(&Task.await(&1, 6_000))

    assert Enum.all?(conc_results, &match?({:ok, %{rows_affected: 1}}, &1))

    snap_counts =
      conc_results
      |> Enum.map(fn {:ok, %{snapshot: snap}} ->
        {:ok, [cnt]} = DB.one(snap, "SELECT count(*) FROM nums", [])
        cnt
      end)
      |> Enum.sort()

    assert snap_counts == Enum.to_list(1..12)

    # Killing a ProductDB.transaction caller before commit rolls back and leaves app.data untouched.
    parent = self()
    tx_cursor = Changes.snapshot(safe_core)

    tx_victim =
      spawn(fn ->
        victim = self()

        ProductDB.transaction(safe_core, fn conn ->
          :ok = DB.run(conn, "INSERT INTO nums(n) VALUES (9999)")
          send(parent, {:tx_inserted, victim})
          Process.sleep(150)
          :ok
        end)
      end)

    assert_receive {:tx_inserted, ^tx_victim}, 2_000
    Process.exit(tx_victim, :kill)
    Process.sleep(200)

    assert {:ok, %{rows: []}} = ProductDB.query(safe_core, "SELECT n FROM nums WHERE n = 9999")

    assert Map.get(Changes.snapshot(safe_core).revs, "app.data", 0) ==
             Map.get(tx_cursor.revs, "app.data", 0)

    # Nested safe-mode transaction fails fast with :calling_self instead of hanging forever.
    assert {:calling_self, _} =
             catch_exit(
               ProductDB.transaction(safe_core, fn _conn ->
                 ProductDB.transaction(safe_core, fn _inner -> :ok end)
               end)
             )

    assert {:ok, %{rows_affected: 1}} =
             ProductDB.write(safe_core, "INSERT INTO nums(n) VALUES (777)", [], timeout_ms: 2_000)

    # Starting the normal Helyx.DB.Server during an in-flight fallback transaction serializes
    # snapshot/commit across the mode transition so the retained snapshot includes the first write.
    mode_dir = Path.join(dir, "mode_switch")
    mode_db = unique_name(:mode_switch_db)
    mode_core = unique_name(:mode_switch_core)
    mode_migs = ["CREATE TABLE t (n INT);"]

    _ = start_supervised!({DBServer, data_dir: mode_dir, migrations: mode_migs}, id: :mode_init)
    stop_supervised!(:mode_init)

    start_supervised!(
      {Core,
       name: mode_core,
       sessions_dir: mode_dir,
       plugins: [Helyx.Provider.Fake],
       plugin_config: %{product_db: [db: mode_db, data_dir: mode_dir]},
       model: "fake/echo"},
      id: :mode_core
    )

    fallback_tx =
      Task.async(fn ->
        ProductDB.transaction(mode_core, fn conn ->
          :ok = DB.run(conn, "INSERT INTO t (n) VALUES (1)")
          send(parent, {:mode_in_tx, self()})

          receive do
            :mode_commit -> :ok
          after
            2_000 -> :ok
          end
        end)
      end)

    assert_receive {:mode_in_tx, mode_tx_pid}, 2_000

    start_supervised!(
      {DBServer, data_dir: mode_dir, name: mode_db, migrations: mode_migs},
      id: :mode_live
    )

    live_write =
      Task.async(fn ->
        ProductDB.write(mode_core, "INSERT INTO t (n) VALUES (2)", [],
          timeout_ms: 3_000,
          max_snapshots: 1
        )
      end)

    Process.sleep(40)
    send(mode_tx_pid, :mode_commit)
    assert :ok = Task.await(fallback_tx, 3_000)
    assert {:ok, %{rows_affected: 1, snapshot: mode_snap}} = Task.await(live_write, 3_000)
    assert {:ok, [[1]]} = DB.all(mode_snap, "SELECT n FROM t ORDER BY n", [])
    assert {:ok, %{rows: [[1], [2]]}} = ProductDB.query(mode_core, "SELECT n FROM t ORDER BY n")

    # Pending startup migration during an in-flight fallback transaction waits for the path lock
    # so the pre-migration snapshot captures the committed fallback write.
    stop_supervised!(:mode_live)

    fallback_mig_tx =
      Task.async(fn ->
        ProductDB.transaction(mode_core, fn conn ->
          :ok = DB.run(conn, "INSERT INTO t (n) VALUES (10)")
          send(parent, {:mode_mig_in_tx, self()})

          receive do
            :mode_mig_commit -> :ok
          after
            2_000 -> :ok
          end
        end)
      end)

    assert_receive {:mode_mig_in_tx, mode_mig_pid}, 2_000

    live_mig_start =
      Task.async(fn ->
        DBServer.start(
          data_dir: mode_dir,
          name: mode_db,
          migrations: mode_migs ++ ["DELETE FROM t;"]
        )
      end)

    Process.sleep(40)
    send(mode_mig_pid, :mode_mig_commit)
    assert :ok = Task.await(fallback_mig_tx, 3_000)
    assert {:ok, mode_mig_srv} = Task.await(live_mig_start, 3_000)
    GenServer.stop(mode_mig_srv, :normal, 5_000)

    [latest_mig_snap | _] = DBServer.list_snapshots(Path.join(mode_dir, "app.db"))
    assert {:ok, [[1], [2], [10]]} = DB.all(latest_mig_snap, "SELECT n FROM t ORDER BY n", [])
    assert {:ok, %{rows: []}} = ProductDB.query(mode_core, "SELECT n FROM t")

    # Nested transaction fails fast with :calling_self even when live server starts mid-callback.
    nested_tx =
      Task.async(fn ->
        catch_exit(
          ProductDB.transaction(mode_core, fn _conn ->
            send(parent, {:nested_ready, self()})

            receive do
              :nested_go -> ProductDB.transaction(mode_core, fn _inner -> :ok end)
            after
              2_000 -> :ok
            end
          end)
        )
      end)

    assert_receive {:nested_ready, nested_pid}, 2_000

    start_supervised!(
      {DBServer, data_dir: mode_dir, name: mode_db, migrations: mode_migs ++ ["DELETE FROM t;"]},
      id: :mode_live_nested
    )

    send(nested_pid, :nested_go)
    assert {:calling_self, _} = Task.await(nested_tx, 3_000)

    assert {:ok, %{rows_affected: 1}} =
             ProductDB.write(mode_core, "INSERT INTO t (n) VALUES (99)", [], timeout_ms: 2_000)

    # Nested DB.transaction arriving while the live server is still in init/1 (registered name
    # exists before :helyx_db_path is published) also rejects with :calling_self instead of deadlocking.
    stop_supervised!(:mode_live_nested)
    startup_db = unique_name(:mode_startup_db)

    startup_nested_tx =
      Task.async(fn ->
        catch_exit(
          ProductDB.transaction(mode_core, fn _conn ->
            send(parent, {:startup_nested_ready, self()})

            receive do
              :startup_nested_go -> DB.transaction(startup_db, fn _inner -> :ok end)
            after
              2_000 -> :ok
            end
          end)
        )
      end)

    assert_receive {:startup_nested_ready, startup_nested_pid}, 2_000

    live_starting =
      Task.async(fn ->
        DBServer.start(
          data_dir: mode_dir,
          name: startup_db,
          init: fn _conn ->
            send(parent, {:live_in_init, self()})

            receive do
              :finish_init -> :ok
            after
              2_000 -> :ok
            end
          end
        )
      end)

    assert_receive {:live_in_init, live_init_pid}, 2_000

    # Queue an independent transaction first while live server is still in init/1, then fire
    # the nested same-path call from the fallback server; nested call must reject before queueing.
    queued_other =
      Task.async(fn ->
        DB.transaction(startup_db, fn conn -> DB.run(conn, "INSERT INTO t (n) VALUES (101)") end)
      end)

    Process.sleep(20)
    send(startup_nested_pid, :startup_nested_go)
    assert {:calling_self, _} = Task.await(startup_nested_tx, 3_000)
    send(live_init_pid, :finish_init)
    assert {:ok, startup_srv} = Task.await(live_starting, 3_000)
    assert :ok = Task.await(queued_other, 3_000)
    assert {:ok, [[99], [101]]} = DB.all(startup_srv, "SELECT n FROM t ORDER BY n", [])
    GenServer.stop(startup_srv, :normal, 5_000)

    # Server write behind a busy Helyx.DB.transaction/3 times out promptly within timeout_ms.

    raw_holder =
      Task.async(fn ->
        DB.transaction(cache_srv, fn _conn ->
          send(parent, {:holding_raw_srv, self()})

          receive do
            :release_raw_srv -> :ok
          after
            2_000 -> :ok
          end
        end)
      end)

    assert_receive {:holding_raw_srv, raw_srv_pid}, 1_000
    t_srv_q = System.monotonic_time(:millisecond)

    assert {:error, :timeout} =
             ProductDB.write(cache_srv, "INSERT INTO sqlitecache VALUES (2)", [], timeout_ms: 60)

    assert System.monotonic_time(:millisecond) - t_srv_q < 400
    send(raw_srv_pid, :release_raw_srv)
    assert :ok = Task.await(raw_holder, 2_000)
  end

  test "supports pluggable per-session resolver (multi-tenant SQLite) and custom store adapters",
       %{tmp_dir: dir} do
    tenant_a =
      start_supervised!(
        {DBServer,
         data_dir: Path.join(dir, "tenant_a"),
         name: unique_name(:tenant_a),
         migrations: ["CREATE TABLE leads (name TEXT); INSERT INTO leads VALUES ('Alice');"]},
        id: :tenant_a
      )

    tenant_b =
      start_supervised!(
        {DBServer,
         data_dir: Path.join(dir, "tenant_b"),
         name: unique_name(:tenant_b),
         migrations: ["CREATE TABLE leads (name TEXT); INSERT INTO leads VALUES ('Bob');"]},
        id: :tenant_b
      )

    core_name = unique_name(:mt_core)

    start_supervised!(
      {Core,
       name: core_name,
       sessions_dir: Path.join(dir, "core"),
       plugins: [Helyx.Provider.Fake],
       plugin_config: %{
         product_db: [
           resolver: fn
             %{session_id: "sess_a"} -> {:ok, tenant_a}
             %{session_id: "sess_b"} -> {:ok, tenant_b}
             %{session_id: "sess_pg"} -> {:ok, {FakeAdapter, {:fake, "pg_tenant"}}}
             _ -> {:error, :unknown_tenant}
           end
         ]
       },
       model: "fake/echo"}
    )

    assert {:ok, %{rows: [["Alice"]]}} =
             ProductDB.query(%{core: core_name, session_id: "sess_a"}, "SELECT name FROM leads")

    assert {:ok, %{rows: [["Bob"]]}} =
             ProductDB.query(%{core: core_name, session_id: "sess_b"}, "SELECT name FROM leads")

    assert {:ok, %{rows: [["pg_tenant"]]}} =
             ProductDB.schema(%{core: core_name, session_id: "sess_pg"})

    assert {:ok, %{rows_affected: 7, snapshot: nil}} =
             ProductDB.write(%{core: core_name, session_id: "sess_pg"}, "UPDATE leads SET x = 1")

    assert {:error, :unknown_tenant} =
             ProductDB.query(%{core: core_name, session_id: "other"}, "SELECT 1")
  end

  test "end-to-end tools, approval separation, data.query extension, Changes.wait, and :safe mode recovery",
       %{tmp_dir: dir} do
    core_name = unique_name(:roast_core)
    sup_name = unique_name(:roast_sup)
    data_dir = Path.join(dir, "roast_data")
    File.mkdir_p!(data_dir)

    start_supervised!(
      {Core,
       name: core_name,
       sessions_dir: data_dir,
       plugins: RoastProduct.bare_plugins(),
       plugin_config: %{
         product_db: [db: RoastProduct.db_name(core_name), data_dir: data_dir]
       },
       model: "fake/echo"}
    )

    start_supervised!(
      {ProductSupervisor,
       name: sup_name,
       core: core_name,
       product_module: RoastProduct,
       app: :helyx_plugins,
       data_dir: data_dir,
       state_file: Path.join(data_dir, "safe_mode.json")}
    )

    assert ProductSupervisor.status(sup_name).mode == :full

    # Seed two related tables via trusted ProductDB.transaction/2.
    assert :ok =
             ProductDB.transaction(core_name, fn conn ->
               with :ok <-
                      DB.run(
                        conn,
                        "INSERT INTO green_lots (id, origin, stock_kg) VALUES (?1, ?2, ?3)",
                        ["lot1", "Ethiopia", 18.5]
                      ) do
                 DB.run(
                   conn,
                   "INSERT INTO roast_batches (id, lot_id, drop_temp_c, weight_loss_pct, cupping_score) VALUES (?1, ?2, ?3, ?4, ?5)",
                   ["rb1", "lot1", 204.0, 13.2, 89.0]
                 )
               end
             end)

    # Approval hook can auto-allow data_query while gating data_write by tool name.
    approval_cfg = [
      rules: [
        [tool: "data_query", provider: "fake", action: :allow],
        [tool: "data_write", provider: "fake", action: :deny]
      ],
      default: :ask
    ]

    assert {:allow, _} =
             Approval.decide(
               %{tool: "data_query", provider: "fake", arguments: %{}},
               approval_cfg
             )

    assert {:deny, _} =
             Approval.decide(
               %{tool: "data_write", provider: "fake", arguments: %{"sql" => "DELETE FROM x"}},
               approval_cfg
             )

    # Execute DataQuery & DataWrite with active tool call context (simulating a session turn).
    Process.put(:helyx_call, %{core: core_name, session_id: "s1"})

    on_exit(fn -> Process.delete(:helyx_call) end)

    # data_query({}) returns sqlite_schema.
    assert {:ok, schema_json} = DataQuery.run(%{}, ".")
    schema = JSON.decode!(schema_json)
    table_names = Enum.map(schema["rows"], &Enum.at(&1, 1))
    assert "green_lots" in table_names
    assert "roast_batches" in table_names

    # Cross-table join via data_query.
    assert {:ok, join_json} =
             DataQuery.run(
               %{
                 "sql" =>
                   "SELECT l.origin, b.cupping_score, l.stock_kg FROM roast_batches b JOIN green_lots l ON l.id = b.lot_id WHERE b.cupping_score > ?1",
                 "params" => [87]
               },
               "."
             )

    assert %{"rows" => [["Ethiopia", 89.0, 18.5]], "truncated" => false} = JSON.decode!(join_json)

    # Start Changes.wait before creating a view + backfilling via data_write.
    cursor = Changes.snapshot(core_name)

    waiter =
      Task.async(fn -> Changes.wait(core_name, cursor, wait_ms: 2_000, coalesce_ms: 10) end)

    Process.sleep(30)

    assert {:ok, view_json} =
             DataWrite.run(
               %{
                 "sql" =>
                   "CREATE VIEW IF NOT EXISTS top_lots_view AS SELECT l.origin, b.cupping_score FROM roast_batches b JOIN green_lots l ON l.id = b.lot_id WHERE b.cupping_score > 87"
               },
               "."
             )

    assert %{"snapshot" => snap} = JSON.decode!(view_json)
    assert is_binary(snap)

    wait_res = Task.await(waiter, 2_000)
    assert wait_res.changed
    assert Map.get(wait_res.revs, "app.data", 0) > Map.get(cursor.revs, "app.data", 0)

    # Opt-in WebSocket extension exposes read-only "data.query" (validated through WSExtension.index).
    assert {:ok, indexed} = WSExtension.index([ProductDBExtension])
    assert Map.has_key?(indexed.ops, "data.query")
    assert "product_db" in indexed.names

    assert {:ok, %{"rows" => [["Ethiopia", 89.0]]}} =
             ProductDBExtension.run(
               "data.query",
               %{"sql" => "SELECT * FROM top_lots_view"},
               %{core: core_name},
               []
             )

    assert {:error, "query_failed", _} =
             ProductDBExtension.run(
               "data.query",
               %{"sql" => "DELETE FROM roast_batches"},
               %{core: core_name},
               []
             )

    assert :error = ProductDBExtension.cast_sql_params([%{"nested" => "bad"}])

    # ProductControl serves live BEAM API docs for Helyx.ProductDB.
    assert {:ok, api_doc} = ProductControl.read_guide("Helyx.ProductDB")
    assert api_doc =~ "Helyx.ProductDB"

    # Enter :safe mode: wire_extensions/0 and Helyx.DB.Server child stop, while bare data_query/data_write still repair app.db.
    assert :ok = ProductSupervisor.enter_safe_mode(sup_name)
    assert ProductSupervisor.status(sup_name).mode == :safe
    assert ProductSupervisor.status(sup_name).wire_extensions == []
    assert {:error, :not_found} = DBServer.path(RoastProduct.db_name(core_name))

    assert {:ok, repaired_json} =
             DataWrite.run(
               %{
                 "sql" => "UPDATE green_lots SET stock_kg = 20.0 WHERE id = ?1",
                 "params" => ["lot1"]
               },
               "."
             )

    assert %{"rows_affected" => 1} = JSON.decode!(repaired_json)

    assert {:ok, check_json} =
             DataQuery.run(%{"sql" => "SELECT stock_kg FROM green_lots WHERE id = 'lot1'"}, ".")

    assert %{"rows" => [[20.0]]} = JSON.decode!(check_json)
  end
end
