defmodule Helyx.DB do
  @moduledoc """
  SQLite WAL helper API shared by Core (`Helyx.Store`), bundled components
  (`Helyx.Hub`), and product databases (`Helyx.DB.Server`).

  Writes serialize through `transaction/3` on the target server's writer
  connection. Reads run concurrently in the caller process on short-lived
  `:readonly` WAL connections via `read/2`, `read_transaction/2`, `all/3`, and
  `one/3`. Products should start their own `Helyx.DB.Server` on
  `<data_dir>/app.db` so app tables remain isolated from Core's `helyx.db`.
  """

  alias Exqlite.Sqlite3

  @busy_ms 5_000
  @sidecars ["-wal", "-shm", "-journal"]

  @type target :: GenServer.server() | Sqlite3.db() | Path.t()
  @type tx_opt :: {:deadline, integer() | :infinity}

  @doc "The SQLite database path inside `sessions_dir`."
  @spec db_path(Path.t()) :: Path.t()
  def db_path(sessions_dir), do: Path.join(sessions_dir, "helyx.db")

  @doc "Creates `dir` with mode `0700` when absent; preserves existing directories."
  @spec mkdir(Path.t()) :: :ok | {:error, {:create_failed, File.posix()}}
  def mkdir(dir) do
    sessions = dir |> Path.absname() |> Path.expand()

    with :ok <- File.mkdir_p(Path.dirname(sessions)),
         :ok <- restrict_dir(sessions, File.mkdir(sessions)) do
      :ok
    else
      {:error, reason} -> {:error, {:create_failed, reason}}
    end
  end

  @doc """
  Runs `fun.(conn)` against a read-only WAL connection in the caller process.

  Accepts an open connection reference, a `Helyx.Store` or `Helyx.DB.Server`
  server, a sessions directory path, or a direct SQLite file path. Returns
  `fun.(conn)` directly, or `{:error, :failed}` when the store process or
  database file cannot be opened.
  """
  @spec read(target(), (Sqlite3.db() -> result)) :: result | {:error, :failed} when result: var
  def read(conn, fun) when is_reference(conn) and is_function(fun, 1), do: fun.(conn)

  def read(path, fun) when is_binary(path) and is_function(fun, 1) do
    case with_readonly_path(resolve_read_path(path), fun) do
      {:ok, result} -> result
      {:error, _reason} -> {:error, :failed}
    end
  end

  def read(store, fun) when is_function(fun, 1) do
    with path when is_binary(path) <- readonly_path(store),
         {:ok, result} <- with_readonly_path(path, fun) do
      result
    else
      _ -> {:error, :failed}
    end
  end

  @doc false
  def read_with_dir(store, fun) when is_function(fun, 2) do
    with dir when is_binary(dir) <- readonly_dir(store),
         {:ok, result} <- with_readonly(dir, &fun.(&1, dir)) do
      result
    else
      _ -> {:error, :failed}
    end
  end

  @doc false
  def with_readonly(sessions_dir, fun) when is_binary(sessions_dir) and is_function(fun, 1) do
    with_readonly_path(db_path(sessions_dir), fun)
  end

  defp with_readonly_path(path, fun) when is_binary(path) and is_function(fun, 1) do
    with {:ok, conn} <- open_readonly_path(path) do
      try do
        {:ok, fun.(conn)}
      after
        _ = Sqlite3.close(conn)
      end
    end
  end

  @doc """
  Runs `fun.(conn)` inside a `BEGIN DEFERRED` snapshot transaction.
  """
  @spec read_transaction(target(), (Sqlite3.db() -> result)) :: result | {:error, term()}
        when result: var
  def read_transaction(conn, fun) when is_reference(conn) and is_function(fun, 1) do
    case Sqlite3.execute(conn, "BEGIN DEFERRED") do
      :ok ->
        try do
          fun.(conn)
        after
          if Sqlite3.execute(conn, "COMMIT") != :ok do
            _ = Sqlite3.execute(conn, "ROLLBACK")
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def read_transaction(target, fun) when is_function(fun, 1),
    do: read(target, &read_transaction(&1, fun))

  @doc """
  Runs `fun.(conn)` inside a `BEGIN IMMEDIATE` transaction on the single writer.

  When `target` is a `Helyx.Store` server, the callback runs serialized in the
  writer process; exceptions roll back the transaction and re-raise in the caller
  without crashing the writer. Returning `:ok` or `{:ok, value}` commits; any
  other return value rolls back and is returned directly.

  Options:
  - `:deadline` — monotonic millisecond deadline or `:infinity` (default `:infinity`).
    Checked before starting and before `COMMIT`; returns `{:error, :timeout}` if elapsed.
  """
  @spec transaction(GenServer.server() | Sqlite3.db(), (Sqlite3.db() -> result), [tx_opt()]) ::
          result | {:error, term()}
        when result: var
  def transaction(target, fun, opts \\ []) when is_function(fun, 1) do
    deadline = Keyword.get(opts, :deadline, :infinity)

    cond do
      expired?(deadline) ->
        {:error, :timeout}

      is_reference(target) ->
        unwrap_tx(run_writer_transaction(target, deadline, fun))

      true ->
        target |> call_writer(deadline, fun) |> unwrap_tx()
    end
  end

  defp call_writer(store, deadline, fun) do
    if Helyx.DB.Server.same_db_path?(store) do
      exit({:calling_self, {__MODULE__, :transaction, [store]}})
    end

    timeout =
      case deadline do
        :infinity -> :infinity
        ms -> max(ms - System.monotonic_time(:millisecond) + 1_000, 1_000)
      end

    GenServer.call(store, {:db_transaction, deadline, fun}, timeout)
  catch
    :exit, {:calling_self, _} = reason -> exit(reason)
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :failed}
  end

  @doc """
  Checks or initializes a component schema in `_helyx_meta` inside one writer
  transaction.

  On first initialization, executes `schema_sql`, ensures `_helyx_meta` records
  `{component, version}`, and verifies all `required_tables` exist before
  committing. When `post_fun` is given, it runs inside the same transaction
  after the schema is confirmed ready or freshly initialized.
  """
  @spec ensure_schema(
          GenServer.server() | Sqlite3.db(),
          String.t(),
          [String.t()],
          pos_integer(),
          String.t(),
          (Sqlite3.db() -> :ok | {:error, term()}) | nil
        ) :: :ok | {:error, {:version, integer()} | {:missing_tables, [String.t()]} | term()}
  def ensure_schema(store, component, required_tables, version, schema_sql, post_fun \\ nil)
      when is_binary(component) and component != "" and is_list(required_tables) and
             required_tables != [] and is_integer(version) and version > 0 and
             is_binary(schema_sql) do
    transaction(
      store,
      &apply_schema(&1, component, required_tables, version, schema_sql, post_fun)
    )
  end

  defp apply_schema(conn, component, required_tables, version, schema_sql, post_fun) do
    case check_component_schema(conn, component, required_tables, version) do
      {:ok, :ready} ->
        run_post(conn, post_fun)

      {:ok, :init} ->
        with :ok <- exec(conn, schema_sql),
             :ok <- record_meta(conn, component, version),
             {:ok, :ready} <- check_component_schema(conn, component, required_tables, version) do
          run_post(conn, post_fun)
        end

      {:error, _} = error ->
        error
    end
  end

  defp record_meta(conn, component, version) do
    with :ok <-
           exec(
             conn,
             "CREATE TABLE IF NOT EXISTS _helyx_meta (component TEXT PRIMARY KEY, version INTEGER NOT NULL);"
           ) do
      run(
        conn,
        "INSERT OR IGNORE INTO _helyx_meta (component, version) VALUES (?1, ?2)",
        [component, version]
      )
    end
  end

  defp run_post(_conn, nil), do: :ok
  defp run_post(conn, fun), do: fun.(conn)

  @doc "Executes raw SQL (no bound parameters) on an open connection."
  @spec exec(Sqlite3.db(), String.t()) :: :ok | {:error, term()}
  def exec(conn, sql) when is_reference(conn) and is_binary(sql),
    do: Sqlite3.execute(conn, sql)

  @doc "Executes a parameterized SQL statement on an open connection and discards rows."
  @spec run(Sqlite3.db(), String.t(), [term()]) :: :ok | {:error, term()}
  def run(conn, sql, args \\ []) when is_reference(conn) and is_binary(sql) and is_list(args) do
    with {:ok, _rows} <- all(conn, sql, args), do: :ok
  end

  @doc "Executes a parameterized SQL query and returns all rows."
  @spec all(target(), String.t(), [term()]) :: {:ok, [[term()]]} | {:error, term()}
  def all(target, sql, args \\ [])

  def all(conn, sql, args) when is_reference(conn) and is_binary(sql) and is_list(args) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} ->
        try do
          with :ok <- Sqlite3.bind(stmt, args) do
            Sqlite3.fetch_all(conn, stmt)
          end
        after
          _ = Sqlite3.release(conn, stmt)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def all(target, sql, args) when is_binary(sql) and is_list(args),
    do: read(target, &all(&1, sql, args))

  @doc "Executes a parameterized SQL query and returns the first row or `nil`."
  @spec one(target(), String.t(), [term()]) :: {:ok, [term()] | nil} | {:error, term()}
  def one(target, sql, args \\ []) do
    with {:ok, rows} <- all(target, sql, args), do: {:ok, List.first(rows)}
  end

  @doc "Returns the number of rows modified by the most recent statement on `conn`."
  @spec changes(Sqlite3.db()) :: {:ok, non_neg_integer()} | {:error, term()}
  def changes(conn) when is_reference(conn), do: Sqlite3.changes(conn)

  @doc "Returns true when `reason` indicates SQLite busy/locked contention."
  @spec busy_error?(term()) :: boolean()
  def busy_error?(:busy), do: true

  def busy_error?(reason) when is_binary(reason),
    do: String.contains?(reason, "database is locked") or String.contains?(reason, "busy")

  def busy_error?(_reason), do: false

  @doc "Returns true when `reason` indicates a UNIQUE or PRIMARY KEY constraint error."
  @spec constraint_error?(term()) :: boolean()
  def constraint_error?(reason) when is_binary(reason),
    do:
      String.contains?(reason, "UNIQUE constraint failed") or
        String.contains?(reason, "PRIMARY KEY")

  def constraint_error?(_reason), do: false

  @doc "Returns true when `reason` indicates a FOREIGN KEY constraint error."
  @spec foreign_key_error?(term()) :: boolean()
  def foreign_key_error?(reason) when is_binary(reason),
    do: String.contains?(reason, "FOREIGN KEY constraint failed")

  def foreign_key_error?(_reason), do: false

  # -- Internal helpers shared with `Helyx.Store` and `Helyx.Store.Sqlite` --

  @doc false
  def run_writer_transaction(conn, deadline, fun) do
    if expired?(deadline) do
      {:error, :timeout}
    else
      case Sqlite3.execute(conn, "BEGIN IMMEDIATE") do
        :ok -> run_in_tx(conn, deadline, fun)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp run_in_tx(conn, deadline, fun) do
    finish_tx(conn, deadline, fun.(conn))
  catch
    kind, reason ->
      _ = Sqlite3.execute(conn, "ROLLBACK")
      {:__helyx_db_raise__, kind, reason, __STACKTRACE__}
  end

  defp finish_tx(conn, deadline, :ok), do: commit_tx(conn, deadline, :ok)
  defp finish_tx(conn, deadline, {:ok, _} = result), do: commit_tx(conn, deadline, result)
  defp finish_tx(conn, _deadline, result), do: rollback(conn, result)

  defp commit_tx(conn, deadline, result) do
    if expired?(deadline) do
      rollback(conn, {:error, :timeout})
    else
      case Sqlite3.execute(conn, "COMMIT") do
        :ok -> result
        {:error, reason} -> rollback(conn, {:error, reason})
      end
    end
  end

  defp rollback(conn, result) do
    _ = Sqlite3.execute(conn, "ROLLBACK")
    result
  end

  defp unwrap_tx({:__helyx_db_raise__, kind, reason, stacktrace}),
    do: :erlang.raise(kind, reason, stacktrace)

  defp unwrap_tx(result), do: result

  defp expired?(:infinity), do: false
  defp expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  defp resolve_read_path(path) do
    if File.dir?(path), do: db_path(path), else: path
  end

  defp open_readonly_path(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        case Sqlite3.open(path, mode: :readonly) do
          {:ok, conn} ->
            _ = Sqlite3.execute(conn, "PRAGMA busy_timeout = #{@busy_ms};")
            {:ok, conn}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, :enoent} ->
        {:error, :not_found}

      {:ok, _other} ->
        {:error, :not_regular}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp readonly_path(store) do
    case GenServer.whereis(store) do
      pid when is_pid(pid) and node(pid) == node() ->
        process_db_path(pid) || process_store_db_path(pid)

      _ ->
        nil
    end
  end

  defp process_db_path(pid) do
    case :erlang.process_info(pid, {:dictionary, :helyx_db_path}) do
      {{:dictionary, :helyx_db_path}, path} when is_binary(path) -> path
      _ -> nil
    end
  end

  defp process_store_db_path(pid) do
    case :erlang.process_info(pid, {:dictionary, :helyx_store_dir}) do
      {{:dictionary, :helyx_store_dir}, dir} when is_binary(dir) -> db_path(dir)
      _ -> nil
    end
  end

  defp readonly_dir(store) do
    with pid when is_pid(pid) and node(pid) == node() <- GenServer.whereis(store),
         {{:dictionary, :helyx_store_dir}, dir} when is_binary(dir) <-
           :erlang.process_info(pid, {:dictionary, :helyx_store_dir}) do
      dir
    else
      _ -> nil
    end
  end

  @doc false
  def check_component_schema(conn, component, required_tables, expected_version) do
    placeholders = Enum.map_join(1..length(required_tables), ", ", &"?#{&1}")

    sql =
      "SELECT user_version, (SELECT count(*) FROM sqlite_schema), " <>
        "(SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = '_helyx_meta'), " <>
        "(SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name IN (#{placeholders})) " <>
        "FROM pragma_user_version"

    case all(conn, sql, required_tables) do
      {:ok, [[0, 0, 0, 0]]} ->
        {:ok, :init}

      {:ok, [[0, _, 1, present]]} ->
        check_meta_component(conn, component, required_tables, present, expected_version)

      {:ok, [[version, _, _, _]]} ->
        {:error, {:version, version}}

      {:error, _} = error ->
        error
    end
  end

  defp check_meta_component(conn, component, required_tables, present, expected_version) do
    required = length(required_tables)

    case all(conn, "SELECT version FROM _helyx_meta WHERE component = ?1", [component]) do
      {:ok, [[version]]} when version == expected_version and present == required ->
        {:ok, :ready}

      {:ok, [[version]]} when version == expected_version ->
        {:error, {:missing_tables, find_missing_tables(conn, required_tables)}}

      {:ok, [[version]]} when is_integer(version) ->
        {:error, {:version, version}}

      {:ok, []} when present == 0 ->
        {:ok, :init}

      {:ok, _other} ->
        {:error, {:version, 0}}

      {:error, _} = error ->
        error
    end
  end

  defp find_missing_tables(conn, required_tables) do
    placeholders = Enum.map_join(1..length(required_tables), ", ", &"?#{&1}")

    case all(
           conn,
           "SELECT name FROM sqlite_schema WHERE type = 'table' AND name IN (#{placeholders})",
           required_tables
         ) do
      {:ok, rows} ->
        present = MapSet.new(rows, fn [name] -> name end)
        Enum.reject(required_tables, &MapSet.member?(present, &1))

      {:error, _} ->
        required_tables
    end
  end

  # SQLite can return BUSY immediately when concurrent connections switch to WAL mode.
  @doc false
  def set_wal(conn), do: set_wal(conn, System.monotonic_time(:millisecond) + @busy_ms)

  defp set_wal(conn, deadline) do
    case Sqlite3.execute(conn, "PRAGMA journal_mode = WAL;") do
      :ok ->
        :ok

      {:error, reason} = error ->
        if busy_error?(reason) and System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          set_wal(conn, deadline)
        else
          error
        end
    end
  end

  @doc false
  def prepare_private_file(path) do
    with {:ok, readonly?} <- check_db_files(path) do
      case File.lstat(path) do
        {:ok, %File.Stat{type: :regular}} -> {:ok, readonly?}
        {:error, :enoent} -> create_private_file(path, readonly?)
        {:ok, _other} -> {:error, :not_regular}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp check_db_files(path) do
    Enum.reduce_while(["" | @sidecars], {:ok, false}, fn suffix, {:ok, readonly?} ->
      case File.lstat(path <> suffix) do
        {:ok, %File.Stat{type: :regular, mode: mode}} ->
          {:cont, {:ok, readonly? or Bitwise.band(mode, 0o200) == 0}}

        {:error, :enoent} ->
          {:cont, {:ok, readonly?}}

        {:ok, _other} ->
          {:halt, {:error, :not_regular}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # Create inside a 0700 temp dir and publish via hardlink so the DB file is
  # never exposed with permissive umask bits in an existing directory.
  defp create_private_file(path, readonly?) do
    parent = Path.dirname(path)
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    tmp_dir = Path.join(parent, ".helyx-init-" <> token)

    with :ok <- File.mkdir_p(parent),
         :ok <- File.mkdir(tmp_dir) do
      link_private_file(tmp_dir, path, readonly?)
    end
  end

  defp link_private_file(tmp_dir, path, readonly?) do
    tmp_file = Path.join(tmp_dir, "db")

    try do
      with :ok <- File.chmod(tmp_dir, 0o700),
           :ok <- File.touch(tmp_file),
           :ok <- File.chmod(tmp_file, 0o600) do
        publish_private_file(tmp_file, path, readonly?)
      end
    after
      _ = File.rm(tmp_file)
      _ = File.rmdir(tmp_dir)
    end
  end

  defp publish_private_file(tmp_file, path, readonly?) do
    case File.ln(tmp_file, path) do
      :ok -> {:ok, readonly?}
      {:error, :eexist} -> check_db_files(path)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def restrict_db_files(path) do
    Enum.reduce_while(["" | @sidecars], {:ok, false}, fn suffix, {:ok, reopen?} ->
      case restrict_path(path <> suffix) do
        {:ok, restored_write?} -> {:cont, {:ok, reopen? or restored_write?}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp restrict_path(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        ensure_mode(path, Bitwise.band(mode, 0o777))

      {:ok, _other} ->
        {:error, :not_regular}

      {:error, :enoent} ->
        {:ok, false}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_mode(_path, 0o600), do: {:ok, false}

  defp ensure_mode(path, perms) do
    with :ok <- File.chmod(path, 0o600),
         do: {:ok, Bitwise.band(perms, 0o200) == 0}
  end

  defp restrict_dir(dir, :ok) do
    with {:error, _reason} = error <- File.chmod(dir, 0o700) do
      _ = File.rmdir(dir)
      error
    end
  end

  defp restrict_dir(dir, {:error, :eexist}),
    do: if(File.dir?(dir), do: :ok, else: {:error, :eexist})

  defp restrict_dir(_dir, error), do: error
end
