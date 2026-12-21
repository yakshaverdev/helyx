defmodule Helyx.Store do
  @moduledoc """
  Unified SQLite WAL store for Helyx sessions and transcript entries.

  When `Helyx.Core` starts with `:sessions_dir`, it supervises one `Helyx.Store`
  process that opens `<sessions_dir>/helyx.db` in WAL mode. Offline readers
  can read the same database concurrently via `with_db/2`.
  """

  use GenServer

  require Logger

  import Helyx.Usage, only: [wire_tokens?: 1]

  alias Exqlite.Sqlite3
  alias Helyx.Message
  alias Helyx.Session.{HookEntry, Id, Input, ToolRegistry, Transcript}
  alias Helyx.Sessions.Summary
  alias Helyx.Store.Codec

  @schema_version 3
  @export_version 1
  @default_search_limit 20
  @max_search_limit 100
  @max_query_bytes 1_000
  @max_system_bytes 262_144
  @max_summary_bytes Helyx.Summary.max_bytes()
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

  @enforce_keys [:store, :dir, :session_id]
  defstruct [:store, :dir, :session_id, system_hash: :unset]

  @type t :: %__MODULE__{
          store: GenServer.server(),
          dir: Path.t() | nil,
          session_id: String.t(),
          system_hash: binary() | nil | :unset
        }

  @type server_or_db :: GenServer.server() | Sqlite3.db()

  @type session_meta :: %{
          id: String.t(),
          cwd: String.t(),
          model: String.t(),
          parent: Helyx.Sessions.Live.parent(),
          prompt: String.t(),
          created_at: non_neg_integer(),
          updated_at: non_neg_integer()
        }

  @type entry_row :: %{
          seq: pos_integer(),
          session_id: String.t(),
          type: String.t(),
          timestamp: String.t(),
          payload: map()
        }

  @type search_hit :: %{
          session_id: String.t(),
          cwd: String.t(),
          model: String.t(),
          snippet: String.t(),
          updated_at: integer()
        }

  defmodule Resumed do
    @moduledoc """
    State restored from `Helyx.Store.load_session/3`.
    """
    @enforce_keys [:handle, :id, :cwd, :model, :messages]
    defstruct [
      :handle,
      :id,
      :cwd,
      :model,
      :messages,
      :parent,
      :summary,
      :compacted,
      resume_ids: %{},
      activated: []
    ]

    @type t :: %__MODULE__{
            handle: Helyx.Store.t(),
            id: String.t(),
            cwd: String.t(),
            model: String.t(),
            messages: [Message.t()],
            parent: Helyx.Sessions.Live.parent(),
            summary: Helyx.Summary.t() | nil,
            compacted: Helyx.Session.Totals.compaction() | nil,
            resume_ids: %{String.t() => Transcript.label()},
            activated: [String.t()]
          }
  end

  @doc "Starts a `Helyx.Store` process. Options: `:dir` (sessions folder) or `:path` (e.g. `\":memory:\"`), and optional `:name`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {gen_opts, store_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, store_opts, gen_opts)
  end

  @doc "The SQLite database path inside `sessions_dir`."
  @spec db_path(Path.t()) :: Path.t()
  def db_path(sessions_dir), do: Path.join(sessions_dir, "helyx.db")

  @doc "The most bytes stored for one system prompt entry: #{@max_system_bytes}."
  @spec max_system_bytes() :: pos_integer()
  def max_system_bytes, do: @max_system_bytes

  @doc """
  Makes the sessions folder `dir`. A folder created by this call gets mode
  0700; an existing folder keeps its mode.
  """
  @spec mkdir(Path.t()) :: :ok | {:error, {:create_failed, File.posix()}}
  def mkdir(dir) do
    sessions = dir |> Path.absname() |> Path.expand()

    with :ok <- File.mkdir_p(Path.dirname(sessions)),
         :ok <- restrict(sessions, File.mkdir(sessions)) do
      :ok
    else
      {:error, reason} -> {:error, {:create_failed, reason}}
    end
  end

  defp restrict(dir, :ok) do
    with {:error, _reason} = error <- File.chmod(dir, 0o700) do
      _ = File.rmdir(dir)
      error
    end
  end

  defp restrict(dir, {:error, :eexist}), do: if(File.dir?(dir), do: :ok, else: {:error, :eexist})
  defp restrict(_dir, error), do: error

  @doc """
  Opens `helyx.db` in `sessions_dir` in read-only mode, runs `fun.(db)`, and
  closes the connection. Returns `{:error, :not_found}` when no database exists.
  """
  @spec with_db(Path.t(), (Sqlite3.db() -> result)) ::
          {:ok, result} | {:error, :not_found | term()}
        when result: var
  def with_db(sessions_dir, fun) when is_binary(sessions_dir) and is_function(fun, 1) do
    with {:ok, db} <- open_readonly(sessions_dir) do
      try do
        {:ok, fun.(db)}
      after
        Sqlite3.close(db)
      end
    end
  end

  @doc "Opens `helyx.db` in `sessions_dir` in read-only mode."
  @spec open_readonly(Path.t()) :: {:ok, Sqlite3.db()} | {:error, :not_found | term()}
  def open_readonly(sessions_dir) when is_binary(sessions_dir) do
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

  @doc """
  Creates a new session row atomically. Returns `{:error, {:create_failed, :eexist}}`
  if a session with `id` already exists.
  """
  @spec create_session(
          GenServer.server(),
          String.t(),
          String.t(),
          String.t(),
          Helyx.Sessions.Live.parent(),
          keyword()
        ) :: {:ok, t()} | {:error, {:create_failed, term()}}
  def create_session(store, id, cwd, model, parent \\ nil, opts \\ []) do
    GenServer.call(store, {:create_session, store, id, cwd, model, parent, opts}, :infinity)
  end

  @doc "Appends a raw entry map to `session_id` and updates session metadata."
  @spec append_entry(GenServer.server(), String.t(), String.t(), map(), keyword()) ::
          :ok | {:error, term()}
  def append_entry(store, session_id, type, payload_map, opts \\ [])
      when is_binary(session_id) and is_binary(type) and is_map(payload_map) do
    payload = JSON.encode!(payload_map)
    meta = entry_meta_update(type, payload_map)
    GenServer.call(store, {:append_entry, session_id, type, payload, meta, opts}, :infinity)
  end

  @doc "Deletes a session, its descendant child sessions, their entries, and their full-text search rows."
  @spec delete_session(GenServer.server(), String.t()) ::
          :ok | {:error, :invalid_id | :not_found | term()}
  def delete_session(store, id) do
    if Id.valid?(id) do
      GenServer.call(store, {:delete_session, id}, :infinity)
    else
      {:error, :invalid_id}
    end
  end

  @doc "Appends one completed message to the session."
  @spec append_message(t(), Message.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def append_message(%__MODULE__{} = handle, %Message{} = message, opts \\ []) do
    with :ok <-
           append_entry(handle.store, handle.session_id, "message", Codec.encode(message), opts) do
      {:ok, handle}
    end
  end

  @doc "Appends a model change entry and updates the session's current model."
  @spec append_model_change(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def append_model_change(%__MODULE__{} = handle, model) when is_binary(model) do
    payload = %{"type" => "model_change", "model" => model}

    with :ok <- append_entry(handle.store, handle.session_id, "model_change", payload) do
      {:ok, handle}
    end
  end

  @doc "Appends a tools change entry recording the activated tool names."
  @spec append_tools_change(t(), [String.t()]) :: {:ok, t()} | {:error, term()}
  def append_tools_change(%__MODULE__{} = handle, names) when is_list(names) do
    payload = %{"type" => "tools_change", "activated" => names}

    with :ok <- append_entry(handle.store, handle.session_id, "tools_change", payload) do
      {:ok, handle}
    end
  end

  @doc "Appends a provider resume id entry."
  @spec append_resume_id(t(), String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def append_resume_id(%__MODULE__{} = handle, provider_id, id)
      when is_binary(provider_id) and is_binary(id) do
    payload = %{"type" => "resume_id", "provider" => provider_id, "resume_id" => id}

    with :ok <- append_entry(handle.store, handle.session_id, "resume_id", payload) do
      {:ok, handle}
    end
  end

  @doc "Appends a provider compaction entry."
  @spec append_compaction(
          t(),
          String.t(),
          :manual | :auto,
          integer() | nil,
          integer() | nil,
          String.t() | nil
        ) :: {:ok, t()} | {:error, term()}
  def append_compaction(%__MODULE__{} = handle, provider_id, trigger, before, after_, last_id)
      when is_binary(provider_id) and trigger in [:manual, :auto] do
    payload = %{
      "type" => "compaction",
      "provider" => provider_id,
      "trigger" => Atom.to_string(trigger),
      "tokens_before" => before,
      "tokens_after" => after_,
      "last_id" => last_id
    }

    with :ok <- append_entry(handle.store, handle.session_id, "compaction", payload) do
      {:ok, handle}
    end
  end

  @doc "Appends a Helyx summary compaction entry."
  @spec append_summary(t(), Helyx.Summary.t(), String.t() | nil) :: {:ok, t()} | {:error, term()}
  def append_summary(%__MODULE__{} = handle, %Helyx.Summary{} = summary, last_id) do
    payload = %{
      "type" => "summary",
      "summary" => summary.text,
      "first_kept_id" => summary.first_kept_id,
      "tokens_before" => summary.tokens_before,
      "last_id" => last_id
    }

    with :ok <- append_entry(handle.store, handle.session_id, "summary", payload) do
      {:ok, handle}
    end
  end

  @doc """
  Appends a system prompt entry unless its SHA-256 hash matches the previous one
  written on this handle. Texts over #{@max_system_bytes} bytes are truncated on
  a UTF-8 character boundary.
  """
  @spec append_system_prompt(t(), String.t() | nil) :: {:ok, t()} | {:error, term()}
  def append_system_prompt(%__MODULE__{system_hash: last} = handle, system)
      when is_binary(system) or is_nil(system) do
    case system && :crypto.hash(:sha256, system) do
      ^last ->
        {:ok, handle}

      hash ->
        payload = %{
          "type" => "system_prompt",
          "system" => cap_system(system),
          "bytes" => if(system, do: byte_size(system), else: 0)
        }

        with :ok <- append_entry(handle.store, handle.session_id, "system_prompt", payload) do
          {:ok, %{handle | system_hash: hash}}
        end
    end
  end

  @doc "Appends a hook entry map."
  @spec append_hook(t(), map()) :: {:ok, t()} | {:error, term()}
  def append_hook(%__MODULE__{} = handle, entry) when is_map(entry) do
    with :ok <- append_entry(handle.store, handle.session_id, "hook", entry) do
      {:ok, handle}
    end
  end

  @doc """
  Loads a session and folds its ordered entries into a `%Helyx.Store.Resumed{}`
  struct. When `cwd` is non-nil, verifies that the stored session belongs to `cwd`.
  """
  @spec load_session(GenServer.server(), String.t(), String.t() | nil) ::
          {:ok, Resumed.t()} | {:error, term()}
  def load_session(store, id, cwd \\ nil) do
    read(store, &do_load_session(&1, store, &2, id, cwd), {:load_session, store, id, cwd})
  end

  @doc """
  Picks the session to resume: either by `:id` (checking `cwd` if non-nil) or the
  most recent top-level session for `cwd` that has at least one message.
  """
  @spec pick(GenServer.server(), String.t() | nil, keyword()) ::
          {:ok, String.t(), String.t()}
          | {:error, :not_found | :invalid_id | :invalid_cwd | term()}
  def pick(store, cwd, opts \\ []) do
    GenServer.call(store, {:pick, cwd, opts}, :infinity)
  end

  @doc "Looks up session metadata by id."
  @spec find(server_or_db(), String.t()) ::
          {:ok, session_meta()} | {:error, :not_found | :invalid_id | term()}
  def find(db, id) when is_reference(db), do: do_find(db, id)
  def find(store, id), do: GenServer.call(store, {:find, id}, :infinity)

  @doc """
  Returns one keyset-paginated page of saved top-level sessions (those with at
  least one message), newest first by `(updated_at DESC, id DESC)`.
  """
  @spec list_saved(
          GenServer.server(),
          Path.t() | :all,
          pos_integer(),
          {integer(), String.t()} | nil
        ) ::
          {:ok, [Summary.t()], String.t() | nil} | {:error, term()}
  def list_saved(store, scope, limit, cursor \\ nil) do
    read(
      store,
      fn db, _dir -> do_list_saved(db, scope, limit, cursor) end,
      {:list_saved, scope, limit, cursor}
    )
  end

  @doc "Lists session metadata rows (including children by default), newest first."
  @spec list_sessions(server_or_db(), keyword()) :: {:ok, [session_meta()]} | {:error, term()}
  def list_sessions(db, opts \\ [])
  def list_sessions(db, opts) when is_reference(db), do: do_list_sessions(db, opts)
  def list_sessions(store, opts), do: GenServer.call(store, {:list_sessions, opts}, :infinity)

  @doc "Lists decoded entries ordered by `seq ASC`, optionally filtered by `:session_id`."
  @spec list_entries(server_or_db(), keyword()) :: {:ok, [entry_row()]} | {:error, term()}
  def list_entries(db, opts \\ [])
  def list_entries(db, opts) when is_reference(db), do: do_list_entries(db, opts)
  def list_entries(store, opts), do: GenServer.call(store, {:list_entries, opts}, :infinity)

  @doc """
  Searches the text of the user and assistant messages of saved top-level
  sessions with SQLite FTS5. Each word of `query` must appear; the best match
  per session comes first. Options: `:cwd` (one folder), and `:limit` from 1
  to #{@max_search_limit} (default #{@default_search_limit}). The optional
  session filter `:scope` is `{:only, ids}` or `{:except, ids}`. A `nil` store,
  of a Core with no `:sessions_dir`, checks the arguments and finds nothing.

  Errors: `:invalid_query` (no word, or over #{@max_query_bytes} bytes),
  `:invalid_cwd`, and `:invalid_limit`.
  """
  @spec search(server_or_db() | nil, String.t(), keyword()) ::
          {:ok, [search_hit()]}
          | {:error, :invalid_query | :invalid_cwd | :invalid_limit | term()}
  def search(store, query, opts \\ []) do
    scope = Keyword.get(opts, :scope, :all)

    with {:ok, match} <- match_query(query),
         {:ok, cwd} <- search_cwd(Keyword.get(opts, :cwd)),
         {:ok, limit} <- search_limit(Keyword.get(opts, :limit, @default_search_limit)) do
      run_search(store, match, cwd, limit, scope)
    end
  end

  defp run_search(nil, _match, _cwd, _limit, _scope), do: {:ok, []}

  defp run_search(db, match, cwd, limit, scope) when is_reference(db),
    do: do_search(db, match, cwd, limit, scope)

  defp run_search(store, match, cwd, limit, scope) do
    read(
      store,
      fn db, _dir -> do_search(db, match, cwd, limit, scope) end,
      {:search, match, cwd, limit, scope}
    )
  end

  @doc "Imports one version 1 session file without replacing an existing session."
  def import_jsonl(store, path) do
    id = Path.basename(path, ".jsonl")

    with true <- Id.valid?(id) or {:error, :invalid_id},
         {:ok, %File.Stat{type: :regular, mtime: mtime}} <- File.lstat(path, time: :posix),
         {:ok, bytes} <- File.read(path),
         [first | entries] <- String.split(bytes, "\n", trim: true),
         {:ok, %{"type" => "session", "version" => 1, "cwd" => cwd, "model" => model} = header} <-
           Helyx.JSON.decode(first),
         {:ok, cwd} <- Input.cwd(cwd),
         true <- is_binary(model) or {:error, :invalid_model},
         {:ok, _} <- Helyx.ModelRef.parse(model),
         {:ok, parent} <- Input.header_parent(header["parent"]) do
      GenServer.call(store, {:import, id, cwd, model, parent, mtime, entries}, :infinity)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_header}
    end
  end

  @doc "Exports a session as JSONL (header line followed by entry lines)."
  @spec export_jsonl(GenServer.server(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def export_jsonl(store, session_id) do
    with {:ok, meta} <- find(store, session_id),
         {:ok, entries} <- list_entries(store, session_id: session_id) do
      header =
        %{
          "type" => "session",
          "version" => @export_version,
          "id" => meta.id,
          "cwd" => meta.cwd,
          "model" => meta.model,
          "ts" => DateTime.from_unix!(meta.created_at) |> DateTime.to_iso8601()
        }
        |> maybe_put_parent(meta.parent)

      lines =
        [JSON.encode!(header) | Enum.map(entries, &encode_jsonl_entry/1)]
        |> Enum.map(&[&1, "\n"])
        |> IO.iodata_to_binary()

      {:ok, lines}
    end
  end

  @doc "Exports a session transcript as Markdown."
  @spec export_markdown(GenServer.server(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def export_markdown(store, session_id) do
    with {:ok, resumed} <- load_session(store, session_id) do
      header = [
        "# Session ",
        resumed.id,
        "\n\n- **Directory:** `",
        resumed.cwd,
        "`\n- **Model:** `",
        resumed.model,
        "`\n"
      ]

      body = Enum.map(resumed.messages, &format_markdown_message/1)
      {:ok, IO.iodata_to_binary([header | body])}
    end
  end

  @doc false
  # Executes raw SQL on the store connection (maintenance and tests).
  @spec execute(GenServer.server(), String.t(), [term()]) :: :ok | {:error, term()}
  def execute(store, sql, args \\ []) do
    GenServer.call(store, {:execute, sql, args}, :infinity)
  end

  # -- GenServer callbacks --

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, path, dir} <- resolve_path(opts),
         {:ok, db, stmts} <- open_and_prepare(path) do
      if is_binary(dir), do: Process.put(:helyx_store_dir, dir)
      {:ok, %{db: db, dir: dir, path: path, stmts: stmts}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, %{db: db, stmts: stmts}) do
    Enum.each(Map.values(stmts), &Sqlite3.release(db, &1))
    _ = Sqlite3.close(db)
    :ok
  end

  @impl true
  def handle_call({:import, id, cwd, model, parent, mtime, entries}, _from, state) do
    result =
      transaction(state.db, fn ->
        with :ok <- do_create_session(state.db, id, cwd, model, parent, now: mtime),
             :ok <- import_entries(state.db, state.stmts, id, mtime, entries),
             {:ok, _} <- do_load_session_in_tx(state.db, self(), state.dir, id, cwd),
             do: :ok
      end)

    {:reply, result, state}
  end

  def handle_call({:create_session, store, id, cwd, model, parent, opts}, _from, state) do
    reply =
      with :ok <- do_create_session(state.db, id, cwd, model, parent, opts) do
        {:ok, %__MODULE__{store: store, dir: state.dir, session_id: id}}
      end

    {:reply, reply, state}
  end

  def handle_call({:append_entry, session_id, type, payload, meta, opts}, _from, state) do
    {:reply, do_append_entry(state.db, state.stmts, session_id, type, payload, meta, opts), state}
  end

  def handle_call({:delete_session, id}, _from, state) do
    {:reply, do_delete_session(state.db, id), state}
  end

  def handle_call({:load_session, store, id, cwd}, _from, state) do
    {:reply, do_load_session(state.db, store, state.dir, id, cwd), state}
  end

  def handle_call({:pick, cwd, opts}, _from, state) do
    {:reply, do_pick(state.db, cwd, opts), state}
  end

  def handle_call({:find, id}, _from, state) do
    {:reply, do_find(state.db, id), state}
  end

  def handle_call({:list_saved, scope, limit, cursor}, _from, state) do
    {:reply, do_list_saved(state.db, scope, limit, cursor), state}
  end

  def handle_call({:list_sessions, opts}, _from, state) do
    {:reply, do_list_sessions(state.db, opts), state}
  end

  def handle_call({:list_entries, opts}, _from, state) do
    {:reply, do_list_entries(state.db, opts), state}
  end

  def handle_call({:search, match, cwd, limit, scope}, _from, state) do
    {:reply, do_search(state.db, match, cwd, limit, scope), state}
  end

  def handle_call({:execute, sql, []}, _from, state) do
    {:reply, Sqlite3.execute(state.db, sql), state}
  end

  def handle_call({:execute, sql, args}, _from, state) do
    {:reply, run_sql(state.db, sql, args), state}
  end

  # -- Open & Schema --

  defp resolve_path(opts) do
    case {opts[:dir], opts[:path]} do
      {dir, nil} when is_binary(dir) ->
        with :ok <- mkdir(dir), do: {:ok, db_path(dir), dir}

      {nil, path} when is_binary(path) ->
        {:ok, path, nil}

      _ ->
        {:error, {:invalid_option, :sessions_dir}}
    end
  end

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

  defp migrate(_db, @schema_version), do: :ok
  defp migrate(_db, version), do: {:error, {:unknown_version, version}}

  defp open_and_prepare(path) do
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

  defp prepare_stmts(db) do
    specs = [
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

    Enum.reduce_while(specs, {:ok, %{}}, fn {key, sql}, {:ok, acc} ->
      case Sqlite3.prepare(db, sql) do
        {:ok, stmt} ->
          {:cont, {:ok, Map.put(acc, key, stmt)}}

        {:error, reason} ->
          Enum.each(Map.values(acc), &Sqlite3.release(db, &1))
          {:halt, {:error, reason}}
      end
    end)
  end

  # Serve reads on on-disk WAL stores directly in the caller so heavy queries
  # never queue behind writes; fall back to the GenServer for :memory: DBs or
  # if the readonly handle cannot be opened.
  defp read(store, read_fun, fallback_request) do
    case readonly_dir(store) do
      dir when is_binary(dir) ->
        case with_db(dir, &read_fun.(&1, dir)) do
          {:ok, result} -> result
          {:error, _reason} -> GenServer.call(store, fallback_request, :infinity)
        end

      nil ->
        GenServer.call(store, fallback_request, :infinity)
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

  # -- Write queries --

  defp do_create_session(db, id, cwd, model, parent, opts) do
    now = Keyword.get_lazy(opts, :now, &now_unix/0)
    created_at = Keyword.get(opts, :created_at, now)
    updated_at = Keyword.get(opts, :updated_at, now)
    parent_session_id = parent && parent.session_id
    parent_call_id = parent && parent.call_id

    sql = """
    INSERT INTO sessions (id, cwd, model, parent_session_id, parent_call_id, prompt, created_at, updated_at)
    VALUES (?1, ?2, ?3, ?4, ?5, NULL, ?6, ?7)
    """

    args = [id, cwd, model, parent_session_id, parent_call_id, created_at, updated_at]

    case run_sql(db, sql, args) do
      :ok ->
        :ok

      {:error, reason} ->
        if constraint_error?(reason),
          do: {:error, {:create_failed, :eexist}},
          else: {:error, {:create_failed, reason}}
    end
  end

  defp do_delete_session(db, id) do
    transaction(db, fn -> delete_session_row(db, id) end)
  end

  defp delete_session_row(db, id) do
    sql = """
    WITH RECURSIVE tree(id) AS (
      SELECT id FROM sessions WHERE id = ?1
      UNION
      SELECT s.id FROM sessions s JOIN tree t ON s.parent_session_id = t.id
    )
    DELETE FROM sessions WHERE id IN (SELECT id FROM tree)
    """

    with :ok <- run_sql(db, sql, [id]),
         {:ok, count} <- Sqlite3.changes(db) do
      if count > 0, do: :ok, else: {:error, :not_found}
    end
  end

  defp do_append_entry(db, stmts, session_id, type, payload, meta, opts) do
    ts = Keyword.get_lazy(opts, :timestamp, fn -> DateTime.to_iso8601(DateTime.utc_now()) end)
    now = Keyword.get_lazy(opts, :now, &now_unix/0)

    transaction(db, fn -> insert_entry(db, stmts, session_id, type, payload, meta, ts, now) end)
  end

  defp import_entries(db, stmts, id, now, entries) do
    Enum.reduce_while(entries, :ok, fn line, :ok ->
      with {:ok, %{"type" => type, "ts" => ts} = entry} when is_binary(type) and is_binary(ts) <-
             Helyx.JSON.decode(line),
           {:ok, _, _} <- DateTime.from_iso8601(ts),
           meta = entry_meta_update(type, entry),
           :ok <- insert_entry(db, stmts, id, type, line, meta, ts, now) do
        {:cont, :ok}
      else
        _ -> {:halt, {:error, :invalid_entry}}
      end
    end)
  end

  defp entry_meta_update("model_change", %{"model" => model}) when is_binary(model),
    do: {:model, model}

  defp entry_meta_update("message", %{"role" => "user", "content" => content})
       when is_list(content),
       do: {:prompt, extract_prompt(content)}

  defp entry_meta_update(_type, _payload), do: :touch

  defp insert_entry(db, stmts, session_id, type, payload, meta, ts, now) do
    case run_stmt(db, stmts.insert_entry, [session_id, type, ts, payload]) do
      :ok ->
        case Sqlite3.changes(db) do
          {:ok, 0} -> :ok
          {:ok, _} -> update_session_meta(db, stmts, session_id, meta, now)
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        if foreign_key_error?(reason), do: {:error, :not_found}, else: {:error, reason}
    end
  end

  defp update_session_meta(db, stmts, session_id, {:model, model}, now) do
    run_stmt(db, stmts.update_model, [model, now, session_id])
  end

  defp update_session_meta(db, stmts, session_id, {:prompt, prompt}, now) do
    run_stmt(db, stmts.update_prompt, [prompt, now, session_id])
  end

  defp update_session_meta(db, stmts, session_id, :touch, now) do
    run_stmt(db, stmts.update_touch, [now, session_id])
  end

  defp extract_prompt(content) do
    Enum.join(for(%{"type" => "text", "text" => t} when is_binary(t) <- content, do: t), " ")
  end

  # -- Read queries --

  defp do_find(db, id) do
    if Id.valid?(id) do
      sql = """
      SELECT id, cwd, model, parent_session_id, parent_call_id, prompt, created_at, updated_at
      FROM sessions
      WHERE id = ?1
      """

      case query_all(db, sql, [id]) do
        {:ok, [row]} -> {:ok, row_to_meta(row)}
        {:ok, []} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_id}
    end
  end

  defp do_pick(db, cwd, opts) do
    case Keyword.fetch(opts, :id) do
      {:ok, id} ->
        with {:ok, meta} <- do_find(db, id), do: match_cwd(meta.id, meta.cwd, cwd)

      :error ->
        pick_most_recent(db, cwd)
    end
  end

  defp match_cwd(id, found, cwd) when found == cwd and is_binary(found), do: {:ok, id, cwd}

  defp match_cwd(id, found, nil) when is_binary(found) do
    with {:ok, found} <- Input.cwd(found), do: {:ok, id, found}
  end

  defp match_cwd(_id, _found, _cwd), do: {:error, :not_found}

  defp pick_most_recent(db, cwd) do
    sql = """
    SELECT s.id, s.cwd
    FROM sessions s
    WHERE s.cwd = ?1
      AND s.parent_session_id IS NULL
      AND EXISTS (
        SELECT 1 FROM session_entries e
        WHERE e.session_id = s.id AND e.type = 'message'
      )
    ORDER BY s.updated_at DESC, s.created_at DESC, s.rowid DESC
    LIMIT 1
    """

    case query_all(db, sql, [cwd]) do
      {:ok, [[id, row_cwd]]} -> {:ok, id, row_cwd}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp do_list_saved(db, scope, limit, cursor) do
    {where, args} = build_saved_where(scope, cursor)

    sql = """
    SELECT s.id, s.cwd, s.model, s.updated_at, s.prompt
    FROM sessions s
    WHERE #{where}
    ORDER BY s.updated_at DESC, s.id DESC
    LIMIT ?
    """

    with {:ok, rows} <- query_all(db, sql, args ++ [limit + 1]) do
      summaries =
        Enum.map(rows, fn [id, cwd, model, updated_at, prompt] ->
          %Summary{
            id: id,
            cwd: cwd,
            model: model,
            mtime: max(updated_at, 0),
            prompt: prompt || ""
          }
        end)

      {page, rest} = Enum.split(summaries, limit)
      next = if rest != [], do: next_cursor(List.last(page))
      {:ok, page, next}
    end
  end

  defp build_saved_where(scope, cursor) do
    base = [
      "s.parent_session_id IS NULL",
      "EXISTS (SELECT 1 FROM session_entries e WHERE e.session_id = s.id AND e.type = 'message')"
    ]

    {clauses, args} =
      case scope do
        :all -> {base, []}
        cwd -> {base ++ ["s.cwd = ?"], [cwd]}
      end

    {clauses, args} =
      case cursor do
        nil ->
          {clauses, args}

        {mtime, _id} when mtime > 9_223_372_036_854_775_807 ->
          {clauses, args}

        {mtime, _id} when mtime < -9_223_372_036_854_775_808 ->
          {clauses ++ ["0 = 1"], args}

        {mtime, id} ->
          {clauses ++ ["(s.updated_at < ? OR (s.updated_at = ? AND s.id < ?))"],
           args ++ [mtime, mtime, id]}
      end

    {Enum.join(clauses, " AND "), args}
  end

  defp next_cursor(%Summary{mtime: mtime, id: id}), do: "#{mtime}:#{id}"

  defp do_list_sessions(db, opts) do
    {clauses, args} = build_sessions_where(opts)
    where = if clauses == [], do: "", else: "WHERE " <> Enum.join(clauses, " AND ")

    {limit_sql, args} =
      case Keyword.get(opts, :limit) do
        nil -> {"", args}
        n -> {" LIMIT ?", args ++ [n]}
      end

    sql = """
    SELECT id, cwd, model, parent_session_id, parent_call_id, prompt, created_at, updated_at
    FROM sessions
    #{where}
    ORDER BY updated_at DESC, id DESC#{limit_sql}
    """

    with {:ok, rows} <- query_all(db, sql, args) do
      {:ok, Enum.map(rows, &row_to_meta/1)}
    end
  end

  defp build_sessions_where(opts) do
    clauses = []
    args = []

    {clauses, args} =
      case Keyword.get(opts, :since) do
        nil -> {clauses, args}
        since -> {clauses ++ ["updated_at >= ?"], args ++ [since]}
      end

    case Keyword.get(opts, :include_children, true) do
      true -> {clauses, args}
      false -> {clauses ++ ["parent_session_id IS NULL"], args}
    end
  end

  defp do_list_entries(db, opts) do
    {clauses, args} =
      case Keyword.get(opts, :session_id) do
        nil -> {[], []}
        id -> {["session_id = ?"], [id]}
      end

    where = if clauses == [], do: "", else: "WHERE " <> Enum.join(clauses, " AND ")

    sql = """
    SELECT seq, session_id, type, timestamp, payload
    FROM session_entries
    #{where}
    ORDER BY seq ASC
    """

    with {:ok, rows} <- query_all(db, sql, args) do
      entries =
        Enum.map(rows, fn [seq, session_id, type, timestamp, payload] ->
          %{
            seq: seq,
            session_id: session_id,
            type: type,
            timestamp: timestamp,
            payload: decode_payload(payload)
          }
        end)

      {:ok, entries}
    end
  end

  defp decode_payload(payload) when is_binary(payload) do
    case Helyx.JSON.decode(payload) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  # Each word becomes an FTS5 string, so no input is parsed as query syntax.
  defp match_query(query) when is_binary(query) and byte_size(query) <= @max_query_bytes do
    case String.split(query) do
      [] -> {:error, :invalid_query}
      words -> {:ok, Enum.map_join(words, " ", &~s("#{String.replace(&1, ~s("), ~s(""))}"))}
    end
  end

  defp match_query(_query), do: {:error, :invalid_query}

  defp search_cwd(nil), do: {:ok, nil}
  defp search_cwd(cwd), do: Input.cwd(cwd)

  defp search_limit(limit) when is_integer(limit) and limit in 1..@max_search_limit,
    do: {:ok, limit}

  defp search_limit(_limit), do: {:error, :invalid_limit}

  defp do_search(_db, _match, _cwd, _limit, {:only, []}), do: {:ok, []}

  defp do_search(db, match, cwd, limit, scope) do
    {cwd_sql, args} = if cwd, do: {"AND s.cwd = ?2", [match, cwd]}, else: {"", [match]}

    {filter, args} = search_filter(scope, args)

    sql = """
    WITH matches AS MATERIALIZED (
      SELECT session_id, snippet(session_search, 0, '', '', '…', 16) AS snippet, rank
      FROM session_search
      WHERE session_search MATCH ?1 #{filter}
    ),
    hits AS (
      SELECT *, row_number() OVER (PARTITION BY session_id ORDER BY rank) AS n FROM matches
    )
    SELECT s.id, s.cwd, s.model, h.snippet, s.updated_at
    FROM hits h JOIN sessions s ON s.id = h.session_id
    WHERE h.n = 1 AND s.parent_session_id IS NULL #{cwd_sql}
    ORDER BY h.rank, s.updated_at DESC, s.id DESC
    LIMIT #{limit}
    """

    with {:ok, rows} <- query_all(db, sql, args) do
      {:ok,
       Enum.map(rows, fn [id, cwd, model, snippet, updated_at] ->
         %{
           session_id: id,
           cwd: cwd,
           model: model,
           snippet: snippet,
           updated_at: max(updated_at, 0)
         }
       end)}
    end
  end

  # Bind the entire id set as one parameter, independent of SQLite's variable limit.
  defp search_filter(:all, args), do: {"", args}
  defp search_filter({:except, []}, args), do: {"", args}

  defp search_filter({kind, ids}, args) when kind in [:only, :except] do
    operator = if kind == :only, do: "IN", else: "NOT IN"

    {"AND session_id #{operator} (SELECT value FROM json_each(?#{length(args) + 1}))",
     args ++ [JSON.encode!(ids)]}
  end

  # -- Session loading and folding --

  # Read metadata and entries in a single DEFERRED snapshot so a concurrent
  # delete_session/2 can never yield stale metadata paired with an empty transcript.
  defp do_load_session(db, store, dir, id, cwd) do
    with {:ok, {meta, checked_cwd, rows}} <-
           read_transaction(db, fn -> load_session_rows(db, id, cwd) end) do
      fold_rows(rows, meta, store, dir, checked_cwd)
    end
  end

  defp do_load_session_in_tx(db, store, dir, id, cwd) do
    with {:ok, {meta, checked_cwd, rows}} <- load_session_rows(db, id, cwd) do
      fold_rows(rows, meta, store, dir, checked_cwd)
    end
  end

  defp load_session_rows(db, id, cwd) do
    with {:ok, meta} <- do_find(db, id),
         {:ok, _id, checked_cwd} <- match_cwd(meta.id, meta.cwd, cwd),
         {:ok, rows} <-
           query_all(
             db,
             "SELECT type, payload FROM session_entries WHERE session_id = ?1 ORDER BY seq ASC",
             [id]
           ) do
      {:ok, {meta, checked_cwd, rows}}
    end
  end

  defp fold_rows(rows, meta, store, dir, cwd) do
    init = %{
      ids: %{},
      model: meta.model,
      messages: [],
      resume_ids: %{},
      summary: nil,
      compacted: nil,
      activated: [],
      count: 0,
      system_hash: :unset
    }

    case Enum.reduce_while(rows, {:ok, init}, &fold_row/2) do
      {:ok, acc} ->
        {:ok,
         %Resumed{
           handle: %__MODULE__{
             store: store,
             dir: dir,
             session_id: meta.id,
             system_hash: acc.system_hash
           },
           id: meta.id,
           cwd: cwd,
           model: acc.model,
           messages: Enum.reverse(acc.messages),
           parent: meta.parent,
           summary: acc.summary,
           compacted: acc.compacted,
           resume_ids: acc.resume_ids,
           activated: acc.activated
         }}

      {:error, _reason} = error ->
        error
    end
  rescue
    error -> {:error, {:invalid_entry, Exception.message(error)}}
  end

  defp fold_row([type, payload_json], {:ok, acc}) do
    with {:ok, %{} = entry} <- decode_entry_json(payload_json),
         {:ok, acc} <- fold_entry(type, entry, acc) do
      {:cont, {:ok, acc}}
    else
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp decode_entry_json(json) do
    case Helyx.JSON.decode(json) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, {:invalid_entry, "entry payload is not a JSON object"}}
    end
  end

  defp fold_entry("message", %{"id" => id} = entry, acc) do
    cond do
      is_map_key(acc.ids, id) ->
        {:error, {:invalid_entry, "a message repeats the id #{inspect(id)}"}}

      not Id.valid?(id) ->
        {:error, {:invalid_entry, "a message id is not valid: #{inspect(id)}"}}

      true ->
        message = Codec.decode(entry)
        count = if message.role == :assistant, do: acc.count + 1, else: acc.count
        ids = Map.put(acc.ids, id, message.role)
        {:ok, %{acc | messages: [message | acc.messages], count: count, ids: ids}}
    end
  end

  defp fold_entry("message", _entry, _acc),
    do: {:error, {:invalid_entry, "a message entry has no valid id"}}

  defp fold_entry("model_change", %{"model" => model}, acc) when is_binary(model),
    do: {:ok, %{acc | model: model}}

  defp fold_entry("model_change", _entry, _acc),
    do: {:error, {:invalid_entry, "a model change entry is not valid"}}

  defp fold_entry("tools_change", %{"activated" => names}, acc) when is_list(names) do
    if length(names) <= ToolRegistry.max_activated() and Enum.all?(names, &Helyx.Tool.name?/1) and
         length(Enum.uniq(names)) == length(names),
       do: {:ok, %{acc | activated: names}},
       else: {:error, {:invalid_entry, "a tools change entry is not valid"}}
  end

  defp fold_entry("tools_change", _entry, _acc),
    do: {:error, {:invalid_entry, "a tools change entry is not valid"}}

  defp fold_entry("resume_id", entry, acc),
    do: {:ok, %{acc | resume_ids: resume_id(entry, acc)}}

  defp fold_entry("compaction", %{"provider" => provider, "last_id" => _} = entry, acc)
       when is_binary(provider) do
    resume_ids = Transcript.compacted(acc.resume_ids, provider, acc.count)
    {:ok, %{acc | resume_ids: resume_ids, compacted: compacted(entry)}}
  end

  defp fold_entry("compaction", _entry, _acc),
    do: {:error, {:invalid_entry, "a compaction entry is not valid"}}

  defp fold_entry(
         "summary",
         %{
           "summary" => text,
           "first_kept_id" => id,
           "tokens_before" => n,
           "last_id" => _
         } = entry,
         acc
       )
       when is_binary(text) and text != "" and byte_size(text) <= @max_summary_bytes and
              is_binary(id) and
              :erlang.map_get(id, acc.ids) in [:user, :assistant] and wire_tokens?(n) do
    summary = %Helyx.Summary{text: text, first_kept_id: id, tokens_before: n}
    {:ok, %{acc | summary: summary, compacted: compacted(entry)}}
  end

  defp fold_entry("summary", _entry, _acc),
    do: {:error, {:invalid_entry, "a summary entry is not valid"}}

  defp fold_entry("system_prompt", %{"system" => nil}, acc),
    do: {:ok, %{acc | system_hash: nil}}

  defp fold_entry("system_prompt", %{"system" => text} = entry, acc) when is_binary(text) do
    hash =
      case entry["bytes"] do
        bytes when is_integer(bytes) and bytes > byte_size(text) -> :unset
        _ -> :crypto.hash(:sha256, text)
      end

    {:ok, %{acc | system_hash: hash}}
  end

  defp fold_entry("system_prompt", _entry, acc), do: {:ok, %{acc | system_hash: :unset}}

  defp fold_entry("hook", entry, acc) do
    if not HookEntry.valid?(entry),
      do: Logger.warning("a hook entry of the session store is not valid; it is skipped")

    {:ok, acc}
  end

  defp fold_entry(type, _entry, _acc),
    do: {:error, {:invalid_entry, "entry the writer never produces: #{inspect(type)}"}}

  defp resume_id(%{"provider" => provider} = entry, acc) when is_binary(provider) do
    if Message.resume_id?(entry["resume_id"]),
      do: Map.put(acc.resume_ids, provider, {entry["resume_id"], acc.count, nil}),
      else: Map.delete(acc.resume_ids, provider)
  end

  defp resume_id(_entry, _acc), do: %{}

  defp compacted(%{"last_id" => id} = entry) when is_binary(id),
    do: {id, if(wire_tokens?(entry["tokens_after"]), do: entry["tokens_after"])}

  defp compacted(_entry), do: nil

  # -- Row & Export helpers --

  defp row_to_meta([id, cwd, model, parent_sid, parent_cid, prompt, created_at, updated_at]) do
    %{
      id: id,
      cwd: cwd,
      model: model,
      parent: parse_parent(parent_sid, parent_cid),
      prompt: prompt || "",
      created_at: max(created_at, 0),
      updated_at: max(updated_at, 0)
    }
  end

  defp parse_parent(nil, _call_id), do: nil
  defp parse_parent(_session_id, nil), do: nil

  defp parse_parent(session_id, call_id) do
    case Input.parent(%{session_id: session_id, call_id: call_id}) do
      {:ok, checked} -> checked
      {:error, :invalid_parent} -> nil
    end
  end

  defp maybe_put_parent(header, nil), do: header

  defp maybe_put_parent(header, %{session_id: sid, call_id: cid}),
    do: Map.put(header, "parent", %{"session_id" => sid, "call_id" => cid})

  defp encode_jsonl_entry(%{payload: payload, timestamp: ts}) do
    payload |> Map.put("ts", ts) |> JSON.encode!()
  end

  defp format_markdown_message(%Message{role: :user} = m),
    do: ["\n## User\n\n", Message.text(m), "\n"]

  defp format_markdown_message(%Message{role: :assistant, content: content}) do
    parts =
      Enum.map(content, fn
        %Message.Text{text: text} ->
          text

        %Message.Thinking{thinking: thinking} ->
          "<details><summary>Thinking</summary>\n\n#{thinking}\n\n</details>"

        %Message.ToolCall{name: name, arguments: args} ->
          "**Tool call:** `#{name}`\n```json\n#{JSON.encode!(args)}\n```"
      end)

    ["\n## Assistant\n\n", Enum.intersperse(parts, "\n\n"), "\n"]
  end

  defp format_markdown_message(%Message{role: :tool_result} = m),
    do: ["\n## Tool Result (", m.tool_name || "tool", ")\n\n", Message.text(m), "\n"]

  defp cap_system(system) when is_nil(system) or byte_size(system) <= @max_system_bytes,
    do: system

  defp cap_system(system),
    do: system |> binary_part(0, @max_system_bytes) |> String.replace_invalid("")

  defp now_unix, do: max(System.os_time(:second), 0)

  # -- Low-level SQLite helpers --

  defp read_transaction(db, fun) do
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

  defp transaction(db, fun) do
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

  defp run_stmt(db, stmt, args) do
    with :ok <- Sqlite3.bind(stmt, args),
         {:ok, _rows} <- Sqlite3.fetch_all(db, stmt) do
      :ok
    end
  after
    _ = Sqlite3.reset(stmt)
  end

  defp run_sql(db, sql, args) do
    with {:ok, _rows} <- query_all(db, sql, args), do: :ok
  end

  defp query_all(db, sql, args) do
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

  defp constraint_error?(reason) when is_binary(reason),
    do:
      String.contains?(reason, "UNIQUE constraint failed") or
        String.contains?(reason, "PRIMARY KEY")

  defp constraint_error?(_reason), do: false

  defp foreign_key_error?(reason) when is_binary(reason),
    do: String.contains?(reason, "FOREIGN KEY constraint failed")

  defp foreign_key_error?(_reason), do: false
end
