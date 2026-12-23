defmodule Helyx.Store.Sqlite do
  @moduledoc false

  alias Exqlite.Sqlite3

  @schema_version 5
  @sidecars ["-wal", "-shm", "-journal"]

  @pragmas """
  PRAGMA journal_mode = WAL;
  PRAGMA synchronous = NORMAL;
  PRAGMA foreign_keys = ON;
  PRAGMA busy_timeout = 5000;
  """

  @schema_sql """
  CREATE TABLE IF NOT EXISTS sessions (
    id TEXT PRIMARY KEY,
    cwd TEXT NOT NULL,
    model TEXT NOT NULL,
    parent_session_id TEXT,
    parent_call_id TEXT,
    prompt TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  );

  CREATE INDEX IF NOT EXISTS idx_sessions_updated
    ON sessions (updated_at DESC, id DESC);

  CREATE INDEX IF NOT EXISTS idx_sessions_cwd_updated
    ON sessions (cwd, updated_at DESC, id DESC);

  CREATE TABLE IF NOT EXISTS session_entries (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    type TEXT NOT NULL,
    timestamp TEXT NOT NULL,
    payload TEXT NOT NULL
  );

  CREATE INDEX IF NOT EXISTS idx_session_entries_session_seq
    ON session_entries (session_id, seq);

  PRAGMA user_version = 1;
  """

  # Version 2: a full-text index of the text of user and assistant messages,
  # one row per entry (rowid = seq), kept in sync by triggers.
  @message_text """
  (SELECT group_concat(json_extract(c.value, '$.text'), ' ')
     FROM json_each(NEW.payload, '$.content') c
    WHERE json_extract(c.value, '$.type') = 'text')
  """

  @search_sql """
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

  INSERT INTO session_search (rowid, text, session_id)
  SELECT NEW.seq, #{@message_text}, NEW.session_id
    FROM session_entries NEW
   WHERE NEW.type = 'message' AND json_extract(NEW.payload, '$.role') IN ('user', 'assistant');

  PRAGMA user_version = 2;
  """

  # Version 3: deduplicate legacy duplicate message IDs and enforce uniqueness
  # per session so retried appends are idempotent without an extra lookup.
  @message_id_index_sql """
  DELETE FROM session_entries
  WHERE type = 'message'
    AND json_extract(payload, '$.id') IS NOT NULL
    AND seq NOT IN (
      SELECT MIN(seq)
      FROM session_entries
      WHERE type = 'message'
        AND json_extract(payload, '$.id') IS NOT NULL
      GROUP BY session_id, json_extract(payload, '$.id')
    );

  CREATE UNIQUE INDEX IF NOT EXISTS idx_session_entries_session_msg_id
    ON session_entries (session_id, json_extract(payload, '$.id'))
    WHERE type = 'message' AND json_extract(payload, '$.id') IS NOT NULL;

  PRAGMA user_version = 3;
  """

  # Version 4: persist non-secret session execution limits (tools, modes, token
  # cap, provider allowlist). Existing v3 rows keep NULL (unrestricted unless
  # narrowed by the resuming caller).
  @limits_sql """
  ALTER TABLE sessions ADD COLUMN limits TEXT;

  PRAGMA user_version = 4;
  """

  # Version 5: make sessions.cwd nullable so non-coding sessions do not require a
  # filesystem working directory. Rebuilds `sessions` with foreign_keys disabled
  # outside the transaction so `session_entries` ON DELETE CASCADE is not triggered.
  @nullable_cwd_sql """
  CREATE TABLE sessions_v5 (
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

  INSERT INTO sessions_v5 (
    id, cwd, model, parent_session_id, parent_call_id, prompt, created_at, updated_at, limits
  )
  SELECT id, cwd, model, parent_session_id, parent_call_id, prompt, created_at, updated_at, limits
  FROM sessions;

  DROP TABLE sessions;
  ALTER TABLE sessions_v5 RENAME TO sessions;

  CREATE INDEX IF NOT EXISTS idx_sessions_updated
    ON sessions (updated_at DESC, id DESC);

  CREATE INDEX IF NOT EXISTS idx_sessions_cwd_updated
    ON sessions (cwd, updated_at DESC, id DESC);

  PRAGMA user_version = 5;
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
    with {:ok, db} <- open_and_migrate(path) do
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

  defp open_and_migrate(path) do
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
    with :ok <- Sqlite3.execute(db, @pragmas),
         {:ok, [[version]]} <- query_all(db, "PRAGMA user_version", []),
         :ok <- migrate(db, version) do
      restrict_db_files(path)
    end
  end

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

  defp migrate(db, 0) do
    with :ok <- Sqlite3.execute(db, @schema_sql), do: migrate(db, 1)
  end

  defp migrate(db, 1) do
    with :ok <- transaction(db, fn -> Sqlite3.execute(db, @search_sql) end), do: migrate(db, 2)
  end

  defp migrate(db, 2) do
    with :ok <- transaction(db, fn -> Sqlite3.execute(db, @message_id_index_sql) end),
         do: migrate(db, 3)
  end

  defp migrate(db, 3) do
    with :ok <- transaction(db, fn -> Sqlite3.execute(db, @limits_sql) end),
         do: migrate(db, 4)
  end

  defp migrate(db, 4) do
    with :ok <- Sqlite3.execute(db, "PRAGMA foreign_keys = OFF;") do
      result =
        try do
          transaction(db, fn ->
            with :ok <- Sqlite3.execute(db, @nullable_cwd_sql),
                 {:ok, []} <- query_all(db, "PRAGMA foreign_key_check", []) do
              :ok
            else
              {:ok, violations} -> {:error, {:foreign_key_check_failed, violations}}
              {:error, _} = error -> error
            end
          end)
        after
          _ = Sqlite3.execute(db, "PRAGMA foreign_keys = ON;")
        end

      with :ok <- result,
           :ok <- Sqlite3.execute(db, "PRAGMA foreign_keys = ON;"),
           do: migrate(db, 5)
    end
  end

  defp migrate(_db, @schema_version), do: :ok
  defp migrate(_db, version), do: {:error, {:unknown_version, version}}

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
