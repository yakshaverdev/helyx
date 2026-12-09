defmodule Helyx.Hub.Schedules do
  @moduledoc false

  alias Helyx.Hub.Rules

  @per_session 16
  @per_user 256

  def handle({:schedule_create, auth, session_id, exists?, fields}, deadline, state) do
    %{store: mod, db: db} = state

    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, exists?, state),
         :ok <- Rules.allowed(:write, access, auth.user) do
      row = %{
        id: new_id(),
        owner: auth.user,
        session_id: session_id,
        prompt: fields.prompt,
        at: fields.at,
        every: fields.every,
        run: 0,
        delivery_id: new_id(),
        due_at: fields.at,
        next_try_at: fields.at,
        last_at: nil,
        last_outcome: nil,
        created_at: System.os_time(:second),
        subscription_id: nil
      }

      with :ok <- mod.put_schedule(db, row, @per_session, @per_user, deadline), do: {:ok, row}
    end
  end

  def handle({:schedule_list, auth, nil, _exists?}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state), do: mod.schedules(db, auth.user, nil)
  end

  def handle({:schedule_list, auth, session_id, exists?}, _deadline, state) do
    %{store: mod, db: db} = state

    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, exists?, state),
         :ok <- Rules.allowed(:read, access, auth.user),
         do: mod.schedules(db, auth.user, session_id)
  end

  def handle({:schedule_delete, auth, id}, deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state) do
      case mod.delete_schedule(db, auth.user, id, deadline) do
        {:error, :not_found} -> {:error, :unknown_schedule}
        other -> other
      end
    end
  end

  def view(row) do
    %{
      id: row.id,
      session: row.session_id,
      at: row.at,
      every: row.every,
      prompt: row.prompt,
      pending: row.delivery_id != nil,
      last_at: row.last_at,
      last_outcome: row.last_outcome
    }
  end

  def new_id, do: Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
end
