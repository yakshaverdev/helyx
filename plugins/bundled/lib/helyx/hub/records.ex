defmodule Helyx.Hub.Records do
  @moduledoc false

  alias Helyx.Hub.Live, as: HubLive

  @max_projects 256

  def handle({:record_get, session_id}, _deadline, state), do: row_view(session_id, state)

  def handle({:record_update, session_id, changes}, deadline, %{store: mod, db: db} = state) do
    with :ok <- mod.update_record(db, session_id, changes, deadline) |> missing(),
         do: row_view(session_id, state)
  end

  def handle({:record_organize, session_id, action}, deadline, %{store: mod, db: db} = state) do
    changes = organize(action, session_id, state)

    with :ok <- mod.organize_record(db, session_id, changes, deadline) |> missing(),
         do: row_view(session_id, mark_read_synced(state, session_id, action))
  end

  def handle({:record_delete, session_id}, deadline, %{store: mod, db: db}) do
    mod.delete_record(db, session_id, deadline) |> missing()
  end

  def handle({:record_search, filters}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- project_exists(filters[:project_id], state),
         {:ok, rows} <- mod.search(db, filters) do
      {page, more} = Enum.split(rows, filters.limit)
      next = if more != [], do: cursor(List.last(page))

      with {:ok, views} <- views(page, state), do: {:ok, views, next}
    end
  end

  def handle(:projects, _deadline, %{store: mod, db: db}), do: mod.projects(db)

  def handle({:project_create, fields}, deadline, %{store: mod, db: db}) do
    project = %{
      id: Helyx.Hub.Schedules.new_id(),
      name: fields.name,
      icon: Map.get(fields, :icon),
      created_at: System.os_time(:second)
    }

    with :ok <- mod.put_project(db, project, @max_projects, deadline), do: {:ok, project}
  end

  def handle({:project_update, project_id, changes}, deadline, %{store: mod, db: db}) do
    with :ok <- mod.update_project(db, project_id, changes, deadline) |> unknown(),
         do: mod.project(db, project_id)
  end

  def handle({:project_delete, project_id}, deadline, %{store: mod, db: db}) do
    mod.delete_project(db, project_id, deadline) |> unknown()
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

  defp missing({:error, :not_found}), do: {:error, :session_not_found}
  defp missing(other), do: other

  defp unknown({:error, :not_found}), do: {:error, :unknown_project}
  defp unknown(other), do: other

  defp project_exists(nil, _state), do: :ok

  defp project_exists(project_id, %{store: mod, db: db}) do
    case mod.project(db, project_id) do
      {:ok, _project} -> :ok
      error -> unknown(error)
    end
  end

  defp cursor(row), do: "#{row.updated_at}:#{row.session_id}"

  defp row_view(session_id, %{store: mod, db: db} = state) do
    case mod.record(db, session_id) do
      {:ok, row} -> with {:ok, [view]} <- views([row], state), do: {:ok, view}
      {:error, :not_found} -> {:error, :session_not_found}
      error -> error
    end
  end

  @doc false
  def views(rows, %{store: mod, db: db} = state) do
    with {:ok, labels} <- mod.labels(db, Enum.map(rows, & &1.session_id)) do
      {:ok,
       Enum.map(rows, fn row ->
         status = HubLive.status(state, row.session_id)

         %{
           session: row.session_id,
           project: row.project_id,
           title: row.title,
           labels: Map.get(labels, row.session_id, []),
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
  def view(row, state) do
    with {:ok, [view]} <- views([row], state), do: {:ok, view}
  end

  @doc false
  def wire(view) do
    %{
      "session" => view.session,
      "project" => view.project,
      "title" => view.title,
      "labels" => view.labels,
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
