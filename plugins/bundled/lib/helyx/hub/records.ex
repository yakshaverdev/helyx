defmodule Helyx.Hub.Records do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.Live, as: HubLive
  alias Helyx.Hub.RecordFeed
  alias Helyx.Hub.Store.SQLite

  @max_projects 256

  def get(config, session_id, until \\ :infinity) do
    case read_record_and_labels(config.db, session_id) do
      {:ok, row, labels} ->
        with {:ok, overlay} <-
               RecordFeed.overlay(Hub.record_feed(config.hub), [session_id], until) do
          {:ok, build_view(row, labels, Map.fetch!(overlay, session_id))}
        end

      {:error, :not_found} ->
        {:error, :session_not_found}

      error ->
        error
    end
  end

  defp read_record_and_labels(db, session_id) do
    SQLite.Query.read_transaction(db, fn conn ->
      with {:ok, row} <- SQLite.record(conn, session_id),
           {:ok, labels} <- SQLite.labels(conn, [session_id]) do
        {:ok, row, labels}
      end
    end)
  end

  def update(config, session_id, changes, until \\ :infinity) do
    RecordFeed.update(Hub.record_feed(config.hub), session_id, changes, until)
  end

  def organize(config, session_id, action, until \\ :infinity) do
    RecordFeed.organize(Hub.record_feed(config.hub), session_id, action, until)
  end

  def delete(config, session_id, until \\ :infinity) do
    RecordFeed.delete(Hub.record_feed(config.hub), session_id, until)
  end

  def set_thread_of(config, session_id, thread_of, until \\ :infinity) do
    RecordFeed.set_thread_of(Hub.record_feed(config.hub), session_id, thread_of, until)
  end

  def search(config, filters, until \\ :infinity) do
    with {:ok, page, next, labels} <- read_search_snapshot(config.db, filters) do
      attach_overlay(page, next, labels, config, until)
    end
  end

  defp read_search_snapshot(db, filters) do
    SQLite.Query.read_transaction(db, &do_read_search_snapshot(&1, filters))
  end

  defp do_read_search_snapshot(conn, filters) do
    with :ok <- project_exists(filters[:project_id], conn),
         {:ok, rows} <- SQLite.search(conn, filters),
         {page, more} = Enum.split(rows, filters.limit),
         {:ok, labels} <- SQLite.labels(conn, Enum.map(page, & &1.session_id)) do
      next = if more != [], do: cursor(List.last(page))
      {:ok, page, next, labels}
    end
  end

  defp attach_overlay([], next, _labels, _config, _until), do: {:ok, [], next}

  defp attach_overlay(page, next, labels, config, until) do
    ids = Enum.map(page, & &1.session_id)

    with {:ok, overlay} <- RecordFeed.overlay(Hub.record_feed(config.hub), ids, until) do
      {:ok, Enum.map(page, &build_view(&1, labels, Map.fetch!(overlay, &1.session_id))), next}
    end
  end

  def projects(config), do: SQLite.projects(config.db)

  def project_create(config, fields, until \\ :infinity) do
    project = %{
      id: Helyx.Hub.Schedules.new_id(),
      name: fields.name,
      icon: Map.get(fields, :icon),
      created_at: System.os_time(:second)
    }

    with :ok <- SQLite.put_project(config.db, project, @max_projects, Hub.deadline(until)),
         do: {:ok, project}
  end

  def project_update(config, project_id, changes, until \\ :infinity) do
    SQLite.update_project(config.db, project_id, changes, Hub.deadline(until)) |> unknown()
  end

  def project_delete(config, project_id, until \\ :infinity) do
    RecordFeed.project_delete(Hub.record_feed(config.hub), project_id, until)
  end

  @doc false
  def organize_changes(:pin), do: %{pinned: true}
  def organize_changes(:unpin), do: %{pinned: false}
  def organize_changes({:snooze, at}), do: %{snoozed_until: at}
  def organize_changes(:unsnooze), do: %{snoozed_until: nil}
  def organize_changes(:settle), do: %{settled_at: System.os_time(:second)}
  def organize_changes(:reopen), do: %{settled_at: nil, archived: false, archived_at: nil}
  def organize_changes(:archive), do: %{archived: true, archived_at: System.os_time(:second)}

  @doc false
  def mark_read_changes(state, session_id, nil) do
    case Map.get(Map.get(state, :ends, %{}), session_id) do
      {_status, _instance_id, seq} -> %{last_read_seq: seq}
      nil -> %{}
    end
  end

  def mark_read_changes(_state, _session_id, seq), do: %{last_read_seq: seq}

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
            case SQLite.reset_read_seq(state.db, session_id, deadline) do
              :ok -> :ok
              _error -> :pending
            end

          {status, instance_id, seq}
      end

    %{state | ends: Map.put(state.ends, session_id, entry)}
  end

  @doc false
  def mark_read_synced(state, session_id) do
    case Map.get(Map.get(state, :ends, %{}), session_id) do
      {:pending, instance_id, seq} ->
        %{state | ends: Map.put(state.ends, session_id, {:ok, instance_id, seq})}

      _other ->
        state
    end
  end

  defp unread?(end_entry, row) do
    case end_entry do
      {:pending, _instance_id, seq} -> seq > 0
      {:ok, _instance_id, seq} -> seq > row.last_read_seq
      nil -> false
    end
  end

  defp unknown({:error, :not_found}), do: {:error, :unknown_project}
  defp unknown(other), do: other

  defp project_exists(nil, _db), do: :ok

  defp project_exists(project_id, db) do
    case SQLite.project(db, project_id) do
      {:ok, _project} -> :ok
      error -> unknown(error)
    end
  end

  defp cursor(row), do: "#{row.updated_at}:#{row.session_id}"

  @doc false
  def views_for_state(rows, conn, state) do
    ids = Enum.map(rows, & &1.session_id)
    ends = Map.get(state, :ends, %{})

    with {:ok, labels} <- SQLite.labels(conn, ids) do
      {:ok,
       Enum.map(rows, fn row ->
         entry = %{
           status: HubLive.status(state, row.session_id),
           ends: Map.get(ends, row.session_id)
         }

         build_view(row, labels, entry)
       end)}
    end
  end

  defp build_view(row, labels, %{status: status, ends: end_entry}) do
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
      unread: unread?(end_entry, row)
    }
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

  defp inbox(%{archived: true}, _status), do: "archived"
  defp inbox(_row, "waiting"), do: "waiting"
  defp inbox(_row, "running"), do: "working"
  defp inbox(%{settled_at: at}, _status) when is_integer(at), do: "settled"
  defp inbox(_row, _status), do: "active"

  defp parent_link(%{parent_id: nil}), do: nil
  defp parent_link(%{parent_id: id, parent_kind: kind}), do: {id, kind}

  defp wire_parent(nil), do: nil
  defp wire_parent({session, kind}), do: %{"session" => session, "kind" => kind}
end
