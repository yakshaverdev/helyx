defmodule Helyx.DB.Server do
  @moduledoc """
  Single-writer SQLite WAL server for product-owned data (`<data_dir>/app.db`).

  Start as an OTP child in a product's `children/0` so product tables stay
  isolated from Core's kernel database (`helyx.db`). Pass the registered name
  or pid to `Helyx.DB.ensure_schema/6`, `Helyx.DB.transaction/3`,
  `Helyx.DB.read/2`, `Helyx.DB.all/3`, and `Helyx.DB.one/3`.

  Options:
  - `:path` — SQLite file path (mutually exclusive with `:data_dir`)
  - `:data_dir` — directory where `app.db` is created
  - `:name` — optional `GenServer.name()`
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias Helyx.DB

  @busy_ms 5_000
  @reserved_basename "helyx.db"

  @doc "Starts an isolated SQLite WAL server for product state."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    with {:ok, path} <- resolve_path(opts) do
      gen_opts = if opts[:name], do: [name: opts[:name]], else: []
      GenServer.start_link(__MODULE__, path, gen_opts)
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
  def init(path) do
    Process.flag(:trap_exit, true)

    with :ok <- DB.mkdir(Path.dirname(path)),
         {:ok, _readonly?} <- DB.prepare_private_file(path),
         {:ok, conn} <- open_and_configure(path) do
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

  defp validate_path(path) do
    if Path.basename(path) == @reserved_basename do
      {:error, :reserved_database_name}
    else
      {:ok, path}
    end
  end

  defp open_and_configure(path) do
    with {:ok, conn} <- Sqlite3.open(path) do
      case configure_connection(conn, path) do
        :ok ->
          {:ok, conn}

        {:error, reason} ->
          _ = Sqlite3.close(conn)
          {:error, reason}
      end
    end
  end

  defp configure_connection(conn, path) do
    with :ok <- Sqlite3.execute(conn, "PRAGMA foreign_keys = ON;"),
         :ok <- Sqlite3.execute(conn, "PRAGMA busy_timeout = #{@busy_ms};"),
         :ok <- DB.set_wal(conn),
         :ok <- Sqlite3.execute(conn, "PRAGMA synchronous = NORMAL;"),
         {:ok, _reopen?} <- DB.restrict_db_files(path) do
      :ok
    end
  end
end
