defmodule Helyx.Hub.Store.SQLite do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Exqlite.Sqlite3
  alias Helyx.Hub.Store.SQLite.{Projects, Records, Schedules, Schema, Subscriptions, Tables}
  alias Helyx.Store.Sqlite, as: CoreSqlite

  @version Schema.version()
  @hub_tables ~w(projects records labels subscriptions peers schedules)

  @busy_ms 5_000

  def open(opts) do
    case Keyword.get(opts, :path) do
      path when is_binary(path) and path != "" -> open_file(path)
      _other -> {:error, {:invalid_option, :path}}
    end
  end

  defp open_file(path) do
    with {:ok, readonly?} <- prepare_path(path),
         {:ok, db} <- open_connection(path),
         {:ok, db} <- init_file(db, path, readonly?) do
      {:ok, %{db: db}}
    end
  end

  defp init_file(db, path, readonly?) do
    with :ok <- apply_pragmas(db),
         {:ok, status} <- check_schema(db, in_tx?: false),
         {:ok, restored?} <- own_files(path),
         {:ok, db} <- maybe_reopen(db, path, readonly? or restored?) do
      finish_file(db, path, status)
    else
      {:error, _} = error ->
        :ok = Sqlite3.close(db)
        error
    end
  end

  defp maybe_reopen(db, _path, false), do: {:ok, db}

  defp maybe_reopen(db, path, true) do
    :ok = Sqlite3.close(db)

    with {:ok, fresh} <- open_connection(path) do
      case apply_pragmas(fresh) do
        :ok ->
          {:ok, fresh}

        {:error, _} = error ->
          :ok = Sqlite3.close(fresh)
          error
      end
    end
  end

  defp finish_file(db, path, status) do
    with :ok <- wal(db),
         :ok <- exec(db, "PRAGMA synchronous = NORMAL"),
         :ok <- ensure_schema(db, status),
         {:ok, _} <- own_files(path) do
      {:ok, db}
    else
      {:error, _} = error ->
        :ok = Sqlite3.close(db)
        error
    end
  end

  defp apply_pragmas(db) do
    with :ok <- exec(db, "PRAGMA busy_timeout = #{@busy_ms}"),
         do: exec(db, "PRAGMA foreign_keys = ON")
  end

  defp prepare_path(path) do
    case CoreSqlite.prepare_private_file(path) do
      {:ok, readonly?} -> {:ok, readonly?}
      {:error, _} -> {:error, {:invalid_option, :path}}
    end
  end

  defp own_files(path) do
    case CoreSqlite.restrict_db_files(path) do
      {:ok, reopen?} -> {:ok, reopen?}
      {:error, _} -> {:error, {:invalid_option, :path}}
    end
  end

  defp open_connection(path) do
    case Sqlite3.open(path, mode: :readwrite) do
      {:ok, db} -> {:ok, db}
      {:error, _} -> {:error, {:invalid_option, :path}}
    end
  end

  defp wal(db) do
    case CoreSqlite.set_wal(db) do
      :ok -> :ok
      {:error, reason} -> {:error, sqlite_error(reason)}
    end
  end

  defp ensure_schema(_db, :ready), do: :ok
  defp ensure_schema(db, :init), do: transaction(db, :infinity, fn -> init_schema(db) end)

  defp init_schema(db) do
    case check_schema(db, in_tx?: true) do
      {:ok, :init} -> exec(db, Schema.sql())
      {:ok, :ready} -> :ok
      {:error, _} = error -> error
    end
  end

  defp check_schema(db, opts) do
    case CoreSqlite.check_component_schema(db, "hub", @hub_tables, @version, opts) do
      {:ok, status} -> {:ok, status}
      {:error, {:version, n}} -> {:error, {:store_version, n}}
      {:error, reason} -> {:error, sqlite_error(reason)}
    end
  end

  defp sqlite_error(reason), do: if(CoreSqlite.busy_error?(reason), do: :busy, else: :failed)

  def close(%{db: db}) do
    :ok = Sqlite3.close(db)
  end

  # Installs the `sessions` insert trigger and backfills pre-existing sessions so `records`
  # stays strictly 1:1 with Core's `sessions` table.
  def sync_sessions(db) do
    transaction(db, :infinity, fn ->
      with :ok <- exec(db, Schema.session_trigger_sql()) do
        run(
          db,
          "INSERT OR IGNORE INTO records (session_id, updated_at) " <>
            "SELECT s.id, s.created_at FROM sessions s " <>
            "WHERE NOT EXISTS (SELECT 1 FROM records r WHERE r.session_id = s.id)",
          []
        )
      end
    end)
  end

  defdelegate record(db, session_id), to: Records
  defdelegate exists?(db, session_id), to: Records
  defdelegate set_thread_of(db, session_id, thread_of, deadline), to: Records
  defdelegate labels(db, session_ids), to: Records
  defdelegate update_record(db, session_id, changes, deadline), to: Records
  defdelegate organize_record(db, session_id, changes, deadline), to: Records
  defdelegate reset_read_seq(db, session_id, deadline), to: Records
  defdelegate delete_record(db, session_id, deadline), to: Records
  defdelegate search(db, filters), to: Records
  defdelegate owned(db, limit), to: Records
  defdelegate rows(db, session_ids), to: Records
  defdelegate projects(db), to: Projects
  defdelegate project(db, project_id), to: Projects
  defdelegate put_project(db, project, max, deadline), to: Projects
  defdelegate update_project(db, project_id, changes, deadline), to: Projects
  defdelegate delete_project(db, project_id, deadline), to: Projects
  defdelegate schedules(db, session_id), to: Schedules
  defdelegate schedule(db, id), to: Schedules
  defdelegate put_schedule(db, schedule, per_session, max_total, deadline), to: Schedules
  defdelegate delete_schedule(db, id, deadline), to: Schedules
  defdelegate due(db, now, limit), to: Schedules
  defdelegate update_schedule(db, id, expect, changes, deadline), to: Schedules
  defdelegate put_delivery(db, row, per_pending, per_hour, window_s, now, deadline), to: Schedules
  defdelegate put_subscription(db, row, per_session, max_total, deadline), to: Subscriptions
  defdelegate subscriptions(db, session_id), to: Subscriptions
  defdelegate subscription(db, id), to: Subscriptions
  defdelegate delete_subscription(db, id, deadline), to: Subscriptions
  defdelegate subscription_sent(db, id, at, outcome, deadline), to: Subscriptions

  def peers(db) do
    with {:ok, rows} <- all(db, Tables.select_sql(:peers) <> " ORDER BY kind, name", []) do
      {:ok, Enum.map(rows, &Tables.row(:peers, &1))}
    end
  end

  def peer(db, kind, name) do
    sql = Tables.select_sql(:peers) <> " WHERE kind = ?1 AND name = ?2"

    case one(db, sql, [kind, name]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> {:ok, Tables.row(:peers, row)}
      {:error, _} = error -> error
    end
  end

  def put_peer(db, peer, max, deadline) do
    sql =
      "SELECT count(*), count(*) FILTER (WHERE name = ?2) FROM peers WHERE kind = ?1"

    transaction(db, deadline, fn ->
      with {:ok, [count, taken]} <- one(db, sql, [peer.kind, peer.name]) do
        insert_peer(db, peer, count >= max, taken > 0)
      end
    end)
  end

  defp insert_peer(_db, _peer, true, false), do: {:error, :too_many_peers}

  defp insert_peer(db, peer, _full, _taken) do
    sql = """
    INSERT INTO peers (name, kind, public_key, created_at) VALUES (?1, ?2, ?3, ?4)
    ON CONFLICT (kind, name) DO UPDATE SET
      public_key = excluded.public_key, created_at = excluded.created_at
    """

    run(db, sql, [peer.name, peer.kind, {:blob, peer.public_key}, peer.created_at])
  end

  def delete_peer(db, kind, name, deadline),
    do: delete(db, deadline, "DELETE FROM peers WHERE kind = ?1 AND name = ?2", [kind, name])
end
