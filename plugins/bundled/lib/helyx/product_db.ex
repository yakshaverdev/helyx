defmodule Helyx.ProductDB do
  @moduledoc """
  Safe read/write data manipulation over a product's SQLite database (`app.db`),
  backed by `Helyx.DB.Server` (or a custom store adapter via `:product_db`
  plugin config).

  - **Reads (`schema/2`, `query/4`):** run concurrently on `:readonly` WAL
    connections guarded by `Exqlite.Sqlite3.set_authorizer/2` (blocking `ATTACH`,
    `VACUUM INTO`, `PRAGMA`, and writes), `Sqlite3.cancel/1` deadline watchdogs,
    and streaming row/byte limits.
  - **Trusted Elixir writes (`transaction/3`):** serialize through
    `Helyx.DB.Server` and notify open screens via `Helyx.Changes.touch(core, "app.data")`.
  - **Agent writes (`write/4`):** serialize with `Helyx.DB.Server`, take a
    bounded pre-write `VACUUM INTO` snapshot, enforce configurable DDL policy
    (`:views_and_indexes` default, `:none`, or `:all`) plus authorizer isolation,
    and touch `"app.data"` on commit.

  ### Configuration (`plugin_config: %{product_db: ...}`)

  - `:db` — `Helyx.DB.Server` name or pid (recommended; serialized with Elixir writes)
  - `:data_dir` or `:path` — SQLite location fallback used during `:safe` mode
    when `:db` is stopped (defaults to `<sessions_dir>/app.db`)
  - `:ddl` — `:views_and_indexes` (default), `:all`, or `:none`
  - `:store` — `{module, target}` custom store adapter implementing `schema/2`,
    `query/4`, and `write/4`
  - `:resolver` — `fn ctx -> {:ok, target} | {:ok, {mod, target}} | {:error, term()} end`
    for per-session routing (e.g. multi-tenant SQLite files or external databases)
  """

  alias Exqlite.Sqlite3
  alias Helyx.Changes
  alias Helyx.DB
  alias Helyx.DB.Server, as: DBServer
  alias Helyx.PluginConfig
  alias Helyx.ProductDB.SQL

  @change_topic "app.data"
  @busy_ms 5_000
  @reserved_basename "helyx.db"
  @schema_sql "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"

  @type ddl_policy :: :none | :views_and_indexes | :all
  @type query_result :: %{columns: [String.t()], rows: [[term()]], truncated: boolean()}
  @type write_result :: %{rows_affected: non_neg_integer(), snapshot: Path.t() | nil}

  @doc "Change topic touched on `Helyx.Changes` after committed product data writes."
  @spec change_topic() :: String.t()
  def change_topic, do: @change_topic

  @doc "Returns the SQLite database path resolved for `core` (or `{:error, reason}`)."
  @spec db_path(Helyx.Core.name() | map()) :: {:ok, Path.t()} | {:error, term()}
  def db_path(core_or_ctx) do
    case resolve_target(core_or_ctx) do
      {:ok, {:sqlite_server, server, _core}} -> DBServer.path(server)
      {:ok, {:sqlite_path, path, _core}} -> {:ok, path}
      {:ok, {:adapter, _mod, _target, _core}} -> {:error, :custom_store}
      {:error, _} = err -> err
    end
  end

  @doc "Lists existing pre-write snapshots for `core_or_ctx`, newest first."
  @spec snapshots(Helyx.Core.name() | map() | Path.t()) :: [Path.t()]
  def snapshots(path) when is_binary(path), do: DBServer.list_snapshots(path)

  def snapshots(core_or_ctx) do
    case db_path(core_or_ctx) do
      {:ok, path} -> DBServer.list_snapshots(path)
      {:error, _} -> []
    end
  end

  @doc "Returns `sqlite_schema` rows for the product database."
  @spec schema(Helyx.Core.name() | map() | GenServer.server() | Path.t(), keyword()) ::
          {:ok, query_result()} | {:error, term()}
  def schema(target, opts \\ []) do
    case resolve_target(target) do
      {:ok, {:adapter, mod, store_target, _core}} ->
        mod.schema(store_target, opts)

      {:ok, {:sqlite_server, server, _core}} ->
        with {:ok, path} <- DBServer.path(server) do
          query_sqlite_path(path, @schema_sql, [], opts, true)
        end

      {:ok, {:sqlite_path, path, _core}} ->
        query_sqlite_path(path, @schema_sql, [], opts, true)

      {:error, _} = err ->
        err
    end
  end

  @doc "Runs a read-only parameterized SQL query under authorizer, timeout, and row/byte caps."
  @spec query(
          Helyx.Core.name() | map() | GenServer.server() | Path.t(),
          String.t(),
          [term()],
          keyword()
        ) ::
          {:ok, query_result()} | {:error, term()}
  def query(target, sql, params \\ [], opts \\ []) do
    with {:ok, clean_sql} <- SQL.single_statement(sql),
         {:ok, clean_params} <- SQL.validate_params(params),
         {:ok, resolved} <- resolve_target(target) do
      dispatch_query(resolved, clean_sql, clean_params, opts)
    end
  end

  defp dispatch_query({:adapter, mod, store_target, _core}, sql, params, opts),
    do: mod.query(store_target, sql, params, opts)

  defp dispatch_query({:sqlite_server, server, _core}, sql, params, opts) do
    with {:ok, path} <- DBServer.path(server) do
      query_sqlite_path(path, sql, params, opts, false)
    end
  end

  defp dispatch_query({:sqlite_path, path, _core}, sql, params, opts),
    do: query_sqlite_path(path, sql, params, opts, false)

  @doc """
  Runs a trusted Elixir transaction on the product's `Helyx.DB.Server` and
  notifies subscribers on `#{inspect(@change_topic)}` when it commits.
  """
  @spec transaction(
          Helyx.Core.name() | map() | GenServer.server(),
          (Sqlite3.db() -> result),
          keyword()
        ) :: result | {:error, term()}
        when result: var
  def transaction(target, fun, opts \\ []) when is_function(fun, 1) do
    case resolve_target(target) do
      {:ok, {:sqlite_server, server, core}} ->
        result = DB.transaction(server, fun, opts)
        maybe_touch_tx(core, result)
        result

      {:ok, {:sqlite_path, path, core}} ->
        result = run_direct_tx(path, fun, opts)
        maybe_touch_tx(core, result)
        result

      {:ok, {:adapter, _mod, _target, _core}} ->
        {:error, :custom_store}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Runs a single snapshotted SQL write or DDL statement under the configured DDL
  policy and authorizer, notifying subscribers on `#{inspect(@change_topic)}` on commit.
  """
  @spec write(
          Helyx.Core.name() | map() | GenServer.server() | Path.t(),
          String.t(),
          [term()],
          keyword()
        ) ::
          {:ok, write_result()} | {:error, term()}
  def write(target, sql, params \\ [], opts \\ []) do
    with {:ok, clean_sql} <- SQL.single_statement(sql),
         {:ok, clean_params} <- SQL.validate_params(params),
         {:ok, resolved} <- resolve_target(target) do
      dispatch_write(resolved, clean_sql, clean_params, opts)
    end
  end

  defp dispatch_write({:adapter, mod, store_target, core}, sql, params, opts) do
    with {:ok, _} = ok <- mod.write(store_target, sql, params, opts) do
      touch_changes(core)
      ok
    end
  end

  defp dispatch_write({:sqlite_server, server, core}, sql, params, opts),
    do: write_via_server(server, core, sql, params, resolve_ddl(core, opts), opts)

  defp dispatch_write({:sqlite_path, path, core}, sql, params, opts),
    do: write_via_path(path, core, sql, params, resolve_ddl(core, opts), opts)

  @doc false
  def tool_context do
    Helyx.Tool.context()
  rescue
    ArgumentError -> %{core: PluginConfig.current_core()}
  end

  # -- Target resolution --

  defp resolve_target(path) when is_binary(path) do
    expanded = Path.expand(path)

    if reserved_db_path?(expanded) do
      {:error, :reserved_database_name}
    else
      {:ok, {:sqlite_path, expanded, nil}}
    end
  end

  defp resolve_target(pid) when is_pid(pid) do
    case DBServer.path(pid) do
      {:ok, _} -> {:ok, {:sqlite_server, pid, nil}}
      {:error, _} -> {:error, :db_not_running}
    end
  end

  defp resolve_target(%{core: core} = ctx) do
    resolve_for_core(core, ctx)
  end

  defp resolve_target(target) when is_atom(target) and not is_nil(target) do
    case DBServer.path(target) do
      {:ok, _} -> {:ok, {:sqlite_server, target, nil}}
      {:error, _} -> resolve_for_core(target, %{core: target})
    end
  end

  defp resolve_target(nil), do: resolve_for_core(nil, %{core: nil})
  defp resolve_target(_other), do: {:error, :invalid_target}

  defp resolve_for_core(core, ctx) do
    cfg = product_db_config(core)

    cond do
      is_function(cfg[:resolver], 1) ->
        resolve_custom(cfg[:resolver].(ctx), core)

      match?({mod, _} when is_atom(mod), cfg[:store]) ->
        {mod, store_target} = cfg[:store]
        {:ok, {:adapter, mod, store_target, core}}

      cfg[:db] != nil ->
        resolve_configured_db(cfg[:db], cfg, core)

      true ->
        resolve_fallback_path(cfg, core)
    end
  end

  defp resolve_custom({:ok, {mod, store_target}}, core) when is_atom(mod),
    do: {:ok, {:adapter, mod, store_target, core}}

  defp resolve_custom({:ok, path}, core) when is_binary(path) do
    expanded = Path.expand(path)

    if reserved_db_path?(expanded),
      do: {:error, :reserved_database_name},
      else: {:ok, {:sqlite_path, expanded, core}}
  end

  defp resolve_custom({:ok, server}, core) when is_pid(server) or is_atom(server) do
    case DBServer.path(server) do
      {:ok, _} -> {:ok, {:sqlite_server, server, core}}
      {:error, _} -> {:error, :db_not_running}
    end
  end

  defp resolve_custom({:error, _} = err, _core), do: err
  defp resolve_custom(_other, _core), do: {:error, :invalid_resolver_result}

  defp resolve_configured_db(server, cfg, core) do
    case DBServer.path(server) do
      {:ok, _} ->
        {:ok, {:sqlite_server, server, core}}

      # In :safe mode, `ProductSupervisor` stops `children/1` (including `Helyx.DB.Server`).
      # Fall back to the on-disk `app.db` so bare `data_query`/`data_write` can inspect and repair it.
      {:error, :not_found} ->
        resolve_fallback_path(cfg, core)
    end
  end

  defp resolve_fallback_path(cfg, core) do
    path = pick_fallback_path(cfg, core)

    cond do
      is_nil(path) -> {:error, :no_product_db}
      reserved_db_path?(path) -> {:error, :reserved_database_name}
      true -> {:ok, {:sqlite_path, path, core}}
    end
  end

  defp pick_fallback_path(cfg, core) do
    non_empty_expanded(cfg[:path]) ||
      app_db_in(cfg[:data_dir]) ||
      app_db_in(safe_sessions_dir(core))
  end

  defp non_empty_expanded(path) when is_binary(path) and path != "", do: Path.expand(path)
  defp non_empty_expanded(_), do: nil

  defp app_db_in(dir) when is_binary(dir) and dir != "", do: Path.join(Path.expand(dir), "app.db")
  defp app_db_in(_), do: nil

  defp product_db_config(core) do
    case PluginConfig.get(core, :product_db, []) do
      cfg when is_list(cfg) -> cfg
      cfg when is_map(cfg) -> Enum.to_list(cfg)
      _ -> []
    end
  end

  defp resolve_ddl(core, opts) do
    case Keyword.fetch(opts, :ddl) do
      {:ok, policy} -> policy
      :error -> Keyword.get(product_db_config(core), :ddl, :views_and_indexes)
    end
  end

  defp safe_sessions_dir(core) when is_atom(core) and not is_nil(core) do
    Helyx.Core.config(core, :sessions_dir)
  catch
    :exit, _ -> nil
  end

  defp safe_sessions_dir(_core), do: nil

  defp reserved_db_path?(path), do: String.downcase(Path.basename(path)) == @reserved_basename

  # -- Read path --

  defp query_sqlite_path(path, sql, params, opts, schema_query?) do
    with {:ok, limits} <- SQL.query_limits(opts) do
      case File.lstat(path) do
        {:error, :enoent} ->
          empty_result(schema_query?)

        {:ok, %File.Stat{type: :regular, links: 1}} ->
          run_readonly_query(path, sql, params, limits)

        {:ok, %File.Stat{type: :regular, links: links}} when links > 1 ->
          {:error, :hardlinked_database}

        {:ok, _other} ->
          {:error, :not_regular}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp empty_result(true),
    do: {:ok, %{columns: ["type", "name", "tbl_name", "sql"], rows: [], truncated: false}}

  defp empty_result(false),
    do: {:ok, %{columns: [], rows: [], truncated: false}}

  defp run_readonly_query(path, sql, params, limits) do
    with {:ok, conn} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with :ok <- Sqlite3.set_busy_timeout(conn, @busy_ms),
             :ok <- Sqlite3.set_authorizer(conn, SQL.read_deny_actions()) do
          SQL.with_cancel_watchdog(conn, limits.timeout_ms, fn ->
            execute_readonly_stmt(conn, sql, params, limits)
          end)
        end
      after
        _ = Sqlite3.close(conn)
      end
    end
  end

  defp execute_readonly_stmt(conn, sql, params, limits) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} ->
        try do
          with :ok <- Sqlite3.bind(stmt, params) do
            SQL.stream_rows(conn, stmt, limits.max_rows, limits.max_bytes)
          end
        after
          _ = Sqlite3.release(conn, stmt)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # -- Write path --

  defp write_via_server(server, core, sql, params, ddl, opts) do
    with {:ok, deny_actions} <- SQL.write_deny_actions(ddl),
         timeout_ms when is_integer(timeout_ms) and timeout_ms >= 1 <-
           Keyword.get(opts, :timeout_ms, SQL.default_write_timeout_ms()) do
      result =
        DBServer.exec_serialized(
          server,
          fn conn, path ->
            run_guarded_write(conn, path, sql, params, deny_actions, timeout_ms, opts)
          end,
          timeout: :infinity
        )

      with {:ok, _} <- result, do: touch_changes(core)
      result
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_options}
    end
  end

  defp write_via_path(path, core, sql, params, ddl, opts) do
    with {:ok, deny_actions} <- SQL.write_deny_actions(ddl),
         timeout_ms when is_integer(timeout_ms) and timeout_ms >= 1 <-
           Keyword.get(opts, :timeout_ms, SQL.default_write_timeout_ms()) do
      result =
        with_path_lock(path, fn ->
          open_and_write_path(path, sql, params, deny_actions, timeout_ms, opts)
        end)

      with {:ok, _} <- result, do: touch_changes(core)
      result
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_options}
    end
  end

  defp open_and_write_path(path, sql, params, deny_actions, timeout_ms, opts) do
    with_direct_write_conn(path, fn conn ->
      run_guarded_write(conn, path, sql, params, deny_actions, timeout_ms, opts)
    end)
  end

  defp with_direct_write_conn(path, fun) do
    with :ok <- DB.mkdir(Path.dirname(path)),
         :ok <- DBServer.check_unlinked(path),
         {:ok, readonly?} <- DB.prepare_private_file(path),
         {:ok, conn} <- open_writable_conn(path, readonly?) do
      try do
        fun.(conn)
      after
        _ = Sqlite3.set_authorizer(conn, [])
        _ = Sqlite3.close(conn)
      end
    end
  end

  defp open_writable_conn(path, readonly?) do
    with {:ok, conn} <- Sqlite3.open(path) do
      prepare_writable_conn(conn, path, readonly?)
    end
  end

  defp prepare_writable_conn(conn, path, readonly?) do
    with :ok <- configure_writable_pragmas(conn),
         {:ok, restored?} <- DB.restrict_db_files(path),
         {:ok, conn} <- maybe_reopen_writable(conn, path, readonly? or restored?) do
      finish_writable_conn(conn, path)
    else
      {:error, reason} ->
        _ = Sqlite3.close(conn)
        {:error, reason}
    end
  end

  defp configure_writable_pragmas(conn) do
    with :ok <- Sqlite3.set_busy_timeout(conn, @busy_ms) do
      Sqlite3.execute(conn, "PRAGMA foreign_keys = ON;")
    end
  end

  defp maybe_reopen_writable(conn, _path, false), do: {:ok, conn}

  defp maybe_reopen_writable(conn, path, true) do
    _ = Sqlite3.close(conn)

    with {:ok, fresh} <- Sqlite3.open(path) do
      case configure_writable_pragmas(fresh) do
        :ok ->
          {:ok, fresh}

        {:error, reason} ->
          _ = Sqlite3.close(fresh)
          {:error, reason}
      end
    end
  end

  defp finish_writable_conn(conn, path) do
    with :ok <- DB.set_wal(conn),
         :ok <- Sqlite3.execute(conn, "PRAGMA synchronous = NORMAL;"),
         {:ok, _} <- DB.restrict_db_files(path) do
      {:ok, conn}
    else
      {:error, reason} ->
        _ = Sqlite3.close(conn)
        {:error, reason}
    end
  end

  defp run_guarded_write(conn, path, sql, params, deny_actions, timeout_ms, opts) do
    with {:ok, snapshot} <- maybe_snapshot_before_write(conn, path, opts) do
      finish_guarded_write(
        execute_guarded_tx(conn, sql, params, deny_actions, timeout_ms),
        path,
        snapshot,
        opts
      )
    end
  end

  defp finish_guarded_write({:ok, rows_affected}, path, snapshot, opts) do
    if is_binary(snapshot) do
      DBServer.prune_snapshots(path, Keyword.get(opts, :max_snapshots, 20))
    end

    {:ok, %{rows_affected: rows_affected, snapshot: snapshot}}
  end

  defp finish_guarded_write({:error, reason}, _path, snapshot, _opts) do
    # Discard unused snapshot on failure so retries cannot evict good snapshots.
    if is_binary(snapshot), do: _ = File.rm(snapshot)
    {:error, reason}
  end

  defp maybe_snapshot_before_write(conn, path, opts) do
    case DB.one(conn, "SELECT count(*) FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%'", []) do
      {:ok, [count]} when is_integer(count) and count > 0 ->
        DBServer.create_snapshot(conn, path, Keyword.put(opts, :prune, false))

      {:ok, _} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp execute_guarded_tx(conn, sql, params, deny_actions, timeout_ms) do
    with :ok <- Sqlite3.execute(conn, "BEGIN IMMEDIATE") do
      conn
      |> run_authorized_write(sql, params, deny_actions, timeout_ms)
      |> finalize_guarded_tx(conn)
    end
  end

  defp run_authorized_write(conn, sql, params, deny_actions, timeout_ms) do
    with :ok <- Sqlite3.set_authorizer(conn, deny_actions) do
      SQL.with_cancel_watchdog(conn, timeout_ms, fn ->
        execute_write_stmt(conn, sql, params)
      end)
    end
  after
    _ = Sqlite3.set_authorizer(conn, [])
  end

  defp finalize_guarded_tx({:ok, rows_affected}, conn) do
    case Sqlite3.execute(conn, "COMMIT") do
      :ok ->
        {:ok, rows_affected}

      {:error, reason} ->
        _ = Sqlite3.execute(conn, "ROLLBACK")
        {:error, reason}
    end
  end

  defp finalize_guarded_tx({:error, reason}, conn) do
    _ = Sqlite3.execute(conn, "ROLLBACK")
    {:error, reason}
  end

  defp execute_write_stmt(conn, sql, params) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} ->
        try do
          with :ok <- Sqlite3.bind(stmt, params),
               :ok <- drain_statement(conn, stmt) do
            Sqlite3.changes(conn)
          end
        after
          _ = Sqlite3.release(conn, stmt)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drain_statement(conn, stmt) do
    case Sqlite3.step(conn, stmt) do
      :done -> :ok
      {:row, _} -> drain_statement(conn, stmt)
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_direct_tx(path, fun, opts) do
    deadline = Keyword.get(opts, :deadline, :infinity)

    with_path_lock(path, fn ->
      with_direct_write_conn(path, fn conn ->
        DB.transaction(conn, fun, deadline: deadline)
      end)
    end)
  end

  defp with_path_lock(path, fun) do
    :global.trans({__MODULE__, path}, fun, [node()])
  end

  defp maybe_touch_tx(core, :ok), do: touch_changes(core)
  defp maybe_touch_tx(core, {:ok, _}), do: touch_changes(core)
  defp maybe_touch_tx(_core, _other), do: :ok

  defp touch_changes(core) when is_atom(core) and not is_nil(core) do
    _ = Changes.touch(core, @change_topic)
    :ok
  end

  defp touch_changes(_core), do: :ok
end
