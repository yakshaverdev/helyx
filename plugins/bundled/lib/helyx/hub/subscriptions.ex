defmodule Helyx.Hub.Subscriptions do
  @moduledoc false

  alias Helyx.Hub.Store.SQLite

  @per_session 16
  @max_total 256

  def handle({:subscription_create, session_id, fields}, deadline, %{db: db}) do
    with :ok <- session_exists(db, session_id) do
      row = %{
        id: Helyx.Hub.Schedules.new_id(),
        session_id: session_id,
        template: fields.template,
        label: fields.label,
        secret: secret(),
        created_at: System.os_time(:second),
        last_at: nil,
        last_outcome: nil
      }

      with :ok <- SQLite.put_subscription(db, row, @per_session, @max_total, deadline),
           do: {:ok, Map.put(row, :pending, false)}
    end
  end

  def handle({:subscription_list, nil}, _deadline, %{db: db}),
    do: SQLite.subscriptions(db, nil)

  def handle({:subscription_list, session_id}, _deadline, %{db: db}) do
    with :ok <- session_exists(db, session_id), do: SQLite.subscriptions(db, session_id)
  end

  def handle({:subscription_delete, id}, deadline, %{db: db}) do
    case SQLite.delete_subscription(db, id, deadline) do
      {:error, :not_found} -> {:error, :unknown_subscription}
      other -> other
    end
  end

  defp session_exists(db, session_id) do
    case SQLite.exists?(db, session_id) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :session_not_found}
      error -> error
    end
  end

  # Never expose the signing secret in views.
  def view(row) do
    %{
      id: row.id,
      session: row.session_id,
      label: row.label,
      template: row.template,
      created_at: row.created_at,
      pending: row.pending,
      last_at: row.last_at,
      last_outcome: row.last_outcome
    }
  end

  def path(row), do: "/hooks/" <> row.id

  defp secret, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
end
