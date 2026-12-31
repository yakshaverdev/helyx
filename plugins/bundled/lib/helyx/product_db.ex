defmodule Helyx.ProductDB do
  @moduledoc """
  Safe read/write data manipulation over a product's SQLite database (`app.db`),
  backed by `Helyx.DB.Server` (or a custom store adapter via `:product_db`
  plugin config).

  - **Reads (`schema/2`, `query/4`):** run concurrently on `:readonly` WAL
    connections guarded by `Exqlite.Sqlite3.set_authorizer/2` (blocking `ATTACH`,
    `VACUUM INTO`, `PRAGMA`, and writes), repeating `Sqlite3.cancel/1` deadline
    watchdogs, and streaming row/byte limits.
  - **Trusted Elixir writes (`transaction/3`):** serialize through
    `Helyx.DB.Server` and notify open screens via `Helyx.Changes.touch(core, "app.data")`.
  - **Agent writes (`write/4`):** serialize with `Helyx.DB.Server`, reject
    read-only statements, take a bounded pre-write `VACUUM INTO` snapshot,
    enforce configurable DDL policy (`:views_and_indexes` default, `:none`, or
    `:all` for table/view/index DDL — triggers, temp objects, and virtual tables
    stay denied on shared connections), and touch `"app.data"` on commit.

  Virtual tables whose queries require write or pragma authorizer actions (such
  as FTS5 and R-Tree) are not supported through `data_query`/`data_write`; expose
  dedicated Elixir operations using `Helyx.DB` instead.

  ### Configuration (`plugin_config: %{product_db: ...}`)

  - `:db` — `Helyx.DB.Server` name, pid, or `{:global, _}` / `{:via, _, _}` ref
  - `:data_dir` or `:path` — SQLite location fallback used during `:safe` mode
    when `:db` is stopped (defaults to `<sessions_dir>/app.db`)
  - `:ddl` — `:views_and_indexes` (default), `:all`, or `:none`
  - `:store` — `{module, target}` custom store adapter implementing `schema/2`,
    `query/4`, and `write/4`
  - `:resolver` — `fn ctx -> {:ok, target} | {:ok, {mod, target}} | {:error, term()} end`
    for per-session routing (`Helyx.Tool.DataQuery`/`DataWrite` pass the active
    tool call context including `:core` and `:session_id`; `Helyx.ProductDB.Extension`
    passes `%{core: core}`)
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
  @schema_sql "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE substr(name, 1, 7) != 'sqlite_' ORDER BY type, name"

  @type ddl_policy :: :none | :views_and_indexes | :all
  @type query_result :: %{columns: [String.t()], rows: [[term()]], truncated: boolean()}
  @type write_result :: %{rows_affected: non_neg_integer(), snapshot: Path.t() | nil}

  @doc "Change topic touched on `Helyx.Changes` after committed product data writes."
  @spec change_topic() :: String.t()
  def change_topic, do: @change_topic

  @doc "Returns the SQLite database path resolved for `core_or_target` (or `{:error, reason}`)."
  @spec db_path(Helyx.Core.name() | map() | GenServer.server() | Path.t()) ::
          {:ok, Path.t()} | {:error, term()}
  def db_path(core_or_target) do
    case resolve_target(core_or_target) do
      {:ok, {:sqlite_server, server, _core}} -> DBServer.path(server)
      {:ok, {:sqlite_path, path, _core}} -> {:ok, path}
      {:ok, {:adapter, _mod, _target, _core}} -> {:error, :custom_store}
      {:error, _} = err -> err
    end
  end

  @doc "Lists existing pre-write snapshots for `core_or_target`, newest first."
  @spec snapshots(Helyx.Core.name() | map() | GenServer.server() | Path.t()) :: [Path.t()]
  def snapshots(path) when is_binary(path), do: DBServer.list_snapshots(path)

  def snapshots(core_or_target) do
    case db_path(core_or_target) do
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
        ) :: {:ok, query_result()} | {:error, term()}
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
        result = run_server_tx(server, fun, opts)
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

  defp run_server_tx(server, fun, opts) do
    deadline = Keyword.get(opts, :deadline, :infinity)
    call_timeout = call_timeout_for(deadline)

    DBServer.exec_serialized(
      server,
      fn conn, path ->
        with_path_lock(path, deadline, fn -> DB.transaction(conn, fun, deadline: deadline) end)
      end,
      timeout: call_timeout
    )
  end

  defp call_timeout_for(:infinity), do: :infinity

  defp call_timeout_for(deadline) when is_integer(deadline),
    do: max(deadline - System.monotonic_time(:millisecond) + 100, 100)

  @doc """
  Runs a single snapshotted SQL write or DDL statement under the configured DDL
  policy and authorizer, notifying subscribers on `#{inspect(@change_topic)}` on commit.
  """
  @spec write(
          Helyx.Core.name() | map() | GenServer.server() | Path.t(),
          String.t(),
          [term()],
          keyword()
        ) :: {:ok, write_result()} | {:error, term()}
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

  defp resolve_target(target) do
    if server_ref?(target) do
      case DBServer.path(target) do
        {:ok, _} -> {:ok, {:sqlite_server, target, nil}}
        {:error, _} -> {:error, :db_not_running}
      end
    else
      {:error, :invalid_target}
    end
  end

  defp server_ref?(pid) when is_pid(pid), do: true
  defp server_ref?({:global, _}), do: true
  defp server_ref?({:via, mod, _}) when is_atom(mod), do: true
  defp server_ref?(_other), do: false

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

  defp resolve_custom({:ok, {mod, store_target}}, core)
       when is_atom(mod) and mod not in [:global, :via],
       do: {:ok, {:adapter, mod, store_target, core}}

  defp resolve_custom({:ok, path}, core) when is_binary(path) do
    expanded = Path.expand(path)

    if reserved_db_path?(expanded),
      do: {:error, :reserved_database_name},
      else: {:ok, {:sqlite_path, expanded, core}}
  end

  defp resolve_custom({:ok, server}, core) do
    if is_atom(server) or server_ref?(server) do
      case DBServer.path(server) do
        {:ok, _} -> {:ok, {:sqlite_server, server, core}}
        {:error, _} -> {:error, :db_not_running}
      end
    else
      {:error, :invalid_resolver_result}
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
    requester = self()
    deadline = System.monotonic_time(:millisecond) + limits.timeout_ms

    with {:ok, conn} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with :ok <- Sqlite3.set_busy_timeout(conn, @busy_ms),
             :ok <- Sqlite3.set_authorizer(conn, SQL.read_deny_actions()) do
          SQL.with_cancel_watchdog(conn, requester, deadline, fn ->
            execute_readonly_stmt(conn, sql, params, limits, deadline)
          end)
        end
      after
        _ = Sqlite3.close(conn)
      end
    end
  end

  defp execute_readonly_stmt(conn, sql, params, limits, deadline) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} ->
        try do
          with :ok <- SQL.safe_bind(stmt, params) do
            SQL.stream_rows(conn, stmt, limits.max_rows, limits.max_bytes, deadline)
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
    with {:ok, req} <- build_write_req(core, sql, params, ddl, opts) do
      DBServer.exec_serialized(
        server,
        &exec_locked_server_write(&1, &2, req),
        timeout: call_timeout_for(req.deadline)
      )
    end
  end

  defp exec_locked_server_write(conn, path, req) do
    with_path_lock(path, req.deadline, fn -> run_guarded_write(conn, path, req) end)
  end

  defp write_via_path(path, core, sql, params, ddl, opts) do
    with {:ok, req} <- build_write_req(core, sql, params, ddl, opts) do
      with_path_lock(path, req.deadline, fn -> execute_direct_write(path, req) end)
    end
  end

  defp execute_direct_write(path, req) do
    with_direct_write_conn(path, fn conn -> run_guarded_write(conn, path, req) end)
  end

  defp build_write_req(core, sql, params, ddl, opts) do
    with {:ok, deny_actions} <- SQL.write_deny_actions(ddl),
         timeout_ms when is_integer(timeout_ms) and timeout_ms >= 1 <-
           Keyword.get(opts, :timeout_ms, SQL.default_write_timeout_ms()),
         max_snapshots when is_integer(max_snapshots) and max_snapshots >= 1 <-
           Keyword.get(opts, :max_snapshots, 20) do
      {:ok,
       %{
         core: core,
         sql: sql,
         params: params,
         deny_actions: deny_actions,
         requester: self(),
         deadline: System.monotonic_time(:millisecond) + timeout_ms,
         max_snapshots: max_snapshots,
         opts: opts
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_options}
    end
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

  defp run_guarded_write(conn, path, req) do
    with :ok <- check_requester_and_deadline(req.requester, req.deadline),
         :ok <- preflight_write(conn, req.sql, req.params, req.deny_actions) do
      run_snapshot_and_tx(conn, path, req)
    end
  end

  defp run_snapshot_and_tx(conn, path, req) do
    case needs_snapshot?(conn) do
      {:ok, false} ->
        run_with_snapshot_cleanup(conn, path, req, nil, nil)

      {:ok, true} ->
        dest = DBServer.next_snapshot_path(path)
        guard = start_snapshot_guard(dest)
        create_guarded_snapshot_and_run(conn, path, req, dest, guard)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_guarded_snapshot_and_run(conn, path, req, dest, guard) do
    snap_res =
      SQL.with_cancel_watchdog(conn, req.requester, req.deadline, fn ->
        DBServer.create_snapshot(conn, path, Keyword.merge(req.opts, prune: false, dest: dest))
      end)

    case snap_res do
      {:ok, ^dest} ->
        run_with_snapshot_cleanup(conn, path, req, dest, guard)

      {:error, reason} ->
        release_snapshot_guard(guard, :discard)
        {:error, reason}
    end
  catch
    kind, reason ->
      release_snapshot_guard(guard, :discard)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp run_with_snapshot_cleanup(conn, path, req, snapshot, guard) do
    tx = Map.put(req, :conn, conn)

    try do
      result = execute_guarded_tx(tx)
      finish_guarded_write(result, path, req, snapshot, guard)
    catch
      kind, reason ->
        release_snapshot_guard(guard, :discard)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp finish_guarded_write({:ok, rows_affected}, path, req, snapshot, guard) do
    release_snapshot_guard(guard, :keep)

    if is_binary(snapshot) do
      DBServer.prune_snapshots(path, req.max_snapshots)
    end

    touch_changes(req.core)
    {:ok, %{rows_affected: rows_affected, snapshot: snapshot}}
  end

  defp finish_guarded_write({:error, reason}, _path, _req, _snapshot, guard) do
    release_snapshot_guard(guard, :discard)
    {:error, reason}
  end

  # Surviving monitor deletes the uncommitted snapshot if the executing process is `:brutal_kill`ed.
  defp start_snapshot_guard(nil), do: nil

  defp start_snapshot_guard(snapshot) when is_binary(snapshot) do
    owner = self()
    token = make_ref()

    {pid, mon} =
      spawn_monitor(fn ->
        owner_mon = Process.monitor(owner)

        receive do
          {^token, :keep} ->
            Process.demonitor(owner_mon, [:flush])
            :ok

          {^token, :discard} ->
            Process.demonitor(owner_mon, [:flush])
            remove_snapshot_files(snapshot)
            :ok

          {:DOWN, ^owner_mon, :process, ^owner, _reason} ->
            remove_snapshot_files(snapshot)
            :ok
        end
      end)

    {pid, mon, token}
  end

  defp remove_snapshot_files(snapshot) do
    Enum.each(["", "-journal", "-wal", "-shm"], fn suffix ->
      _ = File.rm(snapshot <> suffix)
    end)
  end

  defp release_snapshot_guard(nil, _action), do: :ok

  defp release_snapshot_guard({pid, mon, token}, action) do
    send(pid, {token, action})

    receive do
      {:DOWN, ^mon, :process, ^pid, _reason} -> :ok
    end
  end

  # Verify the statement is not read-only and passes write authorization & param count
  # before taking a `VACUUM INTO` snapshot.
  defp preflight_write(conn, sql, params, deny_actions) do
    with :ok <- reject_readonly_stmt(conn, sql) do
      check_write_prepare(conn, sql, params, deny_actions)
    end
  end

  defp reject_readonly_stmt(conn, sql) do
    case SQL.leading_keyword(sql) do
      kw when kw in ["SELECT", "VALUES", "EXPLAIN", "PRAGMA", "VACUUM"] ->
        {:error, :read_only_statement}

      "WITH" ->
        reject_readonly_with(conn, sql)

      _other ->
        :ok
    end
  end

  defp reject_readonly_with(conn, sql) do
    with :ok <- Sqlite3.set_authorizer(conn, SQL.read_deny_actions()) do
      case Sqlite3.prepare(conn, sql) do
        {:ok, stmt} ->
          _ = Sqlite3.release(conn, stmt)
          {:error, :read_only_statement}

        {:error, _reason} ->
          :ok
      end
    end
  after
    _ = Sqlite3.set_authorizer(conn, [])
  end

  defp check_write_prepare(conn, sql, params, deny_actions) do
    with :ok <- Sqlite3.set_authorizer(conn, deny_actions) do
      case Sqlite3.prepare(conn, sql) do
        {:ok, stmt} ->
          try do
            verify_param_count(stmt, params)
          after
            _ = Sqlite3.release(conn, stmt)
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  after
    _ = Sqlite3.set_authorizer(conn, [])
  end

  defp verify_param_count(stmt, params) do
    case Sqlite3.bind_parameter_count(stmt) do
      expected when is_integer(expected) and expected == length(params) -> :ok
      {:ok, expected} when is_integer(expected) and expected == length(params) -> :ok
      _other -> {:error, :invalid_params}
    end
  rescue
    ArgumentError -> {:error, :invalid_params}
  end

  defp needs_snapshot?(conn) do
    case DB.one(
           conn,
           "SELECT count(*) FROM sqlite_schema WHERE substr(name, 1, 7) != 'sqlite_' AND name != '_helyx_meta'",
           []
         ) do
      {:ok, [count]} when is_integer(count) and count > 0 -> {:ok, true}
      {:ok, [0]} -> {:ok, false}
      {:ok, other} -> {:error, {:unexpected_schema_count, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp execute_guarded_tx(tx) do
    with :ok <- begin_immediate_guarded(tx) do
      tx
      |> run_authorized_write()
      |> finalize_guarded_tx(tx)
    end
  end

  defp begin_immediate_guarded(tx) do
    SQL.with_cancel_watchdog(tx.conn, tx.requester, tx.deadline, fn ->
      Sqlite3.execute(tx.conn, "BEGIN IMMEDIATE")
    end)
  end

  defp run_authorized_write(tx) do
    with {:ok, meta_before} <- read_helyx_meta(tx.conn),
         {:ok, before_total} <- read_total_changes(tx.conn),
         :ok <- run_write_under_authorizer(tx),
         :ok <- verify_helyx_meta_unchanged(tx.conn, meta_before),
         {:ok, after_total} <- read_total_changes(tx.conn) do
      {:ok, max(after_total - before_total, 0)}
    end
  end

  defp read_helyx_meta(conn) do
    with {:ok, schema_rows} <-
           DB.all(
             conn,
             "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE lower(name) = '_helyx_meta' OR lower(tbl_name) = '_helyx_meta' ORDER BY type, name",
             []
           ),
         {:ok, data_rows} <- read_helyx_meta_rows(conn, schema_rows) do
      {:ok, {schema_rows, data_rows}}
    end
  end

  defp read_helyx_meta_rows(conn, schema_rows) do
    has_table? =
      Enum.any?(schema_rows, fn
        ["table", name, _tbl, _sql] when is_binary(name) -> String.downcase(name) == "_helyx_meta"
        _ -> false
      end)

    if has_table? do
      DB.all(
        conn,
        "SELECT typeof(component), component, typeof(version), version FROM _helyx_meta ORDER BY typeof(component), component",
        []
      )
    else
      {:ok, :absent}
    end
  end

  defp verify_helyx_meta_unchanged(conn, meta_before) do
    case read_helyx_meta(conn) do
      {:ok, ^meta_before} -> :ok
      {:ok, _changed} -> {:error, :protected_metadata}
      {:error, _reason} -> {:error, :protected_metadata}
    end
  end

  defp run_write_under_authorizer(tx) do
    with :ok <- Sqlite3.set_authorizer(tx.conn, tx.deny_actions) do
      SQL.with_cancel_watchdog(tx.conn, tx.requester, tx.deadline, fn ->
        execute_write_stmt(tx.conn, tx.sql, tx.params, tx.deadline)
      end)
    end
  after
    _ = Sqlite3.set_authorizer(tx.conn, [])
  end

  defp finalize_guarded_tx({:ok, rows_affected}, tx) do
    case check_requester_and_deadline(tx.requester, tx.deadline) do
      :ok ->
        commit_guarded_tx(tx.conn, rows_affected)

      {:error, reason} ->
        _ = Sqlite3.execute(tx.conn, "ROLLBACK")
        {:error, reason}
    end
  end

  defp finalize_guarded_tx({:error, reason}, tx) do
    _ = Sqlite3.execute(tx.conn, "ROLLBACK")
    {:error, reason}
  end

  defp commit_guarded_tx(conn, rows_affected) do
    case Sqlite3.execute(conn, "COMMIT") do
      :ok ->
        {:ok, rows_affected}

      {:error, reason} ->
        _ = Sqlite3.execute(conn, "ROLLBACK")
        {:error, reason}
    end
  end

  defp read_total_changes(conn) do
    case DB.one(conn, "SELECT total_changes()", []) do
      {:ok, [count]} when is_integer(count) -> {:ok, count}
      {:ok, other} -> {:error, {:unexpected_total_changes, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp execute_write_stmt(conn, sql, params, deadline) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} ->
        try do
          with :ok <- SQL.safe_bind(stmt, params) do
            drain_statement(conn, stmt, deadline)
          end
        after
          _ = Sqlite3.release(conn, stmt)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drain_statement(conn, stmt, deadline) do
    if SQL.expired?(deadline) do
      {:error, :timeout}
    else
      case SQL.safe_step(conn, stmt) do
        :done -> :ok
        {:row, _} -> drain_statement(conn, stmt, deadline)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp check_requester_and_deadline(requester, deadline) do
    cond do
      not Process.alive?(requester) -> {:error, :cancelled}
      SQL.expired?(deadline) -> {:error, :timeout}
      true -> :ok
    end
  end

  defp run_direct_tx(path, fun, opts) do
    deadline = Keyword.get(opts, :deadline, :infinity)

    with_path_lock(path, deadline, fn ->
      with_direct_write_conn(path, fn conn ->
        DB.transaction(conn, fun, deadline: deadline)
      end)
    end)
  end

  defp with_path_lock(path, deadline, fun) do
    lock_id = {{__MODULE__, path}, self()}
    acquire_path_lock(lock_id, deadline, fun)
  end

  defp acquire_path_lock(lock_id, :infinity, fun) do
    :global.trans(lock_id, fun, [node()])
  end

  defp acquire_path_lock(lock_id, deadline, fun) when is_integer(deadline) do
    if SQL.expired?(deadline) do
      {:error, :timeout}
    else
      try_lock_once(lock_id, deadline, fun)
    end
  end

  defp try_lock_once(lock_id, deadline, fun) do
    case :global.trans(lock_id, fn -> {:__helyx_lock_ok__, fun.()} end, [node()], 0) do
      :aborted ->
        Process.sleep(15)
        acquire_path_lock(lock_id, deadline, fun)

      {:__helyx_lock_ok__, result} ->
        result
    end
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
