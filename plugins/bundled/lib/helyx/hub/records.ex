defmodule Helyx.Hub.Records do
  @moduledoc false

  alias Helyx.Hub.Live, as: HubLive
  alias Helyx.Hub.Rules

  @max_projects 256

  def handle({:record_get, auth, session_id}, _deadline, state) do
    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, state),
         :ok <- Rules.allowed(:read, access, auth.user),
         do: row_view(session_id, auth.user, state)
  end

  def handle({:record_update, auth, session_id, changes}, deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, state),
         :ok <- Rules.allowed(:write, access, auth.user),
         :ok <- mod.update_record(db, session_id, changes, deadline),
         do: row_view(session_id, auth.user, state)
  end

  def handle(
        {:record_organize, auth, session_id, action},
        deadline,
        %{store: mod, db: db} = state
      ) do
    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, state),
         :ok <- Rules.allowed(:write, access, auth.user),
         changes = organize(action, session_id, state),
         :ok <- mod.organize_record(db, session_id, changes, deadline),
         do: row_view(session_id, auth.user, mark_read_synced(state, session_id, action))
  end

  def handle({:record_delete, auth, session_id}, deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state),
         {:ok, access} <- Rules.access(session_id, state),
         :ok <- Rules.allowed(:write, access, auth.user),
         do: mod.delete_record(db, session_id, state.default_owner_id, deadline)
  end

  def handle({:record_search, auth, filters}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state),
         :ok <- own_project(auth.user, filters[:project_id], state),
         {:ok, rows} <- mod.search(db, auth.user, filters, HubLive.pending_ids(state)) do
      {page, more} = Enum.split(rows, filters.limit)
      next = if more != [], do: cursor(List.last(page))

      with {:ok, views} <- views(page, auth.user, state), do: {:ok, views, next}
    end
  end

  def handle({:saved, auth, cwd, cursor, limit}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state) do
      mod.saved(db, auth.user, cwd, cursor, limit + 1, HubLive.pending_ids(state))
    end
  end

  def handle({:newest, auth, cwd}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state),
         {:ok, row} <- mod.newest(db, auth.user, cwd, HubLive.pending_ids(state)),
         do: {:ok, row.session_id}
  end

  def handle({:projects, auth}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state), do: mod.projects(db, auth.user)
  end

  def handle({:project_create, auth, fields}, deadline, %{store: mod, db: db} = state) do
    project = %{
      id: Helyx.Hub.Schedules.new_id(),
      owner: auth.user,
      name: fields.name,
      icon: Map.get(fields, :icon),
      created_at: System.os_time(:second)
    }

    with :ok <- Rules.credential(auth, state),
         :ok <- mod.put_project(db, project, @max_projects, deadline),
         do: {:ok, Map.delete(project, :owner)}
  end

  def handle({:project_update, auth, project_id, changes}, deadline, state) do
    %{store: mod, db: db} = state

    with :ok <- Rules.credential(auth, state),
         :ok <- mod.update_project(db, auth.user, project_id, changes, deadline) |> unknown(),
         do: mod.project(db, auth.user, project_id)
  end

  def handle({:project_delete, auth, project_id}, deadline, %{store: mod, db: db} = state) do
    with :ok <- Rules.credential(auth, state),
         do: mod.delete_project(db, auth.user, project_id, deadline) |> unknown()
  end

  defp organize(:pin, _id, _state), do: %{pinned: true}
  defp organize(:unpin, _id, _state), do: %{pinned: false}
  defp organize({:snooze, at}, _id, _state), do: %{snoozed_until: at}
  defp organize(:unsnooze, _id, _state), do: %{snoozed_until: nil}
  defp organize(:settle, _id, _state), do: %{settled_at: System.os_time(:second)}
  defp organize(:reopen, _id, _state), do: %{settled_at: nil, archived: false, archived_at: nil}

  defp organize(:archive, _id, _state),
    do: %{archived: true, archived_at: System.os_time(:second)}

  defp organize({:mark_read, nil}, id, state), do: read_to(ended_seq(state, id))
  defp organize({:mark_read, seq}, _id, _state), do: %{last_read_seq: seq}

  defp read_to(nil), do: %{}
  defp read_to(seq), do: %{last_read_seq: seq}

  @doc """
  Notes the `seq` of a turn end of a session. The seq counts again in each session
  instance, so the first turn end that the Hub sees of an instance resets the read mark.
  If the reset fails, the entry stays `:pending` so `unread` remains true and the next
  turn end retries the reset.
  """
  def turn_end(state, session_id, instance_id, seq, deadline) do
    entry =
      case Map.get(state.ends, session_id) do
        {:ok, ^instance_id, _seq} ->
          {:ok, instance_id, seq}

        _new_or_pending ->
          status =
            case state.store.reset_read_seq(state.db, session_id, deadline) do
              :ok -> :ok
              _error -> :pending
            end

          {status, instance_id, seq}
      end

    %{state | ends: Map.put(state.ends, session_id, entry)}
  end

  @doc false
  def mark_read_synced(state, session_id, {:mark_read, _}) do
    case Map.get(Map.get(state, :ends, %{}), session_id) do
      {:pending, instance_id, seq} ->
        %{state | ends: Map.put(state.ends, session_id, {:ok, instance_id, seq})}

      _other ->
        state
    end
  end

  def mark_read_synced(state, _session_id, _action), do: state

  defp ended_seq(state, session_id) do
    case Map.get(Map.get(state, :ends, %{}), session_id) do
      {_status, _instance_id, seq} -> seq
      nil -> nil
    end
  end

  defp unread?(state, row) do
    case Map.get(Map.get(state, :ends, %{}), row.session_id) do
      {:pending, _instance_id, seq} -> seq > 0
      {:ok, _instance_id, seq} -> seq > row.last_read_seq
      nil -> false
    end
  end

  defp unknown({:error, :not_found}), do: {:error, :unknown_project}
  defp unknown(other), do: other

  defp own_project(_user, nil, _state), do: :ok

  defp own_project(user, project_id, %{store: mod, db: db}) do
    case mod.project(db, user, project_id) do
      {:ok, _project} -> :ok
      error -> unknown(error)
    end
  end

  defp cursor(row), do: "#{row.updated_at}:#{row.session_id}"

  defp row_view(session_id, user, %{store: mod, db: db} = state) do
    case mod.record(db, session_id) do
      {:ok, row} -> with {:ok, [view]} <- views([row], user, state), do: {:ok, view}
      {:error, :not_found} -> {:error, :session_not_found}
      error -> error
    end
  end

  # Expose `project` only to the record's owner; `status`, `inbox`, and `unread` are derived.
  @doc false
  def views(rows, user, %{store: mod, db: db} = state) do
    with {:ok, labels} <- mod.labels(db, Enum.map(rows, & &1.session_id)),
         {:ok, users} <- mod.users(db) do
      names = Map.new(users, &{&1.id, &1.name})

      {:ok,
       Enum.map(rows, fn row ->
         status = HubLive.status(state, row.session_id)

         %{
           session: row.session_id,
           owner: %{id: row.owner, name: Map.fetch!(names, row.owner)},
           project: if(row.owner == user, do: row.project_id),
           title: row.title,
           labels: Map.get(labels, row.session_id, []),
           visibility: row.visibility,
           archived: row.archived,
           created_at: row.created_at,
           updated_at: row.updated_at,
           cwd: row.cwd,
           model: row.model,
           prompt: row.prompt,
           active_at: row.active_at,
           parent: parent_link(row),
           status: status,
           pinned: row.pinned,
           snoozed_until: row.snoozed_until,
           settled_at: row.settled_at,
           archived_at: row.archived_at,
           last_read_seq: row.last_read_seq,
           inbox: inbox(row, status),
           unread: unread?(state, row)
         }
       end)}
    end
  end

  @doc false
  def view(row, user, state) do
    with {:ok, [view]} <- views([row], user, state), do: {:ok, view}
  end

  @doc false
  def wire(view) do
    %{
      "session" => view.session,
      "owner" => %{"id" => view.owner.id, "name" => view.owner.name},
      "project" => view.project,
      "title" => view.title,
      "labels" => view.labels,
      "visibility" => view.visibility,
      "archived" => view.archived,
      "created_at" => view.created_at,
      "updated_at" => view.updated_at,
      "cwd" => view.cwd,
      "model" => view.model,
      "prompt" => view.prompt,
      "active_at" => view.active_at,
      "parent" => wire_parent(view.parent),
      "status" => view.status,
      "pinned" => view.pinned,
      "snoozed_until" => view.snoozed_until,
      "settled_at" => view.settled_at,
      "archived_at" => view.archived_at,
      "last_read_seq" => view.last_read_seq,
      "inbox" => view.inbox,
      "unread" => view.unread
    }
  end

  # Live work outranks a settle, so a settled session that runs again shows as working.
  defp inbox(%{archived: true}, _status), do: "archived"
  defp inbox(_row, "waiting"), do: "waiting"
  defp inbox(_row, "running"), do: "working"
  defp inbox(%{settled_at: at}, _status) when at != nil, do: "settled"
  defp inbox(_row, _status), do: "active"

  defp wire_parent(nil), do: nil
  defp wire_parent({session, kind}), do: %{"session" => session, "kind" => kind}

  defp parent_link(%{parent_id: nil}), do: nil
  defp parent_link(%{parent_id: id, parent_kind: kind}), do: {id, kind}
end
