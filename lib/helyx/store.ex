defmodule Helyx.Store do
  @moduledoc """
  Unified SQLite WAL store for Helyx sessions and transcript entries.

  When `Helyx.Core` starts with `:sessions_dir`, it supervises one `Helyx.Store`
  process that opens `<sessions_dir>/helyx.db` in WAL mode. Offline readers
  can read the same database concurrently via `with_db/2`.

  Schema version 4 adds a nullable `limits` JSON column on `sessions` storing
  non-secret execution limits (`tools`, `permission_mode`, `interaction_mode`,
  `max_output_tokens`, `providers`). Migrated pre-v4 rows have `limits = NULL`
  (no stored restriction); callers such as Hub or transports narrow them on
  resume. Malformed `limits` data fails closed on load.

  Schema version 5 makes `sessions.cwd` nullable so sessions without a
  filesystem working directory store `NULL` instead of a dummy folder path.
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias Helyx.Message
  alias Helyx.Session.{Id, Input, Limits, Transcript}
  alias Helyx.Sessions.Summary
  alias Helyx.Store.{Codec, Fold, Sqlite}

  @default_search_limit 20
  @max_search_limit 100
  @max_query_bytes 1_000
  @max_system_bytes 262_144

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
          :id => String.t(),
          :cwd => String.t() | nil,
          :model => String.t(),
          :parent => Helyx.Sessions.Live.parent(),
          :prompt => String.t(),
          :created_at => non_neg_integer(),
          :updated_at => non_neg_integer(),
          optional(:limits) => Limits.t()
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
          cwd: String.t() | nil,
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
      limits: %Limits{},
      resume_ids: %{},
      activated: []
    ]

    @type t :: %__MODULE__{
            handle: Helyx.Store.t(),
            id: String.t(),
            cwd: String.t() | nil,
            model: String.t(),
            messages: [Message.t()],
            parent: Helyx.Sessions.Live.parent(),
            summary: Helyx.Summary.t() | nil,
            compacted: Helyx.Session.Totals.compaction() | nil,
            limits: Limits.t(),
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
  def db_path(sessions_dir), do: Sqlite.db_path(sessions_dir)

  @doc "The most bytes stored for one system prompt entry: #{@max_system_bytes}."
  @spec max_system_bytes() :: pos_integer()
  def max_system_bytes, do: @max_system_bytes

  @doc """
  Makes the sessions folder `dir`. A folder created by this call gets mode
  0700; an existing folder keeps its mode.
  """
  @spec mkdir(Path.t()) :: :ok | {:error, {:create_failed, File.posix()}}
  def mkdir(dir), do: Sqlite.mkdir(dir)

  @doc """
  Opens `helyx.db` in `sessions_dir` in read-only mode, runs `fun.(db)`, and
  closes the connection. Returns `{:error, :not_found}` when no database exists.
  """
  @spec with_db(Path.t(), (Sqlite3.db() -> result)) ::
          {:ok, result} | {:error, :not_found | term()}
        when result: var
  def with_db(sessions_dir, fun) when is_binary(sessions_dir) and is_function(fun, 1),
    do: Sqlite.with_db(sessions_dir, fun)

  @doc "Opens `helyx.db` in `sessions_dir` in read-only mode."
  @spec open_readonly(Path.t()) :: {:ok, Sqlite3.db()} | {:error, :not_found | term()}
  def open_readonly(sessions_dir) when is_binary(sessions_dir),
    do: Sqlite.open_readonly(sessions_dir)

  @doc """
  Creates a new session row atomically. Returns `{:error, {:create_failed, :eexist}}`
  if a session with `id` already exists.
  """
  @spec create_session(
          GenServer.server(),
          String.t(),
          String.t() | nil,
          String.t(),
          Helyx.Sessions.Live.parent(),
          keyword()
        ) :: {:ok, t()} | {:error, {:create_failed, term()}}
  def create_session(store, id, cwd, model, parent \\ nil, opts \\ []) do
    GenServer.call(store, {:create_session, store, id, cwd, model, parent, opts}, :infinity)
  end

  @doc false
  @spec update_limits(GenServer.server(), String.t(), Limits.t()) :: :ok | {:error, term()}
  def update_limits(store, id, %Limits{} = limits) when is_binary(id) do
    GenServer.call(store, {:update_limits, id, limits}, :infinity)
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
    if Id.valid?(id),
      do: GenServer.call(store, {:delete_session, id}, :infinity),
      else: {:error, :invalid_id}
  end

  @doc "Appends one completed message to the session."
  @spec append_message(t(), Message.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def append_message(%__MODULE__{} = handle, %Message{} = message, opts \\ []),
    do: append_for(handle, "message", Codec.encode(message), opts)

  @doc "Appends a model change entry and updates the session's current model."
  @spec append_model_change(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def append_model_change(%__MODULE__{} = handle, model) when is_binary(model),
    do: append_for(handle, "model_change", %{"type" => "model_change", "model" => model})

  @doc "Appends a tools change entry recording the activated tool names."
  @spec append_tools_change(t(), [String.t()]) :: {:ok, t()} | {:error, term()}
  def append_tools_change(%__MODULE__{} = handle, names) when is_list(names),
    do: append_for(handle, "tools_change", %{"type" => "tools_change", "activated" => names})

  @doc "Appends a provider resume id entry."
  @spec append_resume_id(t(), String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def append_resume_id(%__MODULE__{} = handle, provider_id, id)
      when is_binary(provider_id) and is_binary(id) do
    payload = %{"type" => "resume_id", "provider" => provider_id, "resume_id" => id}
    append_for(handle, "resume_id", payload)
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

    append_for(handle, "compaction", payload)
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

    append_for(handle, "summary", payload)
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
  def append_hook(%__MODULE__{} = handle, entry) when is_map(entry),
    do: append_for(handle, "hook", entry)

  @doc """
  Loads a session and folds its ordered entries into a `%Helyx.Store.Resumed{}`
  struct. When `cwd` is not `:any`, verifies that the stored session matches `cwd`.
  """
  @spec load_session(GenServer.server(), String.t(), String.t() | nil | :any) ::
          {:ok, Resumed.t()} | {:error, term()}
  def load_session(store, id, cwd \\ :any) do
    read(store, &do_load_session(&1, store, &2, id, cwd), {:load_session, store, id, cwd})
  end

  @doc """
  Picks the session to resume: either by `:id` (checking `cwd` unless `:any`) or
  the most recent top-level session matching `cwd` (including `nil`) that has at
  least one message.
  """
  @spec pick(GenServer.server(), String.t() | nil | :any, keyword()) ::
          {:ok, String.t(), String.t() | nil}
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

  @doc "Imports one version 1 session file without replacing an existing session."
  def import_jsonl(store, path) do
    id = Path.basename(path, ".jsonl")

    with true <- Id.valid?(id) or {:error, :invalid_id},
         {:ok, %File.Stat{type: :regular, mtime: mtime}} <- File.lstat(path, time: :posix),
         {:ok, bytes} <- File.read(path),
         [first | entries] <- String.split(bytes, "\n", trim: true),
         {:ok, %{"type" => "session", "version" => 1, "cwd" => cwd, "model" => model} = header} <-
           Limits.decode_unique_json(first),
         {:ok, cwd} <- Input.optional_cwd(cwd),
         true <- is_binary(model) or {:error, :invalid_model},
         {:ok, _} <- Helyx.ModelRef.parse(model),
         {:ok, parent} <- Input.header_parent(header["parent"]),
         {:ok, limits} <- decode_header_limits(header) do
      GenServer.call(store, {:import, id, cwd, model, parent, limits, mtime, entries}, :infinity)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_header}
    end
  end

  defp decode_header_limits(%{"limits" => nil}), do: {:error, :invalid_limits}
  defp decode_header_limits(%{"limits" => limits}), do: Limits.decode(limits)
  defp decode_header_limits(_header), do: {:ok, %Limits{}}

  @doc "Exports a session as JSONL (header line followed by entry lines)."
  @spec export_jsonl(GenServer.server(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def export_jsonl(store, session_id) do
    with {:ok, meta} <- find(store, session_id),
         {:ok, entries} <- list_entries(store, session_id: session_id) do
      {:ok, Fold.export_jsonl(meta, entries)}
    end
  end

  @doc "Exports a session transcript as Markdown."
  @spec export_markdown(GenServer.server(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def export_markdown(store, session_id) do
    with {:ok, resumed} <- load_session(store, session_id) do
      {:ok, Fold.export_markdown(resumed)}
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

    with {:ok, path, dir} <- Sqlite.resolve_path(opts),
         {:ok, db, stmts} <- Sqlite.open_and_prepare(path) do
      if is_binary(dir), do: Process.put(:helyx_store_dir, dir)
      {:ok, %{db: db, dir: dir, path: path, stmts: stmts}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, %{db: db, stmts: stmts}), do: Sqlite.release_and_close(db, stmts)

  @impl true
  def handle_call({:import, id, cwd, model, parent, limits, mtime, entries}, _from, state) do
    result =
      Sqlite.transaction(state.db, fn ->
        with :ok <-
               do_create_session(state.db, id, cwd, model, parent, now: mtime, limits: limits),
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

  def handle_call({:update_limits, id, limits}, _from, state) do
    encoded = Limits.encode(limits)
    sql = "UPDATE sessions SET limits = ?1 WHERE id = ?2"
    {:reply, Sqlite.run_sql(state.db, sql, [encoded, id]), state}
  end

  def handle_call({:append_entry, session_id, type, payload, meta, opts}, _from, state) do
    {:reply, do_append_entry(state.db, state.stmts, session_id, type, payload, meta, opts), state}
  end

  def handle_call({:delete_session, id}, _from, state),
    do: {:reply, do_delete_session(state.db, id), state}

  def handle_call({:load_session, store, id, cwd}, _from, state),
    do: {:reply, do_load_session(state.db, store, state.dir, id, cwd), state}

  def handle_call({:pick, cwd, opts}, _from, state),
    do: {:reply, do_pick(state.db, cwd, opts), state}

  def handle_call({:find, id}, _from, state),
    do: {:reply, do_find(state.db, id), state}

  def handle_call({:list_saved, scope, limit, cursor}, _from, state),
    do: {:reply, do_list_saved(state.db, scope, limit, cursor), state}

  def handle_call({:list_sessions, opts}, _from, state),
    do: {:reply, do_list_sessions(state.db, opts), state}

  def handle_call({:list_entries, opts}, _from, state),
    do: {:reply, do_list_entries(state.db, opts), state}

  def handle_call({:search, match, cwd, limit, scope}, _from, state),
    do: {:reply, do_search(state.db, match, cwd, limit, scope), state}

  def handle_call({:execute, sql, []}, _from, state),
    do: {:reply, Sqlite3.execute(state.db, sql), state}

  def handle_call({:execute, sql, args}, _from, state),
    do: {:reply, Sqlite.run_sql(state.db, sql, args), state}

  # -- Helpers --

  defp append_for(handle, type, payload, opts \\ []) do
    with :ok <- append_entry(handle.store, handle.session_id, type, payload, opts) do
      {:ok, handle}
    end
  end

  # Serve reads on on-disk WAL stores directly in the caller so heavy queries
  # never queue behind writes; fall back to the GenServer for :memory: DBs or
  # if the readonly handle cannot be opened.
  defp read(store, read_fun, fallback_request) do
    case readonly_dir(store) do
      dir when is_binary(dir) ->
        case Sqlite.with_db(dir, &read_fun.(&1, dir)) do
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

  # -- Write queries --

  defp do_create_session(db, id, cwd, model, parent, opts) do
    now = Keyword.get_lazy(opts, :now, &now_unix/0)
    created_at = Keyword.get(opts, :created_at, now)
    updated_at = Keyword.get(opts, :updated_at, now)
    parent_session_id = parent && parent.session_id
    parent_call_id = parent && parent.call_id
    limits = Limits.encode(Keyword.get(opts, :limits))

    sql = """
    INSERT INTO sessions (id, cwd, model, parent_session_id, parent_call_id, prompt, created_at, updated_at, limits)
    VALUES (?1, ?2, ?3, ?4, ?5, NULL, ?6, ?7, ?8)
    """

    args = [id, cwd, model, parent_session_id, parent_call_id, created_at, updated_at, limits]

    case Sqlite.run_sql(db, sql, args) do
      :ok ->
        :ok

      {:error, reason} ->
        if Sqlite.constraint_error?(reason),
          do: {:error, {:create_failed, :eexist}},
          else: {:error, {:create_failed, reason}}
    end
  end

  defp do_delete_session(db, id) do
    Sqlite.transaction(db, fn -> delete_session_row(db, id) end)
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

    with :ok <- Sqlite.run_sql(db, sql, [id]),
         {:ok, count} <- Sqlite3.changes(db) do
      if count > 0, do: :ok, else: {:error, :not_found}
    end
  end

  defp do_append_entry(db, stmts, session_id, type, payload, meta, opts) do
    ts = Keyword.get_lazy(opts, :timestamp, fn -> DateTime.to_iso8601(DateTime.utc_now()) end)
    now = Keyword.get_lazy(opts, :now, &now_unix/0)

    Sqlite.transaction(db, fn ->
      insert_entry(db, stmts, session_id, type, payload, meta, ts, now)
    end)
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
    case Sqlite.run_stmt(db, stmts.insert_entry, [session_id, type, ts, payload]) do
      :ok ->
        case Sqlite3.changes(db) do
          {:ok, 0} -> :ok
          {:ok, _} -> update_session_meta(db, stmts, session_id, meta, now)
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        if Sqlite.foreign_key_error?(reason), do: {:error, :not_found}, else: {:error, reason}
    end
  end

  defp update_session_meta(db, stmts, session_id, {:model, model}, now),
    do: Sqlite.run_stmt(db, stmts.update_model, [model, now, session_id])

  defp update_session_meta(db, stmts, session_id, {:prompt, prompt}, now),
    do: Sqlite.run_stmt(db, stmts.update_prompt, [prompt, now, session_id])

  defp update_session_meta(db, stmts, session_id, :touch, now),
    do: Sqlite.run_stmt(db, stmts.update_touch, [now, session_id])

  defp extract_prompt(content) do
    Enum.join(for(%{"type" => "text", "text" => t} when is_binary(t) <- content, do: t), " ")
  end

  # -- Read queries --

  defp do_find(db, id) do
    if Id.valid?(id) do
      sql = """
      SELECT id, cwd, model, parent_session_id, parent_call_id, prompt, created_at, updated_at, limits
      FROM sessions
      WHERE id = ?1
      """

      case Sqlite.query_all(db, sql, [id]) do
        {:ok, [row]} -> row_to_meta(row)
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

  defp match_cwd(id, found, :any) do
    with {:ok, found} <- Input.optional_cwd(found), do: {:ok, id, found}
  end

  defp match_cwd(id, found, cwd) when found == cwd do
    with {:ok, found} <- Input.optional_cwd(found), do: {:ok, id, found}
  end

  defp match_cwd(_id, _found, _cwd), do: {:error, :not_found}

  defp pick_most_recent(db, :any) do
    sql = """
    SELECT s.id, s.cwd
    FROM sessions s
    WHERE s.parent_session_id IS NULL
      AND EXISTS (
        SELECT 1 FROM session_entries e
        WHERE e.session_id = s.id AND e.type = 'message'
      )
    ORDER BY s.updated_at DESC, s.created_at DESC, s.rowid DESC
    LIMIT 1
    """

    case Sqlite.query_all(db, sql, []) do
      {:ok, [[id, row_cwd]]} -> {:ok, id, row_cwd}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pick_most_recent(db, nil) do
    sql = """
    SELECT s.id, s.cwd
    FROM sessions s
    WHERE s.cwd IS NULL
      AND s.parent_session_id IS NULL
      AND EXISTS (
        SELECT 1 FROM session_entries e
        WHERE e.session_id = s.id AND e.type = 'message'
      )
    ORDER BY s.updated_at DESC, s.created_at DESC, s.rowid DESC
    LIMIT 1
    """

    case Sqlite.query_all(db, sql, []) do
      {:ok, [[id, row_cwd]]} -> {:ok, id, row_cwd}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pick_most_recent(db, cwd) when is_binary(cwd) do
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

    case Sqlite.query_all(db, sql, [cwd]) do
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

    with {:ok, rows} <- Sqlite.query_all(db, sql, args ++ [limit + 1]) do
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

    with {:ok, rows} <- Sqlite.query_all(db, sql, args) do
      {:ok, Enum.map(rows, &base_meta/1)}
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

    with {:ok, rows} <- Sqlite.query_all(db, sql, args) do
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

    with {:ok, rows} <- Sqlite.query_all(db, sql, args) do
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

  # Read metadata and entries in a single DEFERRED snapshot so a concurrent
  # delete_session/2 can never yield stale metadata paired with an empty transcript.
  defp do_load_session(db, store, dir, id, cwd) do
    with {:ok, {meta, checked_cwd, rows}} <-
           Sqlite.read_transaction(db, fn -> load_session_rows(db, id, cwd) end) do
      Fold.rows(rows, meta, store, dir, checked_cwd)
    end
  end

  defp do_load_session_in_tx(db, store, dir, id, cwd) do
    with {:ok, {meta, checked_cwd, rows}} <- load_session_rows(db, id, cwd) do
      Fold.rows(rows, meta, store, dir, checked_cwd)
    end
  end

  defp load_session_rows(db, id, cwd) do
    with {:ok, meta} <- do_find(db, id),
         {:ok, _id, checked_cwd} <- match_cwd(meta.id, meta.cwd, cwd),
         {:ok, rows} <-
           Sqlite.query_all(
             db,
             "SELECT type, payload FROM session_entries WHERE session_id = ?1 ORDER BY seq ASC",
             [id]
           ) do
      {:ok, {meta, checked_cwd, rows}}
    end
  end

  defp row_to_meta([
         id,
         cwd,
         model,
         parent_sid,
         parent_cid,
         prompt,
         created_at,
         updated_at,
         limits
       ]) do
    case Limits.decode(limits) do
      {:ok, decoded} ->
        {:ok,
         Map.put(
           base_meta([id, cwd, model, parent_sid, parent_cid, prompt, created_at, updated_at]),
           :limits,
           decoded
         )}

      {:error, :invalid_limits} ->
        {:error, {:invalid_entry, "session limits are not valid"}}
    end
  end

  defp base_meta([id, cwd, model, parent_sid, parent_cid, prompt, created_at, updated_at]) do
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

  defp decode_payload(payload) when is_binary(payload) do
    case Helyx.JSON.decode(payload) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp cap_system(system) when is_nil(system) or byte_size(system) <= @max_system_bytes,
    do: system

  defp cap_system(system),
    do: system |> binary_part(0, @max_system_bytes) |> String.replace_invalid("")

  defp now_unix, do: max(System.os_time(:second), 0)
end
