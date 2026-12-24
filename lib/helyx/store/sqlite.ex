defmodule Helyx.Store.Sqlite do
  @moduledoc false

  alias Exqlite.Sqlite3

  @schema_version 1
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

  PRAGMA user_version = 1;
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
    with :ok <- prepare_file(path),
         {:ok, db} <- Sqlite3.open(path) do
      case init_db(db, path) do
        :ok ->
          {:ok, db}

        {:error, reason} ->
          _ = Sqlite3.close(db)
          {:error, reason}
      end
    end
  end

  defp init_db(db, path) do
    with :ok <- Sqlite3.execute(db, @init_pragmas),
         {:ok, version} <- check_version(db),
         :ok <- set_wal(db),
         :ok <- Sqlite3.execute(db, "PRAGMA synchronous = NORMAL;"),
         :ok <- ensure_schema(db, version) do
      restrict_db_files(path)
    end
  end

  defp check_version(db) do
    case query_all(
           db,
           "SELECT user_version, (SELECT count(*) FROM sqlite_schema), " <>
             "(SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = 'sessions') " <>
             "FROM pragma_user_version",
           []
         ) do
      {:ok, [[0, 0, _]]} -> {:ok, 0}
      {:ok, [[@schema_version, _, 1]]} -> {:ok, @schema_version}
      {:ok, [[version, _, _]]} -> {:error, {:unknown_version, version}}
      {:error, _} = error -> error
    end
  end

  # SQLite can return BUSY immediately when concurrent connections switch to WAL mode.
  defp set_wal(db), do: set_wal(db, System.monotonic_time(:millisecond) + @busy_ms)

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

  defp busy_error?(:busy), do: true

  defp busy_error?(reason) when is_binary(reason),
    do: String.contains?(reason, "database is locked") or String.contains?(reason, "busy")

  defp busy_error?(_reason), do: false

  defp prepare_file(path) when path in [":memory:", ""], do: :ok

  defp prepare_file(path) do
    with :ok <- restrict_db_files(path) do
      case File.lstat(path) do
        {:ok, %File.Stat{type: :regular}} -> :ok
        {:error, :enoent} -> create_private_file(path)
        {:ok, _other} -> {:error, :not_regular}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp create_private_file(path) do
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
            :ok -> :ok
            {:error, :eexist} -> restrict_path(path)
            {:error, reason} -> {:error, reason}
          end
        end
      after
        _ = File.rm(tmp_file)
        _ = File.rmdir(tmp_dir)
      end
    end
  end

  defp restrict_db_files(path) when path in [":memory:", ""], do: :ok

  defp restrict_db_files(path) do
    Enum.reduce_while(["" | @sidecars], :ok, fn suffix, :ok ->
      case restrict_path(path <> suffix) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp restrict_path(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        if Bitwise.band(mode, 0o077) == 0, do: :ok, else: File.chmod(path, 0o600)

      {:ok, _other} ->
        {:error, :not_regular}

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_schema(_db, @schema_version), do: :ok

  defp ensure_schema(db, 0) do
    transaction(db, fn ->
      case check_version(db) do
        {:ok, 0} -> Sqlite3.execute(db, @schema_sql)
        {:ok, @schema_version} -> :ok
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
