defmodule Helyx.Hub.Store.SQLite.Records do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Exqlite.Sqlite3
  alias Helyx.Hub.Params
  alias Helyx.Hub.Store.SQLite.{Projects, Tables}

  # Strict 1:1 join between Hub's metadata table `records` and Core's `sessions` table.
  @select_cols """
    s.id,
    r.project_id,
    r.title,
    s.cwd,
    s.model,
    CASE WHEN s.prompt IS NULL OR s.prompt = '' THEN '' ELSE substr(CAST(s.prompt AS BLOB), 1, 1024) END,
    s.updated_at,
    r.archived,
    s.created_at,
    r.updated_at,
    COALESCE(r.thread_of, s.parent_session_id),
    CASE
      WHEN r.thread_of IS NOT NULL THEN 'thread'
      WHEN s.parent_session_id IS NOT NULL THEN 'child'
      ELSE NULL
    END,
    r.pinned,
    r.snoozed_until,
    r.settled_at,
    r.archived_at,
    r.last_read_seq
  """

  @select "SELECT #{@select_cols} FROM records r JOIN sessions s ON s.id = r.session_id"
  @from_sessions "FROM sessions s CROSS JOIN records r ON r.session_id = s.id"

  @reset_cols """
  project_id = NULL, title = '', archived = 0,
  updated_at = (SELECT created_at FROM sessions WHERE id = records.session_id),
  pinned = 0, snoozed_until = NULL, settled_at = NULL, archived_at = NULL, last_read_seq = 0
  """

  def record(db, session_id) do
    case one(db, @select <> " WHERE r.session_id = ?1", [session_id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, values} -> {:ok, row(values)}
      {:error, _} = error -> error
    end
  end

  def exists?(db, session_id) do
    case one(db, "SELECT 1 FROM records WHERE session_id = ?1", [session_id]) do
      {:ok, [1]} -> {:ok, true}
      {:ok, nil} -> {:ok, false}
      {:error, _} = error -> error
    end
  end

  def set_thread_of(db, session_id, thread_of, deadline) do
    transaction(db, deadline, fn ->
      case exists?(db, session_id) do
        {:ok, true} ->
          run(
            db,
            "UPDATE records SET thread_of = COALESCE(?2, thread_of) WHERE session_id = ?1",
            [session_id, thread_of]
          )

        {:ok, false} ->
          insert_thread_of(db, session_id, thread_of)

        error ->
          error
      end
    end)
  end

  defp insert_thread_of(db, session_id, thread_of) do
    sql =
      "INSERT INTO records (session_id, updated_at, thread_of) " <>
        "SELECT id, created_at, ?2 FROM sessions WHERE id = ?1"

    with :ok <- run(db, sql, [session_id, thread_of]),
         {:ok, n} <- Sqlite3.changes(db.db) do
      if n > 0, do: :ok, else: {:error, :not_found}
    end
  end

  defp row(values) do
    map = Tables.row(:records, values)
    %{map | prompt: Params.cut(map.prompt)}
  end

  def labels(_db, []), do: {:ok, %{}}

  def labels(db, session_ids) do
    sql =
      "SELECT session_id, label FROM labels WHERE session_id IN (#{marks(session_ids)}) " <>
        "ORDER BY label"

    with {:ok, rows} <- all(db, sql, session_ids) do
      {:ok, Enum.group_by(rows, &hd/1, &List.last/1)}
    end
  end

  def update_record(db, session_id, changes, deadline) do
    transaction(db, deadline, fn ->
      with :ok <- check_exists(db, session_id),
           :ok <- project_exists(db, Map.get(changes, :project_id)),
           :ok <- set(db, session_id, changes),
           do: set_labels(db, session_id, Map.get(changes, :labels))
    end)
  end

  defp check_exists(db, session_id) do
    case exists?(db, session_id) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :not_found}
      error -> error
    end
  end

  defp project_exists(_db, nil), do: :ok

  defp project_exists(db, project_id) do
    case Projects.project(db, project_id) do
      {:ok, _project} -> :ok
      {:error, :not_found} -> {:error, :unknown_project}
      error -> error
    end
  end

  @fields ~w(title archived archived_at project_id)a

  defp set(db, session_id, changes) do
    now = System.os_time(:second)
    changes = archived_at(changes, now)
    sets = for key <- @fields, Map.has_key?(changes, key), do: {key, value(key, changes[key])}
    columns = Enum.map_join(sets, fn {key, _} -> ", #{key} = ?" end)
    sql = "UPDATE records SET updated_at = ?#{columns} WHERE session_id = ?"
    run(db, sql, [now | Enum.map(sets, &elem(&1, 1))] ++ [session_id])
  end

  defp archived_at(%{archived: true} = changes, now), do: Map.put(changes, :archived_at, now)
  defp archived_at(%{archived: false} = changes, _now), do: Map.put(changes, :archived_at, nil)
  defp archived_at(changes, _now), do: changes

  @inbox ~w(pinned snoozed_until settled_at archived archived_at last_read_seq)a

  # Inbox triage leaves `updated_at` alone, so it does not reorder a search.
  def organize_record(db, session_id, changes, deadline) do
    sets = for key <- @inbox, Map.has_key?(changes, key), do: {key, value(key, changes[key])}
    transaction(db, deadline, fn -> organize(db, session_id, sets) end)
  end

  defp organize(db, session_id, []), do: check_exists(db, session_id)

  defp organize(db, session_id, sets) do
    columns = Enum.map_join(sets, ", ", fn {key, _} -> "#{key} = ?" end)
    sql = "UPDATE records SET #{columns} WHERE session_id = ?"

    with :ok <- run(db, sql, Enum.map(sets, &elem(&1, 1)) ++ [session_id]),
         {:ok, n} <- Sqlite3.changes(db.db) do
      if n > 0, do: :ok, else: {:error, :not_found}
    end
  end

  def reset_read_seq(db, session_id, deadline) do
    transaction(db, deadline, fn ->
      run(
        db,
        "UPDATE records SET last_read_seq = 0 WHERE session_id = ?1 AND last_read_seq != 0",
        [session_id]
      )
    end)
  end

  defp value(key, flag) when key in [:archived, :pinned], do: if(flag, do: 1, else: 0)
  defp value(_key, value), do: value

  defp set_labels(_db, _session_id, nil), do: :ok

  defp set_labels(db, session_id, labels) do
    with :ok <- run(db, "DELETE FROM labels WHERE session_id = ?", [session_id]),
         do: insert_labels(db, session_id, labels)
  end

  defp insert_labels(_db, _session_id, []), do: :ok

  defp insert_labels(db, session_id, labels) do
    values = Enum.map_join(labels, ", ", fn _ -> "(?, ?)" end)
    args = Enum.flat_map(labels, &[session_id, &1])
    run(db, "INSERT INTO labels (session_id, label) VALUES #{values}", args)
  end

  # Resets Hub metadata and labels while preserving the 1:1 row.
  def delete_record(db, session_id, deadline),
    do: transaction(db, deadline, fn -> reset_record(db, session_id) end)

  defp reset_record(db, session_id) do
    sql = "UPDATE records SET #{@reset_cols}, thread_of = NULL WHERE session_id = ?1"

    with :ok <- run(db, "DELETE FROM labels WHERE session_id = ?1", [session_id]),
         :ok <- run(db, sql, [session_id]),
         {:ok, n} <- Sqlite3.changes(db.db) do
      if n > 0, do: :ok, else: {:error, :not_found}
    end
  end

  def search(db, filters) do
    clauses =
      Enum.reject(
        [
          query(filters[:query]),
          archived(filters[:archived]),
          project(filters[:project_id]),
          after_(filters[:after])
          | Enum.map(Map.get(filters, :labels, []), &label/1)
        ],
        &is_nil/1
      )

    where =
      case clauses do
        [] -> ""
        list -> " WHERE #{Enum.map_join(list, " AND ", &elem(&1, 0))}"
      end

    sql =
      @select <>
        where <>
        " ORDER BY r.updated_at DESC, r.session_id ASC LIMIT ?"

    args = Enum.flat_map(clauses, &elem(&1, 1)) ++ [filters.limit + 1]
    with {:ok, rows} <- all(db, sql, args), do: {:ok, Enum.map(rows, &row/1)}
  end

  # Use `instr` instead of `LIKE` to avoid wildcards; SQLite `lower` folds ASCII only.
  defp query(nil), do: nil
  defp query(""), do: nil
  defp query(text), do: {"instr(lower(r.title), lower(?)) > 0", [text]}

  defp archived(nil), do: nil
  defp archived(archived), do: {"r.archived = ?", [value(:archived, archived)]}

  defp project(nil), do: nil
  defp project(project_id), do: {"r.project_id = ?", [project_id]}

  defp after_(nil), do: nil

  defp after_({at, id}),
    do: {"(r.updated_at <= ? AND (r.updated_at < ? OR r.session_id > ?))", [at, at, id]}

  defp label(label) do
    {"EXISTS (SELECT 1 FROM labels WHERE labels.session_id = r.session_id AND label = ?)",
     [label]}
  end

  defp marks(ids), do: Enum.map_join(ids, ", ", fn _ -> "?" end)

  # Ordered by `active_at DESC, session_id ASC` (`docs/features/live-records.md`).
  # Walks `idx_sessions_updated` with a single-snapshot tie query at the page boundary
  # so neither query needs a temp B-tree sort.
  def owned(db, limit) do
    read_transaction(db, fn ->
      with {:ok, rows} <- run_owned(db, owned_query(limit)) do
        resolve_ties(db, rows, limit)
      end
    end)
  end

  def owned_query(limit) do
    sql =
      "SELECT #{@select_cols} #{@from_sessions} " <>
        "ORDER BY s.updated_at DESC, s.id DESC LIMIT ?"

    {sql, [limit]}
  end

  def owned_tie_query(cutoff, limit) do
    sql =
      "SELECT #{@select_cols} #{@from_sessions} " <>
        "WHERE s.updated_at = ? " <>
        "ORDER BY s.updated_at ASC, s.id ASC LIMIT ?"

    {sql, [cutoff, limit]}
  end

  defp resolve_ties(_db, rows, limit) when length(rows) < limit or limit <= 0,
    do: {:ok, sort_owned(rows)}

  defp resolve_ties(db, rows, limit) do
    cutoff = List.last(rows).active_at
    newer = rows |> Enum.filter(&(&1.active_at > cutoff)) |> sort_owned()
    rem = limit - length(newer)

    with {:ok, ties} <- run_owned(db, owned_tie_query(cutoff, rem)) do
      {:ok, newer ++ ties}
    end
  end

  defp run_owned(db, {sql, args}) do
    with {:ok, rows} <- all(db, sql, args), do: {:ok, Enum.map(rows, &row/1)}
  end

  defp sort_owned(rows), do: Enum.sort_by(rows, &{-&1.active_at, &1.session_id})

  def rows(_db, []), do: {:ok, []}

  def rows(db, session_ids) do
    sql = @select <> " WHERE r.session_id IN (#{marks(session_ids)})"
    with {:ok, rows} <- all(db, sql, session_ids), do: {:ok, Enum.map(rows, &row/1)}
  end
end
