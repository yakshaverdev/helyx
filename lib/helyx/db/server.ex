defmodule Helyx.DB.Server do
  @moduledoc """
  Single-writer SQLite WAL server for product-owned data (`<data_dir>/app.db`).

  Start as an OTP child in a product's `children/1` so product tables stay
  isolated from Core's kernel database (`helyx.db`). Pass the registered name
  or pid to `Helyx.DB.ensure_schema/6`, `Helyx.DB.transaction/3`,
  `Helyx.DB.read/2`, `Helyx.DB.all/3`, `Helyx.DB.one/3`, or `Helyx.ProductDB`.

  Options:
  - `:path` — SQLite file path (mutually exclusive with `:data_dir`)
  - `:data_dir` — directory where `app.db` is created
  - `:name` — optional `GenServer.name()`
  - `:migrations` — optional ordered list of SQL migration strings tracked by
    `PRAGMA user_version` (mutually exclusive with `:init`; snapshots existing
    databases before applying pending steps atomically; `migrations: []`
    enforces `user_version == 0` while allowing `ensure_schema/6`)
  - `:init` — optional `fn conn -> :ok | {:error, term()} end` run once at
    startup (mutually exclusive with `:migrations`)
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias Helyx.DB

  @busy_ms 5_000
  @reserved_basename "helyx.db"
  @default_max_snapshots 20

  @doc "Starts a linked isolated SQLite WAL server for product state."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    with {:ok, args, gen_opts} <- parse_start_opts(opts) do
      GenServer.start_link(__MODULE__, args, gen_opts)
    end
  end

  @doc false
  @spec start(keyword()) :: GenServer.on_start()
  def start(opts) when is_list(opts) do
    with {:ok, args, gen_opts} <- parse_start_opts(opts) do
      GenServer.start(__MODULE__, args, gen_opts)
    end
  end

  @doc "Returns the SQLite file path owned by a running `Helyx.DB.Server`."
  @spec path(GenServer.server()) :: {:ok, Path.t()} | {:error, :not_found}
  def path(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) and node(pid) == node() ->
        case :erlang.process_info(pid, {:dictionary, :helyx_db_path}) do
          {{:dictionary, :helyx_db_path}, path} when is_binary(path) -> {:ok, path}
          _ -> {:error, :not_found}
        end

      _ ->
        {:error, :not_found}
    end
  end

  @doc false
  @spec same_db_path?(GenServer.server()) :: boolean()
  def same_db_path?(server) do
    case Process.get(:helyx_db_path) do
      mine when is_binary(mine) -> target_path(server) == {:ok, mine}
      _ -> false
    end
  end

  defp target_path(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) and node(pid) == node() ->
        case :erlang.process_info(pid, {:dictionary, :helyx_db_target_path}) do
          {{:dictionary, :helyx_db_target_path}, path} when is_binary(path) -> {:ok, path}
          _ -> path(pid)
        end

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  Runs `fun.(conn, path)` serialized on the single writer process outside any
  transaction.

  Options:
  - `:deadline` — monotonic ms deadline bounding queue wait (default `:infinity`).
    Once the server starts `fun`, the caller always receives its true outcome.
  - `:timeout` — `GenServer.call` timeout when `:deadline` is `:infinity`.
  """
  @spec exec_serialized(
          GenServer.server(),
          (Sqlite3.db(), Path.t() -> result),
          keyword()
        ) :: result | {:error, :timeout | :failed}
        when result: var
  def exec_serialized(server, fun, opts \\ []) when is_function(fun, 2) do
    case Keyword.get(opts, :deadline, :infinity) do
      :infinity ->
        timeout = Keyword.get(opts, :timeout, :infinity)
        server |> call_serialized(fun, timeout) |> unwrap_serialized()

      deadline when is_integer(deadline) ->
        exec_serialized_bounded(server, fun, deadline)
    end
  end

  @doc "Lists existing snapshot files for `db_path`, newest first."
  @spec list_snapshots(Path.t()) :: [Path.t()]
  def list_snapshots(db_path) when is_binary(db_path) do
    dir = snapshots_dir(db_path)

    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.ends_with?(&1, ".db"))
        |> Enum.sort(:desc)
        |> Enum.map(&Path.join(dir, &1))

      {:error, _} ->
        []
    end
  end

  @doc false
  def snapshots_dir(db_path) when is_binary(db_path) do
    Path.join(Path.dirname(db_path), Path.basename(db_path) <> ".snapshots")
  end

  @doc false
  def create_snapshot(conn, db_path, opts \\ []) when is_reference(conn) and is_binary(db_path) do
    max_keep = Keyword.get(opts, :max_snapshots, @default_max_snapshots)
    prune? = Keyword.get(opts, :prune, true)
    dest = next_snapshot_path(db_path)
    tmp = dest <> ".tmp"
    dir = Path.dirname(dest)

    with :ok <- DB.mkdir(dir),
         :ok <- vacuum_into(conn, tmp),
         :ok <- restrict_snapshot(tmp),
         :ok <- File.rename(tmp, dest) do
      if prune?, do: prune_snapshots_dir(dir, max_keep)
      {:ok, dest}
    else
      {:error, reason} ->
        remove_snapshot_files(tmp)
        remove_snapshot_files(dest)
        {:error, reason}
    end
  end

  @doc false
  def prune_snapshots(db_path, max_keep \\ @default_max_snapshots)
      when is_binary(db_path) and is_integer(max_keep) and max_keep >= 0 do
    prune_snapshots_dir(snapshots_dir(db_path), max_keep)
  end

  @doc false
  def remove_snapshot_files(path) when is_binary(path) do
    Enum.each(["", ".tmp", "-journal", "-wal", "-shm"], fn suffix ->
      _ = File.rm(path <> suffix)
    end)
  end

  @doc false
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @impl true
  def init({path, setup, owner, lock_path?}) do
    Process.flag(:trap_exit, true)
    # Publish target path immediately so same-path callers reject before queueing during init/1,
    # while `:helyx_db_path` is published only after open/migrations succeed (`path/1` readiness).
    Process.put(:helyx_db_target_path, path)
    lock_key = if lock_path?, do: path_lock_key(path), else: nil

    with :ok <- check_owner_alive(owner),
         :ok <- acquire_lock(lock_key) do
      owner_mon = if is_pid(owner), do: Process.monitor(owner), else: nil
      init_with_lock(path, setup, owner_mon, lock_key)
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp init_with_lock(path, setup, owner_mon, lock_key) do
    with :ok <- DB.mkdir(Path.dirname(path)),
         :ok <- check_unlinked(path),
         {:ok, readonly?} <- DB.prepare_private_file(path),
         {:ok, conn} <- open_and_configure(path, readonly?, setup, lock_key) do
      Process.put(:helyx_db_path, path)
      {:ok, %{conn: conn, path: path, owner_mon: owner_mon, lock_key: lock_key}}
    else
      {:error, reason} ->
        release_lock(lock_key)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:db_transaction, deadline, fun}, {caller, _tag}, %{conn: conn} = state) do
    reply =
      dispatch_locked(caller, :transaction, state, deadline, fn ->
        DB.run_writer_transaction(conn, deadline, fun)
      end)

    {:reply, reply, state}
  end

  def handle_call({:db_serialized, fun}, {caller, _tag}, %{conn: conn, path: path} = state) do
    reply =
      dispatch_locked(caller, :exec_serialized, state, :infinity, fn ->
        run_serialized_fun(conn, path, fun)
      end)

    {:reply, reply, state}
  end

  @impl true
  def handle_info(
        {:db_serialized_bounded, ref, caller, state_ref, deadline, fun},
        %{conn: conn, path: path} = state
      ) do
    if :atomics.compare_exchange(state_ref, 1, 0, 1) == :ok do
      reply =
        dispatch_locked(caller, :exec_serialized, state, deadline, fn ->
          run_serialized_fun(conn, path, fun)
        end)

      send(caller, {:db_serialized_result, ref, reply})
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{owner_mon: mon} = state)
      when is_reference(mon) do
    {:stop, :normal, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{conn: conn, lock_key: lock_key}) do
    _ = Sqlite3.close(conn)
    release_lock(lock_key)
    :ok
  end

  defp dispatch_locked(caller, op, %{path: path} = state, deadline, fun) do
    if caller_same_db_path?(caller, path) do
      {:__helyx_db_raise__, :exit, {:calling_self, {__MODULE__, op, [self()]}}, []}
    else
      with_path_lock(state, deadline, fun)
    end
  end

  defp run_serialized_fun(conn, path, fun) do
    fun.(conn, path)
  catch
    kind, reason ->
      _ = Sqlite3.set_authorizer(conn, [])
      _ = Sqlite3.execute(conn, "ROLLBACK")
      {:__helyx_db_raise__, kind, reason, __STACKTRACE__}
  end

  defp call_serialized(server, fun, timeout) do
    if same_db_path?(server) do
      exit({:calling_self, {__MODULE__, :exec_serialized, [server]}})
    end

    GenServer.call(server, {:db_serialized, fun}, timeout)
  catch
    :exit, {:calling_self, _} = reason -> exit(reason)
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :failed}
  end

  # Bound only the queue wait via atomic 0->1 (started) vs 0->2 (timed out) handoff so
  # an already-started operation always delivers its true commit/rollback outcome.
  defp exec_serialized_bounded(server, fun, deadline) do
    case GenServer.whereis(server) do
      pid when pid == self() ->
        exit({:calling_self, {__MODULE__, :exec_serialized, [server]}})

      pid when is_pid(pid) ->
        if same_db_path?(pid) do
          exit({:calling_self, {__MODULE__, :exec_serialized, [server]}})
        end

        dispatch_bounded(pid, fun, deadline)

      _ ->
        {:error, :failed}
    end
  end

  defp dispatch_bounded(pid, fun, deadline) do
    wait_ms = deadline - System.monotonic_time(:millisecond)

    if wait_ms <= 0 do
      {:error, :timeout}
    else
      ref = make_ref()
      mon = Process.monitor(pid)
      state_ref = :atomics.new(1, [])
      send(pid, {:db_serialized_bounded, ref, self(), state_ref, deadline, fun})
      await_bounded_result(ref, mon, pid, state_ref, wait_ms)
    end
  end

  defp await_bounded_result(ref, mon, pid, state_ref, wait_ms) do
    receive do
      {:db_serialized_result, ^ref, reply} ->
        Process.demonitor(mon, [:flush])
        unwrap_serialized(reply)

      {:DOWN, ^mon, :process, ^pid, _reason} ->
        {:error, :failed}
    after
      wait_ms ->
        claim_bounded_timeout(ref, mon, pid, state_ref)
    end
  end

  defp claim_bounded_timeout(ref, mon, pid, state_ref) do
    case :atomics.compare_exchange(state_ref, 1, 0, 2) do
      :ok ->
        Process.demonitor(mon, [:flush])
        {:error, :timeout}

      _started ->
        await_started_result(ref, mon, pid)
    end
  end

  defp await_started_result(ref, mon, pid) do
    receive do
      {:db_serialized_result, ^ref, reply} ->
        Process.demonitor(mon, [:flush])
        unwrap_serialized(reply)

      {:DOWN, ^mon, :process, ^pid, _reason} ->
        {:error, :failed}
    end
  end

  defp unwrap_serialized({:__helyx_db_raise__, kind, reason, stacktrace}),
    do: :erlang.raise(kind, reason, stacktrace)

  defp unwrap_serialized(result), do: result

  defp parse_start_opts(opts) do
    with {:ok, path} <- resolve_path(opts),
         {:ok, setup} <- resolve_setup(opts),
         {:ok, owner} <- resolve_owner(opts) do
      gen_opts = if opts[:name], do: [name: opts[:name]], else: []
      lock_path? = Keyword.get(opts, :lock_path, false) == true
      {:ok, {path, setup, owner, lock_path?}, gen_opts}
    end
  end

  defp path_lock_key(path), do: {__MODULE__, path}

  defp caller_same_db_path?(caller, path) when is_pid(caller) and node(caller) == node() do
    case :erlang.process_info(caller, {:dictionary, :helyx_db_path}) do
      {{:dictionary, :helyx_db_path}, ^path} -> true
      _ -> false
    end
  end

  defp caller_same_db_path?(_caller, _path), do: false

  defp check_owner_alive(nil), do: :ok
  defp check_owner_alive(pid), do: if(Process.alive?(pid), do: :ok, else: {:error, :cancelled})

  defp acquire_lock(nil), do: :ok

  defp acquire_lock(lock_key) do
    if :global.set_lock({lock_key, self()}, [node()], 0), do: :ok, else: {:error, :locked}
  end

  defp release_lock(nil), do: :ok

  defp release_lock(lock_key) do
    _ = :global.del_lock({lock_key, self()}, [node()])
    :ok
  end

  # Ephemeral servers hold the path lock for their whole lifetime; normal servers acquire the
  # same key per operation so mode transitions from fallback never interleave snapshot/commit.
  defp with_path_lock(%{lock_key: key}, _deadline, fun) when not is_nil(key), do: fun.()

  defp with_path_lock(%{path: path}, deadline, fun) do
    lock_key = path_lock_key(path)

    case wait_for_lock(lock_key, deadline) do
      :ok ->
        try do
          fun.()
        after
          release_lock(lock_key)
        end

      {:error, :timeout} ->
        {:error, :timeout}
    end
  end

  defp wait_for_lock(lock_key, deadline) do
    if lock_expired?(deadline) do
      {:error, :timeout}
    else
      case acquire_lock(lock_key) do
        :ok -> :ok
        {:error, :locked} -> sleep_and_retry_lock(lock_key, deadline)
      end
    end
  end

  defp sleep_and_retry_lock(lock_key, :infinity) do
    Process.sleep(5)
    wait_for_lock(lock_key, :infinity)
  end

  defp sleep_and_retry_lock(lock_key, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      Process.sleep(min(5, remaining))
      wait_for_lock(lock_key, deadline)
    end
  end

  defp lock_expired?(:infinity), do: false
  defp lock_expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  defp resolve_path(opts) do
    case {Keyword.fetch(opts, :path), Keyword.fetch(opts, :data_dir)} do
      {{:ok, _}, {:ok, _}} ->
        {:error, {:invalid_option, :path}}

      {{:ok, path}, :error} when is_binary(path) and path != "" ->
        validate_path(Path.expand(path))

      {:error, {:ok, dir}} when is_binary(dir) and dir != "" ->
        validate_path(Path.join(Path.expand(dir), "app.db"))

      _ ->
        {:error, {:invalid_option, :path}}
    end
  end

  defp resolve_setup(opts) do
    case {Keyword.get(opts, :migrations), Keyword.get(opts, :init)} do
      {nil, nil} ->
        {:ok, :none}

      {list, nil} when is_list(list) ->
        if Enum.all?(list, &(is_binary(&1) and String.trim(&1) != "")),
          do: {:ok, {:migrations, list}},
          else: {:error, {:invalid_option, :migrations}}

      {nil, fun} when is_function(fun, 1) ->
        {:ok, {:init, fun}}

      {nil, _bad_init} ->
        {:error, {:invalid_option, :init}}

      {_mig, _init} ->
        {:error, {:invalid_option, :migrations}}
    end
  end

  defp resolve_owner(opts) do
    case Keyword.get(opts, :owner) do
      nil -> {:ok, nil}
      pid when is_pid(pid) -> {:ok, pid}
      _other -> {:error, {:invalid_option, :owner}}
    end
  end

  defp validate_path(path) do
    if String.downcase(Path.basename(path)) == @reserved_basename do
      {:error, :reserved_database_name}
    else
      with :ok <- check_unlinked(path), do: {:ok, path}
    end
  end

  defp check_unlinked(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: :regular, links: 1}} ->
        :ok

      {:ok, %File.Stat{type: :regular, links: links}} when links > 1 ->
        {:error, :hardlinked_database}

      {:ok, _other} ->
        {:error, :not_regular}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp open_and_configure(path, readonly?, setup, lock_key) do
    with {:ok, conn} <- Sqlite3.open(path) do
      prepare_connection(conn, path, readonly?, setup, lock_key)
    end
  end

  defp prepare_connection(conn, path, readonly?, setup, lock_key) do
    with :ok <- configure_pragmas(conn),
         {:ok, restored?} <- DB.restrict_db_files(path),
         {:ok, conn} <- maybe_reopen(conn, path, readonly? or restored?) do
      finish_configure(conn, path, setup, lock_key)
    else
      {:error, reason} ->
        _ = Sqlite3.close(conn)
        {:error, reason}
    end
  end

  defp configure_pragmas(conn) do
    with :ok <- Sqlite3.set_busy_timeout(conn, @busy_ms) do
      Sqlite3.execute(conn, "PRAGMA foreign_keys = ON;")
    end
  end

  defp maybe_reopen(conn, _path, false), do: {:ok, conn}

  defp maybe_reopen(conn, path, true) do
    _ = Sqlite3.close(conn)

    with {:ok, fresh} <- Sqlite3.open(path) do
      case configure_pragmas(fresh) do
        :ok ->
          {:ok, fresh}

        {:error, reason} ->
          _ = Sqlite3.close(fresh)
          {:error, reason}
      end
    end
  end

  defp finish_configure(conn, path, setup, lock_key) do
    with :ok <- DB.set_wal(conn),
         :ok <- Sqlite3.execute(conn, "PRAGMA synchronous = NORMAL;"),
         :ok <- run_setup(conn, path, setup, lock_key),
         {:ok, _} <- DB.restrict_db_files(path) do
      {:ok, conn}
    else
      {:error, reason} ->
        _ = Sqlite3.close(conn)
        {:error, reason}
    end
  end

  defp run_setup(_conn, _path, :none, _lock_key), do: :ok
  defp run_setup(conn, _path, {:init, fun}, _lock_key), do: fun.(conn)

  defp run_setup(conn, path, {:migrations, migrations}, lock_key),
    do: run_migrations(conn, path, migrations, lock_key)

  defp run_migrations(conn, _path, [], _lock_key) do
    with {:ok, current} <- read_user_version(conn) do
      if current == 0, do: :ok, else: {:error, {:schema_version_ahead, current, 0}}
    end
  end

  defp run_migrations(conn, path, migrations, lock_key) do
    with :ok <- ensure_no_helyx_meta(conn),
         {:ok, current} <- read_user_version(conn) do
      apply_migrations_from(conn, path, migrations, current, lock_key)
    end
  end

  defp ensure_no_helyx_meta(conn) do
    case DB.one(
           conn,
           "SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND LOWER(name) = '_helyx_meta'",
           []
         ) do
      {:ok, [0]} ->
        :ok

      {:ok, [count]} when is_integer(count) and count > 0 ->
        {:error, :incompatible_schema_metadata}

      {:ok, other} ->
        {:error, {:unexpected_schema_count, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_user_version(conn) do
    case DB.one(conn, "PRAGMA user_version", []) do
      {:ok, [version]} when is_integer(version) and version >= 0 -> {:ok, version}
      {:ok, other} -> {:error, {:invalid_user_version, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_migrations_from(_conn, _path, migrations, current, _lock_key)
       when current > length(migrations),
       do: {:error, {:schema_version_ahead, current, length(migrations)}}

  defp apply_migrations_from(_conn, _path, migrations, current, _lock_key)
       when current == length(migrations),
       do: :ok

  defp apply_migrations_from(conn, path, migrations, _current, lock_key) do
    deadline = System.monotonic_time(:millisecond) + @busy_ms

    with_path_lock(%{path: path, lock_key: lock_key}, deadline, fn ->
      with :ok <- ensure_no_helyx_meta(conn),
           {:ok, current} <- read_user_version(conn) do
        apply_migrations_locked(conn, path, migrations, current)
      end
    end)
  end

  defp apply_migrations_locked(_conn, _path, migrations, current)
       when current > length(migrations),
       do: {:error, {:schema_version_ahead, current, length(migrations)}}

  defp apply_migrations_locked(_conn, _path, migrations, current)
       when current == length(migrations),
       do: :ok

  defp apply_migrations_locked(conn, path, migrations, current) do
    with {:ok, snapshot} <- maybe_snapshot_before_migrate(conn, path, current) do
      finish_migrations(
        apply_pending_migrations(conn, migrations),
        path,
        snapshot
      )
    end
  end

  defp finish_migrations({:ok, :migrated}, path, snapshot) do
    if is_binary(snapshot), do: prune_snapshots(path)
    :ok
  end

  defp finish_migrations(:noop, _path, snapshot) do
    if is_binary(snapshot), do: remove_snapshot_files(snapshot)
    :ok
  end

  defp finish_migrations({:error, _} = err, _path, snapshot) do
    if is_binary(snapshot), do: remove_snapshot_files(snapshot)
    err
  end

  defp maybe_snapshot_before_migrate(conn, path, current) when current > 0 do
    create_snapshot(conn, path, prune: false)
  end

  defp maybe_snapshot_before_migrate(conn, path, 0) do
    case DB.one(
           conn,
           "SELECT count(*) FROM sqlite_schema WHERE substr(name, 1, 7) != 'sqlite_'",
           []
         ) do
      {:ok, [count]} when is_integer(count) and count > 0 ->
        create_snapshot(conn, path, prune: false)

      {:ok, [0]} ->
        {:ok, nil}

      {:ok, other} ->
        {:error, {:unexpected_schema_count, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Re-read `user_version` inside `BEGIN IMMEDIATE` so concurrent startups never apply a step twice.
  defp apply_pending_migrations(conn, migrations) do
    total = length(migrations)

    DB.run_writer_transaction(conn, :infinity, fn c ->
      with :ok <- ensure_no_helyx_meta(c),
           {:ok, current} <- read_user_version(c) do
        apply_pending_locked(c, migrations, current, total)
      end
    end)
  end

  defp apply_pending_locked(_conn, _migrations, current, total) when current > total,
    do: {:error, {:schema_version_ahead, current, total}}

  defp apply_pending_locked(_conn, _migrations, current, total) when current == total,
    do: :noop

  defp apply_pending_locked(conn, migrations, current, total) do
    pending = migrations |> Enum.with_index(1) |> Enum.drop(current)

    with :ok <- run_migration_steps(conn, pending),
         :ok <- Sqlite3.execute(conn, "PRAGMA user_version = #{total};") do
      {:ok, :migrated}
    end
  end

  defp run_migration_steps(conn, pending) do
    Enum.reduce_while(pending, :ok, fn {sql, version}, :ok ->
      case exec_migration_sql(conn, sql) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:migration_failed, version, reason}}}
      end
    end)
  end

  # Block transaction/savepoint control so migration SQL cannot commit the outer batch;
  # `PRAGMA user_version` is written last inside the same transaction.
  defp exec_migration_sql(conn, sql) do
    with :ok <- Sqlite3.set_authorizer(conn, [:transaction, :savepoint]) do
      Sqlite3.execute(conn, sql)
    end
  after
    _ = Sqlite3.set_authorizer(conn, [])
  end

  defp next_snapshot_path(db_path) do
    dir = snapshots_dir(db_path)
    ms = System.system_time(:millisecond) |> Integer.to_string() |> String.pad_leading(16, "0")

    seq =
      System.unique_integer([:monotonic, :positive])
      |> Integer.to_string()
      |> String.pad_leading(12, "0")

    token = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    Path.join(dir, "#{ms}_#{seq}_#{token}.db")
  end

  defp vacuum_into(conn, dest) do
    case Sqlite3.prepare(conn, "VACUUM INTO ?1") do
      {:ok, stmt} ->
        try do
          with :ok <- Sqlite3.bind(stmt, [dest]) do
            case Sqlite3.step(conn, stmt) do
              :done -> :ok
              {:row, _} -> :ok
              {:error, reason} -> {:error, reason}
            end
          end
        after
          _ = Sqlite3.release(conn, stmt)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp restrict_snapshot(path) do
    case File.chmod(path, 0o600) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp prune_snapshots_dir(dir, max_keep) when is_integer(max_keep) and max_keep >= 0 do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.ends_with?(&1, ".db"))
        |> Enum.sort(:desc)
        |> Enum.drop(max_keep)
        |> Enum.each(fn name -> _ = File.rm(Path.join(dir, name)) end)

      {:error, _} ->
        :ok
    end
  end
end
