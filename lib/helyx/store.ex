defmodule Helyx.Store do
  @moduledoc """
  Unified SQLite WAL store for Helyx sessions and transcript entries.

  When `Helyx.Core` starts with `:sessions_dir`, it supervises one `Helyx.Store`
  process that opens `<sessions_dir>/helyx.db` in WAL mode (`_helyx_meta`
  component `"core"`, version `4`).
  Offline readers can read the same database concurrently via `with_db/2`.

  `sessions.cwd` is nullable for sessions without a filesystem working
  directory. `sessions.tools` is a nullable JSON array of allowed tool names
  (nil when unrestricted); malformed `tools` data fails closed on load.
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias Helyx.DB
  alias Helyx.Message
  alias Helyx.Session.{Id, Input, Transcript}
  alias Helyx.Sessions.Summary
  alias Helyx.Store.{Codec, Fold, Sqlite}
  alias Helyx.Store.Suspension, as: StoreSuspension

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
          optional(:tools) => [String.t()] | nil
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
    @type execution_status :: :started | :completed | :error | :aborted | :unjoined

    @type tool_execution :: %{
            execution_id: String.t() | nil,
            turn_id: String.t(),
            call_id: String.t(),
            tool: String.t(),
            message_id: String.t() | nil,
            position: non_neg_integer() | nil,
            parent_execution_id: String.t() | nil,
            parent_call_id: String.t() | nil,
            status: execution_status()
          }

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
      :tools,
      resume_ids: %{},
      activated: [],
      activated_order: [],
      tool_executions: [],
      suspension: nil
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
            tools: [String.t()] | nil,
            resume_ids: %{String.t() => Transcript.label()},
            activated: [String.t()],
            activated_order: [String.t()],
            tool_executions: [tool_execution()],
            suspension: Helyx.Session.Suspension.t() | nil
          }
  end

  @doc "Starts a `Helyx.Store` process. Options: `:dir` (sessions folder) and optional `:name`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {gen_opts, store_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, store_opts, gen_opts)
  end

  @doc "The SQLite database path inside `sessions_dir`."
  @spec db_path(Path.t()) :: Path.t()
  def db_path(sessions_dir), do: DB.db_path(sessions_dir)

  @doc "The most bytes stored for one system prompt entry: #{@max_system_bytes}."
  @spec max_system_bytes() :: pos_integer()
  def max_system_bytes, do: @max_system_bytes

  @doc """
  Makes the sessions folder `dir`. A folder created by this call gets mode
  0700; an existing folder keeps its mode.
  """
  @spec mkdir(Path.t()) :: :ok | {:error, {:create_failed, File.posix()}}
  def mkdir(dir), do: DB.mkdir(dir)

  @doc """
  Opens `helyx.db` in `sessions_dir` in read-only mode, runs `fun.(db)`, and
  closes the connection. Returns `{:error, :not_found}` when no database exists.
  """
  @spec with_db(Path.t(), (Sqlite3.db() -> result)) ::
          {:ok, result} | {:error, :not_found | term()}
        when result: var
  def with_db(sessions_dir, fun) when is_binary(sessions_dir) and is_function(fun, 1),
    do: DB.with_readonly(sessions_dir, fun)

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

  @doc """
  Forks an existing session into `new_id` inside a single SQLite transaction,
  copying entries up to `:at` (a message id, or the latest entry when omitted).

  Provider-scoped harness state (`"resume_id"` and `"compaction"` entries) is
  stripped so the forked session starts fresh without reusing or mutating the
  source session's CLI harness state. Helyx `"summary"` entries within the
  copied prefix are preserved.

  Options:
    * `:at` – optional message id cut point (inclusive); `nil` forks at latest
    * `:cwd` – optional working directory override (`nil` clears it; omit to inherit)
    * `:model` – optional model ref override (omit to inherit model at cut point)
    * `:tools` – optional tool restriction list (narrows source restriction, never widens)
    * `:now`, `:timestamp` – optional timestamp overrides (tests)
  """
  @spec fork_session(GenServer.server(), String.t(), String.t(), keyword()) ::
          {:ok, Resumed.t()} | {:error, term()}
  def fork_session(store, source_id, new_id, opts \\ []) when is_list(opts) do
    GenServer.call(store, {:fork_session, store, source_id, new_id, opts}, :infinity)
  end

  @doc false
  @spec fork_session_checked(
          GenServer.server(),
          String.t(),
          String.t(),
          keyword(),
          (String.t() -> {:ok, term()} | {:error, term()})
        ) :: {:ok, Resumed.t(), term()} | {:error, term()}
  def fork_session_checked(store, source_id, new_id, opts, validate_model)
      when is_list(opts) and is_function(validate_model, 1) do
    GenServer.call(
      store,
      {:fork_session_checked, store, source_id, new_id, opts, validate_model},
      :infinity
    )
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
  Appends a durable tool execution entry recorded before an external side effect
  for tool calls that lack an already-persisted assistant message (such as
  harness `/mcp` requests, nested tool calls, or partial-message tool requests).
  """
  @spec append_tool_execution(t(), map()) :: {:ok, t()} | {:error, term()}
  def append_tool_execution(%__MODULE__{} = handle, entry) when is_map(entry),
    do: append_for(handle, "tool_execution", entry)

  @doc false
  @spec park_suspended_call(t(), Helyx.Session.Suspension.t(), Helyx.Session.Suspension.Item.t()) ::
          {:ok, t()} | {:error, term()}
  def park_suspended_call(%__MODULE__{} = handle, susp, item) do
    header = StoreSuspension.encode_header(susp)
    call = StoreSuspension.encode_call(item)

    with :ok <-
           GenServer.call(
             handle.store,
             {:suspension_park, handle.session_id, header, call},
             :infinity
           ),
         do: {:ok, handle}
  end

  @doc false
  @spec replace_suspended_call(t(), Helyx.Session.Suspension.Item.t()) ::
          {:ok, t()} | {:error, term()}
  def replace_suspended_call(%__MODULE__{} = handle, item) do
    call = StoreSuspension.encode_call(item)

    with :ok <-
           GenServer.call(handle.store, {:suspension_replace, handle.session_id, call}, :infinity),
         do: {:ok, handle}
  end

  @doc false
  @spec accept_suspended_call(t(), String.t(), Helyx.Session.Suspension.Item.delivery()) ::
          {:ok, t()} | {:error, term()}
  def accept_suspended_call(%__MODULE__{} = handle, call_id, delivery) do
    accepted_json = StoreSuspension.encode_delivery_json(delivery)

    with :ok <-
           GenServer.call(
             handle.store,
             {:suspension_accept, handle.session_id, call_id, accepted_json},
             :infinity
           ),
         do: {:ok, handle}
  end

  @doc false
  @spec update_suspended_modes(t(), map()) :: {:ok, t()} | {:error, term()}
  def update_suspended_modes(%__MODULE__{} = handle, modes) do
    modes_json = StoreSuspension.encode_modes_json(modes)

    with :ok <-
           GenServer.call(
             handle.store,
             {:suspension_modes, handle.session_id, modes_json},
             :infinity
           ),
         do: {:ok, handle}
  end

  @doc false
  @spec mark_suspended_executing(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def mark_suspended_executing(%__MODULE__{} = handle, call_id) do
    with :ok <-
           GenServer.call(
             handle.store,
             {:suspension_executing, handle.session_id, call_id},
             :infinity
           ),
         do: {:ok, handle}
  end

  @doc false
  @spec complete_suspended_calls(t(), [Message.t()], [String.t()], boolean(), boolean()) ::
          {:ok, t()} | {:error, term()}
  def complete_suspended_calls(
        %__MODULE__{} = handle,
        messages,
        call_ids,
        clear_suspension?,
        any_delivered?
      ) do
    payloads = StoreSuspension.encode_messages_json(messages)

    req =
      {:suspension_complete, handle.session_id, payloads, call_ids, clear_suspension?,
       any_delivered?}

    with :ok <- GenServer.call(handle.store, req, :infinity), do: {:ok, handle}
  end

  @doc false
  @spec clear_suspension(t()) :: {:ok, t()} | {:error, term()}
  def clear_suspension(%__MODULE__{} = handle) do
    with :ok <- GenServer.call(handle.store, {:suspension_clear, handle.session_id}, :infinity),
         do: {:ok, handle}
  end

  @doc """
  Loads a session and folds its ordered entries into a `%Helyx.Store.Resumed{}`
  struct. When `cwd` is not `:any`, verifies that the stored session matches `cwd`.
  """
  @spec load_session(GenServer.server(), String.t(), String.t() | nil | :any) ::
          {:ok, Resumed.t()} | {:error, term()}
  def load_session(store, id, cwd \\ :any) do
    DB.read_with_dir(store, &do_load_session(&1, store, &2, id, cwd))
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
    DB.read(store, &do_pick(&1, cwd, opts))
  end

  @doc "Looks up session metadata by id."
  @spec find(server_or_db(), String.t()) ::
          {:ok, session_meta()} | {:error, :not_found | :invalid_id | term()}
  def find(store_or_db, id), do: DB.read(store_or_db, &do_find(&1, id))

  @doc """
  Returns one keyset-paginated page of saved top-level sessions (those with at
  least one message), newest first by `(updated_at DESC, id DESC)`.
  """
  @spec list_saved(
          server_or_db(),
          Path.t() | :all,
          pos_integer(),
          {integer(), String.t()} | nil
        ) ::
          {:ok, [Summary.t()], String.t() | nil} | {:error, term()}
  def list_saved(store_or_db, scope, limit, cursor \\ nil) do
    DB.read(store_or_db, &do_list_saved(&1, scope, limit, cursor))
  end

  @doc "Lists decoded entries ordered by `seq ASC`, optionally filtered by `:session_id`."
  @spec list_entries(server_or_db(), keyword()) :: {:ok, [entry_row()]} | {:error, term()}
  def list_entries(store_or_db, opts \\ []),
    do: DB.read(store_or_db, &do_list_entries(&1, opts))

  @doc """
  Searches the text of the user and assistant messages of saved top-level
  sessions with SQLite FTS5. Each word of `query` must appear; the best match
  per session comes first. Options: `:cwd` (one folder), and `:limit` from 1
  to #{@max_search_limit} (default #{@default_search_limit}). A `nil` store,
  of a Core with no `:sessions_dir`, checks the arguments and finds nothing.

  Errors: `:invalid_query` (no word, or over #{@max_query_bytes} bytes),
  `:invalid_cwd`, and `:invalid_limit`.
  """
  @spec search(server_or_db() | nil, String.t(), keyword()) ::
          {:ok, [search_hit()]}
          | {:error, :invalid_query | :invalid_cwd | :invalid_limit | term()}
  def search(store, query, opts \\ []) do
    with {:ok, match} <- match_query(query),
         {:ok, cwd} <- search_cwd(Keyword.get(opts, :cwd)),
         {:ok, limit} <- search_limit(Keyword.get(opts, :limit, @default_search_limit)) do
      run_search(store, match, cwd, limit)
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

    with {:ok, path, dir} <- Sqlite.resolve_dir(opts),
         {:ok, db, stmts} <- Sqlite.open_and_prepare(path) do
      Process.put(:helyx_store_dir, dir)
      {:ok, %{db: db, dir: dir, path: path, stmts: stmts}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, %{db: db, stmts: stmts}), do: Sqlite.release_and_close(db, stmts)

  @impl true
  def handle_call({:create_session, store, id, cwd, model, parent, opts}, _from, state) do
    reply =
      with :ok <- do_create_session(state.db, id, cwd, model, parent, opts) do
        {:ok, %__MODULE__{store: store, dir: state.dir, session_id: id}}
      end

    {:reply, reply, state}
  end

  def handle_call({:fork_session, store, source_id, new_id, opts}, {caller_pid, _tag}, state) do
    reply =
      case do_fork_session(state, store, source_id, new_id, opts, nil, caller_pid) do
        {:ok, resumed, _validated} -> {:ok, resumed}
        {:error, _} = error -> error
      end

    {:reply, reply, state}
  end

  def handle_call(
        {:fork_session_checked, store, source_id, new_id, opts, validate_model},
        {caller_pid, _tag},
        state
      ) do
    reply = do_fork_session(state, store, source_id, new_id, opts, validate_model, caller_pid)
    {:reply, reply, state}
  end

  def handle_call({:append_entry, session_id, type, payload, meta, opts}, _from, state) do
    {:reply, do_append_entry(state.db, state.stmts, session_id, type, payload, meta, opts), state}
  end

  def handle_call({:suspension_park, session_id, susp, item}, _from, state),
    do: {:reply, StoreSuspension.park(state.db, session_id, susp, item), state}

  def handle_call({:suspension_replace, session_id, item}, _from, state),
    do: {:reply, StoreSuspension.replace_call(state.db, session_id, item), state}

  def handle_call({:suspension_accept, session_id, call_id, delivery}, _from, state),
    do: {:reply, StoreSuspension.accept_call(state.db, session_id, call_id, delivery), state}

  def handle_call({:suspension_modes, session_id, modes}, _from, state),
    do: {:reply, StoreSuspension.update_modes(state.db, session_id, modes), state}

  def handle_call({:suspension_executing, session_id, call_id}, _from, state),
    do: {:reply, StoreSuspension.mark_executing(state.db, session_id, call_id), state}

  def handle_call(
        {:suspension_complete, session_id, messages, call_ids, clear?, any_del?},
        _from,
        state
      ) do
    reply =
      StoreSuspension.complete_calls(
        state.db,
        state.stmts,
        session_id,
        messages,
        call_ids,
        clear?,
        any_del?
      )

    {:reply, reply, state}
  end

  def handle_call({:suspension_clear, session_id}, _from, state),
    do: {:reply, StoreSuspension.clear(state.db, session_id), state}

  def handle_call({:db_transaction, deadline, fun}, _from, state) do
    {:reply, DB.run_writer_transaction(state.db, deadline, fun), state}
  end

  def handle_call({:execute, sql, []}, _from, state),
    do: {:reply, DB.exec(state.db, sql), state}

  def handle_call({:execute, sql, args}, _from, state),
    do: {:reply, DB.run(state.db, sql, args), state}

  # -- Helpers --

  defp append_for(handle, type, payload, opts \\ []) do
    with :ok <- append_entry(handle.store, handle.session_id, type, payload, opts) do
      {:ok, handle}
    end
  end

  defp run_search(nil, _match, _cwd, _limit), do: {:ok, []}

  defp run_search(store_or_db, match, cwd, limit),
    do: DB.read(store_or_db, &do_search(&1, match, cwd, limit))

  # -- Write queries --

  defp do_create_session(db, id, cwd, model, parent, opts) do
    now = Keyword.get_lazy(opts, :now, &now_unix/0)
    created_at = Keyword.get(opts, :created_at, now)
    updated_at = Keyword.get(opts, :updated_at, now)
    {parent_kind, parent_session_id, parent_call_id, parent_at} = encode_parent(parent)
    tools = encode_tools(Keyword.get(opts, :tools))

    sql = """
    INSERT INTO sessions (
      id, cwd, model, initial_model,
      parent_kind, parent_session_id, parent_call_id, parent_at,
      prompt, created_at, updated_at, tools
    )
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, NULL, ?9, ?10, ?11)
    """

    args = [
      id,
      cwd,
      model,
      model,
      parent_kind,
      parent_session_id,
      parent_call_id,
      parent_at,
      created_at,
      updated_at,
      tools
    ]

    case DB.run(db, sql, args) do
      :ok ->
        :ok

      {:error, reason} ->
        if DB.constraint_error?(reason),
          do: {:error, {:create_failed, :eexist}},
          else: {:error, {:create_failed, reason}}
    end
  end

  defp encode_parent(nil), do: {nil, nil, nil, nil}

  defp encode_parent(%{kind: :fork, id: session_id, at: at}),
    do: {"fork", session_id, nil, at}

  defp encode_parent(%{session_id: session_id, call_id: call_id}),
    do: {"child", session_id, call_id, nil}

  @fork_dropped_types ["resume_id", "compaction"]

  defp do_fork_session(state, store, source_id, new_id, opts, validate_model, caller_pid) do
    at = Keyword.get(opts, :at)
    override_model = Keyword.get(opts, :model)
    deadline = Keyword.get(opts, :deadline, :infinity)
    requester_pid = Keyword.get(opts, :requester)

    with :ok <- check_callers_alive(caller_pid, requester_pid),
         :ok <- check_id(source_id),
         :ok <- check_id(new_id),
         :ok <- check_fork_at(at),
         {:ok, cwd_opt} <- Input.fork_cwd_option(opts),
         {:ok, req_tools} <- Input.tools_option(Keyword.get(opts, :tools)) do
      ctx = %{
        source_id: source_id,
        new_id: new_id,
        at: at,
        cwd_opt: cwd_opt,
        override_model: override_model,
        req_tools: req_tools,
        validate_model: validate_model,
        caller_pid: caller_pid,
        requester_pid: requester_pid,
        now: Keyword.get_lazy(opts, :now, &now_unix/0),
        ts: Keyword.get_lazy(opts, :timestamp, fn -> DateTime.to_iso8601(DateTime.utc_now()) end)
      }

      state.db
      |> DB.transaction(&fork_in_tx(&1, state.stmts, store, state.dir, ctx), deadline: deadline)
      |> unwrap_fork_tx()
    end
  end

  defp unwrap_fork_tx({:ok, {resumed, validated}}), do: {:ok, resumed, validated}
  defp unwrap_fork_tx(other), do: other

  defp fork_in_tx(conn, stmts, store, dir, ctx) do
    with {:ok, source, initial_model} <- do_find_with_initial(conn, ctx.source_id),
         {:ok, final_cwd} <- Input.resolve_fork_cwd(ctx.cwd_opt, source.cwd),
         {:ok, raw_entries} <- fetch_fork_entries(conn, ctx.source_id, ctx.at),
         {:ok, kept_raw, kept_decoded, prefix_model, prompt, last_msg_id} <-
           scan_fork_entries(raw_entries, initial_model),
         final_model = ctx.override_model || prefix_model,
         {:ok, validated} <- run_model_validator(ctx.validate_model, final_model),
         {entries, decoded_rows} =
           maybe_append_model_override(
             kept_raw,
             kept_decoded,
             prefix_model,
             ctx.override_model,
             ctx.ts
           ),
         effective_tools = Input.narrow_tools(source.tools, ctx.req_tools),
         fork_at = ctx.at || last_msg_id,
         fork_meta = %{
           id: ctx.new_id,
           cwd: final_cwd,
           model: final_model,
           parent: %{kind: :fork, id: ctx.source_id, at: fork_at},
           prompt: prompt || "",
           created_at: ctx.now,
           updated_at: ctx.now,
           tools: effective_tools
         },
         {:ok, %Resumed{} = resumed} <-
           Fold.rows(decoded_rows, fork_meta, store, dir, final_cwd),
         :ok <- check_callers_alive(ctx.caller_pid, ctx.requester_pid),
         :ok <- insert_fork_row(conn, fork_meta, initial_model, prompt),
         :ok <- insert_fork_entries(conn, stmts, ctx.new_id, entries),
         :ok <- check_callers_alive(ctx.caller_pid, ctx.requester_pid) do
      {:ok, {resumed, validated}}
    end
  end

  defp check_callers_alive(caller_pid, requester_pid) when is_pid(caller_pid) do
    if Process.alive?(caller_pid) and (is_nil(requester_pid) or Process.alive?(requester_pid)),
      do: :ok,
      else: {:error, :timeout}
  end

  defp check_id(id) do
    if Id.valid?(id), do: :ok, else: {:error, :invalid_id}
  end

  defp check_fork_at(nil), do: :ok

  defp check_fork_at(at) do
    if Id.valid?(at), do: :ok, else: {:error, :unknown_message}
  end

  defp fetch_fork_entries(conn, source_id, nil) do
    DB.all(
      conn,
      "SELECT type, timestamp, payload FROM session_entries WHERE session_id = ?1 ORDER BY seq ASC",
      [source_id]
    )
  end

  defp fetch_fork_entries(conn, source_id, at) do
    sql = """
    SELECT seq FROM session_entries
    WHERE session_id = ?1 AND type = 'message' AND json_extract(payload, '$.id') = ?2
    LIMIT 1
    """

    case DB.all(conn, sql, [source_id, at]) do
      {:ok, [[cut_seq]]} ->
        DB.all(
          conn,
          "SELECT type, timestamp, payload FROM session_entries " <>
            "WHERE session_id = ?1 AND seq <= ?2 ORDER BY seq ASC",
          [source_id, cut_seq]
        )

      {:ok, []} ->
        {:error, :unknown_message}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp scan_fork_entries(rows, initial_model) do
    init = {[], [], initial_model, nil, nil}

    case Enum.reduce_while(rows, {:ok, init}, &scan_fork_row/2) do
      {:ok, {kept_raw, kept_decoded, model, prompt, last_msg_id}} ->
        {:ok, Enum.reverse(kept_raw), Enum.reverse(kept_decoded), model, prompt, last_msg_id}

      {:error, _} = error ->
        error
    end
  end

  defp scan_fork_row([type, _ts, _payload], {:ok, acc}) when type in @fork_dropped_types,
    do: {:cont, {:ok, acc}}

  defp scan_fork_row(
         [type, _ts, payload] = row,
         {:ok, {kept_raw, kept_decoded, model, prompt, last_msg_id}}
       ) do
    case Helyx.JSON.decode(payload) do
      {:ok, %{} = map} ->
        {:cont,
         {:ok,
          {[row | kept_raw], [[type, map] | kept_decoded], fork_model(type, map, model),
           fork_prompt(type, map, prompt), fork_last_msg_id(type, map, last_msg_id)}}}

      _other ->
        {:halt, {:error, {:invalid_entry, "entry payload is not a JSON object"}}}
    end
  end

  defp fork_model("model_change", %{"model" => model}, _cur) when is_binary(model), do: model
  defp fork_model(_type, _map, cur), do: cur

  defp fork_prompt("message", %{"role" => "user", "content" => content}, nil)
       when is_list(content),
       do: extract_prompt(content)

  defp fork_prompt(_type, _map, prompt), do: prompt

  defp fork_last_msg_id("message", %{"id" => id}, _cur) when is_binary(id), do: id
  defp fork_last_msg_id(_type, _map, cur), do: cur

  defp run_model_validator(nil, _model), do: {:ok, nil}

  defp run_model_validator(fun, model) when is_function(fun, 1) do
    case fun.(model) do
      {:ok, value} -> {:ok, value}
      :ok -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  defp maybe_append_model_override(raw, decoded, _prefix_model, nil, _ts), do: {raw, decoded}
  defp maybe_append_model_override(raw, decoded, same, same, _ts), do: {raw, decoded}

  defp maybe_append_model_override(raw, decoded, _prefix_model, override_model, ts) do
    map = %{"type" => "model_change", "model" => override_model}
    {raw ++ [["model_change", ts, JSON.encode!(map)]], decoded ++ [["model_change", map]]}
  end

  defp insert_fork_row(conn, fork_meta, initial_model, prompt) do
    %{kind: :fork, id: source_id, at: fork_at} = fork_meta.parent

    sql = """
    INSERT INTO sessions (
      id, cwd, model, initial_model,
      parent_kind, parent_session_id, parent_call_id, parent_at,
      prompt, created_at, updated_at, tools
    )
    VALUES (?1, ?2, ?3, ?4, 'fork', ?5, NULL, ?6, ?7, ?8, ?9, ?10)
    """

    args = [
      fork_meta.id,
      fork_meta.cwd,
      fork_meta.model,
      initial_model,
      source_id,
      fork_at,
      prompt,
      fork_meta.created_at,
      fork_meta.updated_at,
      encode_tools(fork_meta.tools)
    ]

    case DB.run(conn, sql, args) do
      :ok ->
        :ok

      {:error, reason} ->
        if DB.constraint_error?(reason),
          do: {:error, {:create_failed, :eexist}},
          else: {:error, {:create_failed, reason}}
    end
  end

  defp insert_fork_entries(conn, stmts, new_id, entries) do
    Enum.reduce_while(entries, :ok, fn [type, ts, payload], :ok ->
      case Sqlite.run_stmt(conn, stmts.insert_entry, [new_id, type, ts, payload]) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp do_append_entry(db, stmts, session_id, type, payload, meta, opts) do
    ts = Keyword.get_lazy(opts, :timestamp, fn -> DateTime.to_iso8601(DateTime.utc_now()) end)
    now = Keyword.get_lazy(opts, :now, &now_unix/0)

    DB.transaction(db, fn conn ->
      insert_entry(conn, stmts, session_id, type, payload, meta, ts, now)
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
        if DB.foreign_key_error?(reason), do: {:error, :not_found}, else: {:error, reason}
    end
  end

  defp update_session_meta(db, stmts, session_id, {:model, model}, now),
    do: Sqlite.run_stmt(db, stmts.update_model, [model, now, session_id])

  defp update_session_meta(db, stmts, session_id, {:prompt, prompt}, now),
    do: Sqlite.run_stmt(db, stmts.update_prompt, [prompt, now, session_id])

  defp update_session_meta(db, stmts, session_id, :touch, now),
    do: Sqlite.run_stmt(db, stmts.update_touch, [now, session_id])

  defp extract_prompt(content) do
    text =
      Enum.join(for(%{"type" => "text", "text" => t} when is_binary(t) <- content, do: t), " ")

    if text != "", do: text, else: fallback_prompt(content)
  end

  defp fallback_prompt([%{"type" => "image", "alt" => alt} | _])
       when is_binary(alt) and alt != "",
       do: alt

  defp fallback_prompt([%{"type" => "image", "content_type" => ct} | _]) when is_binary(ct),
    do: "[image #{ct}]"

  defp fallback_prompt([%{"type" => "file_ref", "name" => name} | _])
       when is_binary(name) and name != "",
       do: "[file #{name}]"

  defp fallback_prompt([%{"type" => "file_ref", "id" => id} | _]) when is_binary(id),
    do: "[file #{id}]"

  defp fallback_prompt([%{"type" => "data", "content_type" => ct} | _]) when is_binary(ct),
    do: "[data #{ct}]"

  defp fallback_prompt(_content), do: ""

  # -- Read queries --

  defp do_find(db, id) do
    with {:ok, meta, _initial_model} <- do_find_with_initial(db, id), do: {:ok, meta}
  end

  defp do_find_with_initial(db, id) do
    if Id.valid?(id) do
      sql = """
      SELECT id, cwd, model, initial_model,
             parent_kind, parent_session_id, parent_call_id, parent_at,
             prompt, created_at, updated_at, tools
      FROM sessions
      WHERE id = ?1
      """

      case DB.all(db, sql, [id]) do
        {:ok, [row]} -> row_to_meta_with_initial(row)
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

  defp pick_most_recent(db, scope) do
    {cwd_sql, args} = if scope == :any, do: {"", []}, else: {"s.cwd IS ?1 AND ", [scope]}

    sql = """
    SELECT s.id, s.cwd
    FROM sessions s
    WHERE #{cwd_sql}(s.parent_session_id IS NULL OR s.parent_kind = 'fork')
      AND EXISTS (
        SELECT 1 FROM session_entries e
        WHERE e.session_id = s.id AND e.type = 'message'
      )
    ORDER BY s.updated_at DESC, s.id DESC
    LIMIT 1
    """

    case DB.all(db, sql, args) do
      {:ok, [[id, row_cwd]]} -> {:ok, id, row_cwd}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @max_saved_prompt_bytes 1_024

  defp do_list_saved(db, scope, limit, cursor) do
    {where, args} = build_saved_where(scope, cursor)

    sql = """
    SELECT s.id, s.cwd, s.model, s.updated_at,
           CASE WHEN s.prompt IS NULL OR s.prompt = '' THEN '' ELSE substr(CAST(s.prompt AS BLOB), 1, #{@max_saved_prompt_bytes}) END
    FROM sessions s
    WHERE #{where}
    ORDER BY s.updated_at DESC, s.id DESC
    LIMIT ?
    """

    with {:ok, rows} <- DB.all(db, sql, args ++ [limit + 1]) do
      summaries =
        Enum.map(rows, fn [id, cwd, model, updated_at, prompt] ->
          %Summary{
            id: id,
            cwd: cwd,
            model: model,
            mtime: max(updated_at, 0),
            prompt: cut_prompt(prompt || "")
          }
        end)

      {page, rest} = Enum.split(summaries, limit)
      next = if rest != [], do: next_cursor(List.last(page))
      {:ok, page, next}
    end
  end

  defp cut_prompt(text) do
    head = binary_part(text, 0, min(byte_size(text), @max_saved_prompt_bytes))
    trims = for n <- 1..3, byte_size(head) > n, do: binary_part(head, 0, byte_size(head) - n)
    Enum.find([head | trims], "", &String.valid?/1)
  end

  defp build_saved_where(scope, cursor) do
    base = [
      "(s.parent_session_id IS NULL OR s.parent_kind = 'fork')",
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

    with {:ok, rows} <- DB.all(db, sql, args) do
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

  defp do_search(db, match, cwd, limit) do
    {cwd_sql, args} = if cwd, do: {"AND s.cwd = ?2", [match, cwd]}, else: {"", [match]}

    sql = """
    WITH matches AS MATERIALIZED (
      SELECT session_id, snippet(session_search, 0, '', '', '…', 16) AS snippet, rank
      FROM session_search
      WHERE session_search MATCH ?1
    ),
    hits AS (
      SELECT *, row_number() OVER (PARTITION BY session_id ORDER BY rank) AS n FROM matches
    )
    SELECT s.id, s.cwd, s.model, h.snippet, s.updated_at
    FROM hits h JOIN sessions s ON s.id = h.session_id
    WHERE h.n = 1 AND (s.parent_session_id IS NULL OR s.parent_kind = 'fork') #{cwd_sql}
    ORDER BY h.rank, s.updated_at DESC, s.id DESC
    LIMIT #{limit}
    """

    with {:ok, rows} <- DB.all(db, sql, args) do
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

  # Read metadata, entries, and active suspension in a single DEFERRED snapshot so
  # concurrent writes never yield mismatched state.
  defp do_load_session(db, store, dir, id, cwd) do
    with {:ok, {meta, checked_cwd, rows, susp_data}} <-
           DB.read_transaction(db, &load_session_rows(&1, id, cwd)),
         {:ok, %Resumed{} = resumed} <- Fold.rows(rows, meta, store, dir, checked_cwd),
         {:ok, suspension} <- StoreSuspension.decode(susp_data, resumed.messages) do
      {:ok, %{resumed | suspension: suspension}}
    end
  end

  defp load_session_rows(db, id, cwd) do
    with {:ok, meta} <- do_find(db, id),
         {:ok, _id, checked_cwd} <- match_cwd(meta.id, meta.cwd, cwd),
         {:ok, rows} <-
           DB.all(
             db,
             "SELECT type, payload FROM session_entries WHERE session_id = ?1 ORDER BY seq ASC",
             [id]
           ),
         {:ok, susp_data} <- StoreSuspension.load_rows(db, id) do
      {:ok, {meta, checked_cwd, rows, susp_data}}
    end
  end

  defp row_to_meta_with_initial([
         id,
         cwd,
         model,
         initial_model,
         parent_kind,
         parent_sid,
         parent_cid,
         parent_at,
         prompt,
         created_at,
         updated_at,
         tools
       ]) do
    case decode_tools(tools) do
      {:ok, decoded} ->
        meta = %{
          id: id,
          cwd: cwd,
          model: model,
          parent: parse_parent(parent_kind, parent_sid, parent_cid, parent_at),
          prompt: prompt || "",
          created_at: max(created_at, 0),
          updated_at: max(updated_at, 0),
          tools: decoded
        }

        {:ok, meta, initial_model || model}

      :error ->
        {:error, {:invalid_entry, "session tools are not valid"}}
    end
  end

  defp encode_tools(nil), do: nil
  defp encode_tools(list) when is_list(list), do: JSON.encode!(list)

  defp decode_tools(nil), do: {:ok, nil}

  defp decode_tools(json) when is_binary(json) do
    case Helyx.JSON.decode(json) do
      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &(is_binary(&1) and String.valid?(&1))), do: {:ok, list}, else: :error

      _other ->
        :error
    end
  end

  defp decode_tools(_other), do: :error

  defp parse_parent("fork", session_id, _call_id, at) when is_binary(session_id) do
    if Id.valid?(session_id) and (is_nil(at) or Id.valid?(at)),
      do: %{kind: :fork, id: session_id, at: at},
      else: nil
  end

  defp parse_parent(kind, session_id, call_id, _at)
       when kind in ["child", nil] and is_binary(session_id) and is_binary(call_id) do
    case Input.parent(%{session_id: session_id, call_id: call_id}) do
      {:ok, checked} -> checked
      {:error, :invalid_parent} -> nil
    end
  end

  defp parse_parent(_kind, _session_id, _call_id, _at), do: nil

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
