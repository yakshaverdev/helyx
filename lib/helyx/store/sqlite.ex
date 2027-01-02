defmodule Helyx.Store.Sqlite do
  @moduledoc false

  alias Exqlite.Sqlite3
  alias Helyx.DB

  @schema_version 4
  @core_tables ~w(sessions session_entries session_search suspensions suspended_calls suspension_tokens)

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
    initial_model TEXT,
    parent_kind TEXT CHECK (parent_kind IN ('child', 'fork')),
    parent_session_id TEXT,
    parent_call_id TEXT,
    parent_at TEXT,
    prompt TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    tools TEXT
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

  CREATE TABLE suspensions (
    session_id TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
    turn_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    model TEXT NOT NULL,
    modes TEXT NOT NULL,
    start_index INTEGER NOT NULL,
    any_delivered INTEGER NOT NULL DEFAULT 0
  );

  CREATE TABLE suspended_calls (
    session_id TEXT NOT NULL REFERENCES suspensions(session_id) ON DELETE CASCADE,
    call_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('tool', 'approval_ask')),
    tool TEXT NOT NULL,
    execution_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    position INTEGER NOT NULL,
    token TEXT,
    metadata TEXT NOT NULL,
    ask_id TEXT,
    request TEXT,
    hook TEXT,
    hook_answers TEXT NOT NULL DEFAULT '{}',
    stage TEXT NOT NULL DEFAULT 'waiting' CHECK (stage IN ('waiting', 'accepted', 'executing')),
    accepted TEXT,
    expires_at INTEGER,
    PRIMARY KEY (session_id, call_id)
  );

  CREATE TABLE suspension_tokens (
    session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    token_hash BLOB NOT NULL,
    PRIMARY KEY (session_id, token_hash)
  );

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

  def resolve_dir(opts) do
    case Keyword.get(opts, :dir) do
      dir when is_binary(dir) and dir != "" ->
        with :ok <- DB.mkdir(dir), do: {:ok, DB.db_path(dir), dir}

      _other ->
        {:error, {:invalid_option, :sessions_dir}}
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

  def run_stmt(db, stmt, args) do
    with :ok <- Sqlite3.bind(stmt, args),
         {:ok, _rows} <- Sqlite3.fetch_all(db, stmt) do
      :ok
    end
  after
    _ = Sqlite3.reset(stmt)
  end

  defp open_and_init(path) do
    with {:ok, readonly?} <- DB.prepare_private_file(path),
         {:ok, db} <- Sqlite3.open(path) do
      init_db(db, path, readonly?)
    end
  end

  defp init_db(db, path, readonly?) do
    with :ok <- Sqlite3.execute(db, @init_pragmas),
         {:ok, status} <- check_core_schema(db, in_tx?: false),
         {:ok, restored?} <- DB.restrict_db_files(path),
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
    with :ok <- DB.set_wal(db),
         :ok <- Sqlite3.execute(db, "PRAGMA synchronous = NORMAL;"),
         :ok <- ensure_schema(db, status),
         {:ok, _} <- DB.restrict_db_files(path) do
      {:ok, db}
    else
      {:error, reason} ->
        _ = Sqlite3.close(db)
        {:error, reason}
    end
  end

  @doc false
  def check_schema(db), do: check_core_schema(db, [])

  defp check_core_schema(db, opts) do
    check = fn conn -> DB.check_component_schema(conn, "core", @core_tables, @schema_version) end

    result =
      if Keyword.get(opts, :in_tx?, false),
        do: check.(db),
        else: DB.read_transaction(db, check)

    case result do
      {:error, {:version, n}} -> {:error, {:unknown_version, n}}
      {:error, {:missing_tables, _}} -> {:error, {:unknown_version, @schema_version}}
      other -> other
    end
  end

  defp ensure_schema(_db, :ready), do: :ok

  defp ensure_schema(db, :init) do
    DB.transaction(db, fn conn ->
      case check_core_schema(conn, in_tx?: true) do
        {:ok, :init} -> DB.exec(conn, @schema_sql)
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
end
