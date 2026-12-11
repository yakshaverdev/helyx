defmodule Helyx.Hub.Store.SQLite.Schedules do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Helyx.Hub.Store.SQLite.Tables

  @select Tables.select_sql(:schedules)

  @state ~w(at run delivery_id due_at next_try_at last_at last_outcome)a
  @prune_windows 2

  defp row(values), do: Tables.row(:schedules, values)

  def schedules(db, owner, session_id) do
    {where, args} =
      if session_id,
        do: {"owner = ?1 AND session_id = ?2 AND subscription_id IS NULL", [owner, session_id]},
        else: {"owner = ?1 AND subscription_id IS NULL", [owner]}

    with {:ok, rows} <- all(db, "#{@select} WHERE #{where} ORDER BY created_at, id", args),
         do: {:ok, Enum.map(rows, &row/1)}
  end

  def schedule(db, id) do
    case one(db, "#{@select} WHERE id = ?1", [id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, values} -> {:ok, row(values)}
      {:error, _} = error -> error
    end
  end

  # Count the owner's rows plus any pending rows left by a prior owner.
  def put_schedule(db, schedule, per_session, per_user, deadline) do
    sql =
      "SELECT count(*) FILTER (WHERE session_id = ?1 AND (owner = ?2 OR delivery_id IS NOT NULL)), " <>
        "count(*) FILTER (WHERE owner = ?2) FROM schedules " <>
        "WHERE subscription_id IS NULL AND (session_id = ?1 OR owner = ?2)"

    transaction(db, deadline, fn ->
      with {:ok, [session, user]} <- one(db, sql, [schedule.session_id, schedule.owner]),
           do: insert(db, schedule, session < per_session and user < per_user)
    end)
  end

  def put_delivery(db, row, per_pending, per_hour, window_s, now, deadline) do
    prune =
      "DELETE FROM schedules WHERE subscription_id = ?1 AND delivery_id IS NULL " <>
        "AND created_at <= ?2"

    count =
      "SELECT count(*) FILTER (WHERE last_outcome IS NULL OR last_outcome = 'unconfirmed'), " <>
        "count(*) FILTER (WHERE created_at > ?2) FROM schedules WHERE subscription_id = ?1"

    transaction(db, deadline, fn ->
      with :ok <- run(db, prune, [row.subscription_id, now - @prune_windows * window_s]),
           {:ok, [pending, recent]} <-
             one(db, count, [row.subscription_id, now - window_s]),
           do: delivery(db, row, pending < per_pending, recent < per_hour)
    end)
  end

  defp delivery(_db, _row, false = _pending?, _recent?), do: {:error, :too_many_pending}
  defp delivery(_db, _row, true, false = _recent?), do: {:error, :rate_limited}
  defp delivery(db, row, true, true), do: insert(db, row, true)

  defp insert(_db, _schedule, false = _room), do: {:error, :too_many_schedules}

  # A delivery of a subscription has no local rule, so its rule columns are NULL.
  defp insert(db, schedule, true),
    do:
      run(
        db,
        Tables.insert(:schedules),
        Enum.map(Tables.columns(:schedules), &Tables.stored(&1, Map.get(schedule, &1)))
      )

  def delete_schedule(db, owner, id, deadline) do
    sql = "DELETE FROM schedules WHERE id = ?1 AND owner = ?2 AND subscription_id IS NULL"
    delete(db, deadline, sql, [id, owner])
  end

  def due(db, now, limit) do
    sql = "#{@select} WHERE next_try_at <= ?1 ORDER BY next_try_at, id LIMIT ?2"
    with {:ok, rows} <- all(db, sql, [now, limit]), do: {:ok, Enum.map(rows, &row/1)}
  end

  # Conditional update using `IS` so NULLs compare equal; 0 rows affected returns `:stale`.
  def update_schedule(db, id, expect, changes, deadline) do
    sets = for {key, value} <- changes, key in @state, do: {"#{key} = ?", value}
    checks = for {key, value} <- expect, key in @state, do: {"#{key} IS ?", value}
    true = map_size(changes) == length(sets) and map_size(expect) == length(checks)

    sql =
      "UPDATE schedules SET #{Enum.map_join(sets, ", ", &elem(&1, 0))} WHERE id = ?" <>
        Enum.map_join(checks, &" AND #{elem(&1, 0)}")

    args = Enum.map(sets, &elem(&1, 1)) ++ [id] ++ Enum.map(checks, &elem(&1, 1))

    transaction(db, deadline, fn ->
      with :ok <- run(db, sql, args), do: stale(changed(db))
    end)
  end

  defp stale({:error, :not_found}), do: {:error, :stale}
  defp stale(other), do: other
end
