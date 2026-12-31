defmodule Helyx.Hub.Store.SQLite do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Helyx.DB
  alias Helyx.Hub.Store.SQLite.{Projects, Records, Schedules, Schema, Subscriptions, Tables}

  @version Schema.version()
  @hub_tables ~w(projects records labels subscriptions peers schedules)

  # Initializes Hub's tables, installs the `sessions` insert trigger, and backfills
  # pre-existing sessions in one writer transaction on Core's shared `Helyx.Store`.
  def init(store) do
    case DB.ensure_schema(
           store,
           "hub",
           @hub_tables,
           @version,
           Schema.sql(),
           &sync_sessions_in_tx/1
         ) do
      :ok -> :ok
      {:error, {:version, n}} -> {:error, {:store_version, n}}
      {:error, {:missing_tables, _}} -> {:error, {:store_version, @version}}
      {:error, reason} -> {:error, if(DB.busy_error?(reason), do: :busy, else: :failed)}
    end
  end

  defp sync_sessions_in_tx(conn) do
    with :ok <- exec(conn, Schema.session_trigger_sql()) do
      run(
        conn,
        "INSERT OR IGNORE INTO records (session_id, updated_at) " <>
          "SELECT s.id, s.created_at FROM sessions s " <>
          "WHERE NOT EXISTS (SELECT 1 FROM records r WHERE r.session_id = s.id)",
        []
      )
    end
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

    transaction(db, deadline, fn conn ->
      with {:ok, [count, taken]} <- one(conn, sql, [peer.kind, peer.name]) do
        insert_peer(conn, peer, count >= max, taken > 0)
      end
    end)
  end

  defp insert_peer(_conn, _peer, true, false), do: {:error, :too_many_peers}

  defp insert_peer(conn, peer, _full, _taken) do
    sql = """
    INSERT INTO peers (name, kind, public_key, created_at) VALUES (?1, ?2, ?3, ?4)
    ON CONFLICT (kind, name) DO UPDATE SET
      public_key = excluded.public_key, created_at = excluded.created_at
    """

    run(conn, sql, [peer.name, peer.kind, {:blob, peer.public_key}, peer.created_at])
  end

  def delete_peer(db, kind, name, deadline),
    do: delete(db, deadline, "DELETE FROM peers WHERE kind = ?1 AND name = ?2", [kind, name])
end
