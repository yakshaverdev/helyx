defmodule Helyx.Hub.Subscriptions do
  @moduledoc false

  alias Helyx.Hub.Rules

  @per_session 16
  @per_user 256

  def handle({:subscription_create, auth, session_id, exists?, fields}, deadline, state) do
    %{store: mod, db: db} = state

    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, exists?, state),
         :ok <- Rules.allowed(:write, access, auth.user) do
      row = %{
        id: Helyx.Hub.Schedules.new_id(),
        owner: auth.user,
        session_id: session_id,
        template: fields.template,
        label: fields.label,
        secret: secret(),
        created_at: System.os_time(:second),
        last_at: nil,
        last_outcome: nil,
        token_id: auth.token || ""
      }

      with :ok <- mod.put_subscription(db, row, @per_session, @per_user, deadline),
           do: {:ok, Map.put(row, :pending, false)}
    end
  end

  def handle({:subscription_list, auth, nil, _exists?}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state), do: mod.subscriptions(db, auth.user, nil)
  end

  def handle({:subscription_list, auth, session_id, exists?}, _deadline, state) do
    %{store: mod, db: db} = state

    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, exists?, state),
         :ok <- Rules.allowed(:read, access, auth.user),
         do: mod.subscriptions(db, auth.user, session_id)
  end

  def handle({:subscription_delete, auth, id}, deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state) do
      case mod.delete_subscription(db, auth.user, id, deadline) do
        {:error, :not_found} -> {:error, :unknown_subscription}
        other -> other
      end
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
