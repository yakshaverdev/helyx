defmodule Helyx.Hub.Subscriptions do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.Store.SQLite
  alias Helyx.Hub.Wake

  @per_session 16
  @max_total 256

  def create(config, session_id, fields, until \\ :infinity) do
    with :ok <- session_exists(config.db, session_id) do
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

      with :ok <-
             SQLite.put_subscription(
               config.db,
               row,
               @per_session,
               @max_total,
               Hub.deadline(until)
             ),
           do: {:ok, Map.put(row, :pending, false)}
    end
  end

  def list(config, nil), do: SQLite.subscriptions(config.db, nil)

  def list(config, session_id) do
    with :ok <- session_exists(config.db, session_id),
         do: SQLite.subscriptions(config.db, session_id)
  end

  def delete(config, id, until \\ :infinity) do
    Wake.delete(config.hub, :subscription, id, until)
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
