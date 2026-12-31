defmodule Helyx.DB.Server do
  @moduledoc """
  Single-writer SQLite WAL server for product-owned data (`<data_dir>/app.db`).

  Start as an OTP child in a product's `children/1` so product tables stay
  isolated from Core's kernel database (`helyx.db`). Pass the registered name
  or pid to `Helyx.DB.ensure_schema/6`, `Helyx.DB.transaction/3`,
  `Helyx.DB.read/2`, `Helyx.DB.all/3`, and `Helyx.DB.one/3`.

  Options:
  - `:path` — SQLite file path (mutually exclusive with `:data_dir`)
  - `:data_dir` — directory where `app.db` is created
  - `:name` — optional `GenServer.name()`
  - `:init` — optional `fn conn -> :ok | {:error, term()} end` run once at startup
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias Helyx.DB

  @busy_ms 5_000
  @init_pragmas "PRAGMA foreign_keys = ON; PRAGMA busy_timeout = #{@busy_ms};"
  @reserved_basename "helyx.db"

  @doc "Starts an isolated SQLite WAL server for product state."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    with {:ok, path} <- resolve_path(opts),
         {:ok, init_fun} <- resolve_init(opts) do
      gen_opts = if opts[:name], do: [name: opts[:name]], else: []
      GenServer.start_link(__MODULE__, {path, init_fun}, gen_opts)
    end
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
  def init({path, init_fun}) do
    Process.flag(:trap_exit, true)

    with :ok <- DB.mkdir(Path.dirname(path)),
         :ok <- check_unlinked(path),
         {:ok, readonly?} <- DB.prepare_private_file(path),
         {:ok, conn} <- open_and_configure(path, readonly?, init_fun) do
      Process.put(:helyx_db_path, path)
      {:ok, %{conn: conn, path: path}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:db_transaction, deadline, fun}, _from, %{conn: conn} = state) do
    {:reply, DB.run_writer_transaction(conn, deadline, fun), state}
  end

  @impl true
  def terminate(_reason, %{conn: conn}) do
    _ = Sqlite3.close(conn)
    :ok
  end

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

  defp resolve_init(opts) do
    case Keyword.fetch(opts, :init) do
      :error -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, fun} when is_function(fun, 1) -> {:ok, fun}
      {:ok, _other} -> {:error, {:invalid_option, :init}}
    end
  end

  defp validate_path(path) do
    if String.downcase(Path.basename(path)) == @reserved_basename do
      {:error, :reserved_database_name}
    else
      with :ok <- check_unlinked(path), do: {:ok, path}
    end
  end

  # Reject symlinks and hard-linked files so an alias cannot share Core's `helyx.db`.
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

  defp open_and_configure(path, readonly?, init_fun) do
    with {:ok, conn} <- Sqlite3.open(path) do
      prepare_connection(conn, path, readonly?, init_fun)
    end
  end

  defp prepare_connection(conn, path, readonly?, init_fun) do
    with :ok <- Sqlite3.execute(conn, @init_pragmas),
         {:ok, restored?} <- DB.restrict_db_files(path),
         {:ok, conn} <- maybe_reopen(conn, path, readonly? or restored?) do
      finish_configure(conn, path, init_fun)
    else
      {:error, reason} ->
        _ = Sqlite3.close(conn)
        {:error, reason}
    end
  end

  defp maybe_reopen(conn, _path, false), do: {:ok, conn}

  defp maybe_reopen(conn, path, true) do
    _ = Sqlite3.close(conn)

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

  defp finish_configure(conn, path, init_fun) do
    with :ok <- DB.set_wal(conn),
         :ok <- Sqlite3.execute(conn, "PRAGMA synchronous = NORMAL;"),
         :ok <- run_init(conn, init_fun),
         {:ok, _} <- DB.restrict_db_files(path) do
      {:ok, conn}
    else
      {:error, reason} ->
        _ = Sqlite3.close(conn)
        {:error, reason}
    end
  end

  defp run_init(_conn, nil), do: :ok
  defp run_init(conn, fun), do: fun.(conn)
end
