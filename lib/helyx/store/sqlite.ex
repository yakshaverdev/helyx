defmodule Helyx.Store.Sqlite do
  @moduledoc false

  alias Exqlite.Sqlite3

  @schema_version 1
  @core_tables ~w(sessions session_entries session_search)
  @meta_table_list [["table", 2, 0, 1]]
  @meta_table_info [["component", "TEXT", 1, 1], ["version", "INTEGER", 1, 0]]
  @busy_ms 5_000
  @sidecars ["-wal", "-shm", "-journal"]

  @init_pragmas """
  PRAGMA busy_timeout = 5000;
  PRAGMA foreign_keys = ON;
  """

  @message_text """
  (SELECT group_concat(json_extract(c.value, '$.text'), ' ')
     FROM json_each(NEW.payload, '$.content') c
    WHERE json_extract(c.value, '$.type') = 'text')
  """

  @schema_sql """
  CREATE TABLE IF NOT EXISTS _helyx_meta (
    component TEXT PRIMARY KEY,
    version INTEGER NOT NULL
  ) STRICT;

  CREATE TABLE sessions (
    id TEXT PRIMARY KEY,
    cwd TEXT,
    model TEXT NOT NULL,
    parent_session_id TEXT,
    parent_call_id TEXT,
    prompt TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    limits TEXT
  );

  CREATE INDEX idx_sessions_updated
    ON sessions (updated_at DESC, id DESC);

  CREATE INDEX idx_sessions_cwd_updated
    ON sessions (cwd, updated_at DESC, id DESC);

  CREATE TABLE session_entries (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    type TEXT NOT NULL,
    timestamp TEXT NOT NULL,
    payload TEXT NOT NULL
  );

  CREATE INDEX idx_session_entries_session_seq
    ON session_entries (session_id, seq);

  CREATE UNIQUE INDEX idx_session_entries_session_msg_id
    ON session_entries (session_id, json_extract(payload, '$.id'))
    WHERE type = 'message' AND json_extract(payload, '$.id') IS NOT NULL;

  CREATE VIRTUAL TABLE session_search USING fts5(text, session_id UNINDEXED);

  CREATE TRIGGER session_search_insert AFTER INSERT ON session_entries
  WHEN NEW.type = 'message' AND json_extract(NEW.payload, '$.role') IN ('user', 'assistant')
  BEGIN
    INSERT INTO session_search (rowid, text, session_id)
    VALUES (NEW.seq, #{@message_text}, NEW.session_id);
  END;

  CREATE TRIGGER session_search_delete AFTER DELETE ON session_entries
  BEGIN
    DELETE FROM session_search WHERE rowid = OLD.seq;
  END;

  INSERT INTO _helyx_meta (component, version) VALUES ('core', #{@schema_version});
  """

  @stmt_specs [
    {:insert_entry,
     """
     INSERT INTO session_entries (session_id, type, timestamp, payload)
     VALUES (?1, ?2, ?3, ?4)
     ON CONFLICT (session_id, json_extract(payload, '$.id'))
     WHERE type = 'message' AND json_extract(payload, '$.id') IS NOT NULL
     DO NOTHING
     """},
    {:update_model, "UPDATE sessions SET model = ?1, updated_at = ?2 WHERE id = ?3"},
    {:update_prompt,
     "UPDATE sessions SET prompt = COALESCE(prompt, ?1), updated_at = ?2 WHERE id = ?3"},
    {:update_touch, "UPDATE sessions SET updated_at = ?1 WHERE id = ?2"}
  ]

  def db_path(sessions_dir), do: Path.join(sessions_dir, "helyx.db")

  def mkdir(dir) do
    sessions = dir |> Path.absname() |> Path.expand()

    with :ok <- File.mkdir_p(Path.dirname(sessions)),
         :ok <- restrict_dir(sessions, File.mkdir(sessions)) do
      :ok
    else
      {:error, reason} -> {:error, {:create_failed, reason}}
    end
  end

  def resolve_path(opts) do
    case {opts[:dir], opts[:path]} do
      {dir, nil} when is_binary(dir) ->
        with :ok <- mkdir(dir), do: {:ok, db_path(dir), dir}

      {nil, path} when is_binary(path) ->
        {:ok, path, nil}

      _ ->
        {:error, {:invalid_option, :sessions_dir}}
    end
  end

  def with_db(sessions_dir, fun) do
    with {:ok, db} <- open_readonly(sessions_dir) do
      try do
        {:ok, fun.(db)}
      after
        Sqlite3.close(db)
      end
    end
  end

  def open_readonly(sessions_dir) do
    path = db_path(sessions_dir)

    if File.regular?(path) do
      case Sqlite3.open(path, mode: :readonly) do
        {:ok, db} ->
          _ = Sqlite3.execute(db, "PRAGMA busy_timeout = 5000;")
          {:ok, db}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :not_found}
    end
  end

  def open_and_prepare(path) do
    with {:ok, db} <- open_and_init(path) do
      case prepare_stmts(db) do
        {:ok, stmts} ->
          {:ok, db, stmts}

        {:error, reason} ->
          _ = Sqlite3.close(db)
          {:error, reason}
      end
    end
  end

  def release_and_close(db, stmts) do
    Enum.each(Map.values(stmts), &Sqlite3.release(db, &1))
    _ = Sqlite3.close(db)
    :ok
  end

  def read_transaction(db, fun) do
    case Sqlite3.execute(db, "BEGIN DEFERRED") do
      :ok ->
        try do
          fun.()
        after
          if Sqlite3.execute(db, "COMMIT") != :ok do
            _ = Sqlite3.execute(db, "ROLLBACK")
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def transaction(db, fun) do
    case Sqlite3.execute(db, "BEGIN IMMEDIATE") do
      :ok ->
        case fun.() do
          :ok -> commit(db)
          {:error, _} = error -> rollback(db, error)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def run_stmt(db, stmt, args) do
    with :ok <- Sqlite3.bind(stmt, args),
         {:ok, _rows} <- Sqlite3.fetch_all(db, stmt) do
      :ok
    end
  after
    _ = Sqlite3.reset(stmt)
  end

  def run_sql(db, sql, args) do
    with {:ok, _rows} <- query_all(db, sql, args), do: :ok
  end

  def query_all(db, sql, args) do
    case Sqlite3.prepare(db, sql) do
      {:ok, stmt} ->
        try do
          with :ok <- Sqlite3.bind(stmt, args) do
            Sqlite3.fetch_all(db, stmt)
          end
        after
          Sqlite3.release(db, stmt)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def constraint_error?(reason) when is_binary(reason),
    do:
      String.contains?(reason, "UNIQUE constraint failed") or
        String.contains?(reason, "PRIMARY KEY")

  def constraint_error?(_reason), do: false

  def foreign_key_error?(reason) when is_binary(reason),
    do: String.contains?(reason, "FOREIGN KEY constraint failed")

  def foreign_key_error?(_reason), do: false

  defp restrict_dir(dir, :ok) do
    with {:error, _reason} = error <- File.chmod(dir, 0o700) do
      _ = File.rmdir(dir)
      error
    end
  end

  defp restrict_dir(dir, {:error, :eexist}),
    do: if(File.dir?(dir), do: :ok, else: {:error, :eexist})

  defp restrict_dir(_dir, error), do: error

  defp open_and_init(path) do
    with {:ok, readonly?} <- prepare_private_file(path),
         {:ok, db} <- Sqlite3.open(path) do
      init_db(db, path, readonly?)
    end
  end

  defp init_db(db, path, readonly?) do
    with :ok <- Sqlite3.execute(db, @init_pragmas),
         {:ok, status} <- check_core_schema(db, in_tx?: false),
         {:ok, restored?} <- restrict_db_files(path),
         {:ok, db} <- maybe_reopen(db, path, readonly? or restored?) do
      finish_init(db, path, status)
    else
      {:error, reason} ->
        _ = Sqlite3.close(db)
        {:error, reason}
    end
  end

  defp maybe_reopen(db, _path, false), do: {:ok, db}

  defp maybe_reopen(db, path, true) do
    _ = Sqlite3.close(db)

    with {:ok, fresh} <- Sqlite3.open(path) do
      case Sqlite3.execute(fresh, @init_pragmas) do
        :ok ->
          {:ok, fresh}

        {:error, reason} ->
          _ = Sqlite3.close(fresh)
          {:error, reason}
      end
    end
  end

  defp finish_init(db, path, status) do
    with :ok <- set_wal(db),
         :ok <- Sqlite3.execute(db, "PRAGMA synchronous = NORMAL;"),
         :ok <- ensure_schema(db, status),
         {:ok, _} <- restrict_db_files(path) do
      {:ok, db}
    else
      {:error, reason} ->
        _ = Sqlite3.close(db)
        {:error, reason}
    end
  end

  defp check_core_schema(db, opts) do
    case check_component_schema(db, "core", @core_tables, @schema_version, opts) do
      {:error, {:version, n}} -> {:error, {:unknown_version, n}}
      other -> other
    end
  end

  @doc false
  def check_component_schema(db, component, required_tables, expected_version, opts \\ []) do
    check = fn -> do_check_component_schema(db, component, required_tables, expected_version) end
    if Keyword.get(opts, :in_tx?, false), do: check.(), else: read_transaction(db, check)
  end

  defp do_check_component_schema(db, component, required_tables, expected_version) do
    placeholders = Enum.map_join(1..length(required_tables), ", ", &"?#{&1}")

    sql =
      "SELECT user_version, (SELECT count(*) FROM sqlite_schema), " <>
        "(SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = '_helyx_meta'), " <>
        "(SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name IN (#{placeholders})) " <>
        "FROM pragma_user_version"

    case query_all(db, sql, required_tables) do
      {:ok, [[0, 0, 0, 0]]} ->
        {:ok, :init}

      {:ok, [[0, _, 1, present]]} ->
        check_meta_component(db, component, present, length(required_tables), expected_version)

      {:ok, [[version, _, _, _]]} ->
        {:error, {:version, version}}

      {:error, _} = error ->
        error
    end
  end

  defp check_meta_component(db, component, present, required, expected_version) do
    with :ok <- valid_meta_table(db),
         {:ok, rows} <-
           query_all(db, "SELECT version FROM _helyx_meta WHERE component = ?1", [component]) do
      case rows do
        [[version]] when version == expected_version and present == required -> {:ok, :ready}
        [[version]] -> {:error, {:version, version}}
        [] when present == 0 -> {:ok, :init}
        _ -> {:error, {:version, 0}}
      end
    end
  end

  defp valid_meta_table(db) do
    with {:ok, @meta_table_list} <-
           query_all(
             db,
             "SELECT type, ncol, wr, strict FROM pragma_table_list('_helyx_meta')",
             []
           ),
         {:ok, @meta_table_info} <-
           query_all(
             db,
             ~s|SELECT name, type, "notnull", pk FROM pragma_table_info('_helyx_meta') ORDER BY cid|,
             []
           ) do
      :ok
    else
      {:ok, _other} -> {:error, {:version, 0}}
      {:error, _} = error -> error
    end
  end

  # SQLite can return BUSY immediately when concurrent connections switch to WAL mode.
  @doc false
  def set_wal(db), do: set_wal(db, System.monotonic_time(:millisecond) + @busy_ms)

  defp set_wal(db, deadline) do
    case Sqlite3.execute(db, "PRAGMA journal_mode = WAL;") do
      :ok ->
        :ok

      {:error, reason} = error ->
        if busy_error?(reason) and System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          set_wal(db, deadline)
        else
          error
        end
    end
  end

  @doc false
  def busy_error?(:busy), do: true

  def busy_error?(reason) when is_binary(reason),
    do: String.contains?(reason, "database is locked") or String.contains?(reason, "busy")

  def busy_error?(_reason), do: false

  @doc false
  def prepare_private_file(path) when path in [":memory:", ""], do: {:ok, false}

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

  defp create_private_file(path, readonly?) do
    parent = Path.dirname(path)
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    tmp_dir = Path.join(parent, ".helyx-init-" <> token)
    tmp_file = Path.join(tmp_dir, "db")

    with :ok <- File.mkdir_p(parent),
         :ok <- File.mkdir(tmp_dir) do
      try do
        with :ok <- File.chmod(tmp_dir, 0o700),
             :ok <- File.touch(tmp_file),
             :ok <- File.chmod(tmp_file, 0o600) do
          case File.ln(tmp_file, path) do
            :ok -> {:ok, readonly?}
            {:error, :eexist} -> check_db_files(path)
            {:error, reason} -> {:error, reason}
          end
        end
      after
        _ = File.rm(tmp_file)
        _ = File.rmdir(tmp_dir)
      end
    end
  end

  @doc false
  def restrict_db_files(path) when path in [":memory:", ""], do: {:ok, false}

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

  defp ensure_schema(_db, :ready), do: :ok

  defp ensure_schema(db, :init) do
    transaction(db, fn ->
      case check_core_schema(db, in_tx?: true) do
        {:ok, :init} -> Sqlite3.execute(db, @schema_sql)
        {:ok, :ready} -> :ok
        {:error, _} = error -> error
      end
    end)
  end

  defp prepare_stmts(db) do
    Enum.reduce_while(@stmt_specs, {:ok, %{}}, fn {key, sql}, {:ok, acc} ->
      case Sqlite3.prepare(db, sql) do
        {:ok, stmt} ->
          {:cont, {:ok, Map.put(acc, key, stmt)}}

        {:error, reason} ->
          Enum.each(Map.values(acc), &Sqlite3.release(db, &1))
          {:halt, {:error, reason}}
      end
    end)
  end

  defp commit(db) do
    case Sqlite3.execute(db, "COMMIT") do
      :ok -> :ok
      {:error, reason} -> rollback(db, {:error, reason})
    end
  end

  defp rollback(db, error) do
    _ = Sqlite3.execute(db, "ROLLBACK")
    error
  end
end
