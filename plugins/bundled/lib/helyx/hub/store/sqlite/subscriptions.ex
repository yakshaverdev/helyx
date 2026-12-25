defmodule Helyx.Hub.Store.SQLite.Subscriptions do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Helyx.Hub.Store.SQLite.Tables

  @select """
  SELECT #{Tables.select(:subscriptions, "s.")},
         EXISTS (
           SELECT 1 FROM schedules d
           WHERE d.subscription_id = s.id AND d.delivery_id IS NOT NULL
         )
  FROM subscriptions s
  """

  defp row(values), do: Tables.row(:subscriptions, values)

  def subscriptions(db, session_id) do
    {where, args} =
      if session_id,
        do: {"WHERE s.session_id = ?1", [session_id]},
        else: {"", []}

    sql = @select <> where <> " ORDER BY s.created_at, s.id"

    with {:ok, rows} <- all(db, sql, args), do: {:ok, Enum.map(rows, &pending/1)}
  end

  def subscription(db, id) do
    case one(db, @select <> " WHERE s.id = ?1", [id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, values} -> {:ok, pending(values)}
      {:error, _} = error -> error
    end
  end

  defp pending(values) do
    {_row, [pending]} = Enum.split(values, length(Tables.columns(:subscriptions)))
    Map.put(row(values), :pending, pending == 1)
  end

  def put_subscription(db, subscription, per_session, max_total, deadline) do
    sql =
      "SELECT count(*) FILTER (WHERE session_id = ?1), count(*) FROM subscriptions"

    transaction(db, deadline, fn conn ->
      with {:ok, [session, total]} <- one(conn, sql, [subscription.session_id]),
           do: insert(conn, subscription, session < per_session and total < max_total)
    end)
  end

  defp insert(_db, _subscription, false = _room), do: {:error, :too_many_event_subscriptions}

  defp insert(db, subscription, true) do
    run(
      db,
      Tables.insert(:subscriptions),
      Enum.map(Tables.columns(:subscriptions), &Map.fetch!(subscription, &1))
    )
  end

  def delete_subscription(db, id, deadline),
    do: delete(db, deadline, "DELETE FROM subscriptions WHERE id = ?1", [id])

  # Keep `refused` sticky so the webhook endpoint stays inactive until deleted.
  def subscription_sent(db, id, at, outcome, deadline) do
    transaction(db, deadline, fn conn ->
      run(
        conn,
        "UPDATE subscriptions SET last_at = ?2, last_outcome = ?3 " <>
          "WHERE id = ?1 AND (last_outcome IS NULL OR last_outcome != 'refused')",
        [id, at, outcome]
      )
    end)
  end
end
