defmodule Helyx.Hub.Store.SQLite.Records do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Helyx.Hub.Store.SQLite.{Projects, Tables}

  @select Tables.select_sql(:records)

  def record(db, session_id) do
    case one(db, @select <> " WHERE session_id = ?1", [session_id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> {:ok, row(row)}
      {:error, _} = error -> error
    end
  end

  defp row(values), do: Tables.row(:records, values)

  def records(_db, []), do: {:ok, %{}}

  def records(db, session_ids) do
    sql =
      "SELECT session_id, owner, visibility FROM records WHERE session_id IN (#{marks(session_ids)})"

    with {:ok, rows} <- all(db, sql, session_ids) do
      {:ok, Map.new(rows, fn [id, owner, vis] -> {id, %{owner: owner, visibility: vis}} end)}
    end
  end

  # The default owner can also read sessions that have no Hub record, so exclude only
  # other users' private records. Driving the join from `users` (capped at 64) avoids
  # scanning `records` for single-user hubs and skips the default owner's own rows.
  def search_scope(db, user, true) do
    sql =
      "SELECT r.session_id FROM users u " <>
        "CROSS JOIN records r ON r.owner = u.id " <>
        "WHERE u.id != ?1 AND r.visibility != 'hub'"

    with {:ok, rows} <- all(db, sql, [user]) do
      {:ok, {:except, Enum.map(rows, &hd/1)}}
    end
  end

  def search_scope(db, user, false) do
    {condition, args} = access(user, false)

    with {:ok, rows} <- all(db, "SELECT session_id FROM records WHERE " <> condition, args) do
      {:ok, {:only, Enum.map(rows, &hd/1)}}
    end
  end

  def count_records(db, owner) do
    with {:ok, [n]} <- one(db, "SELECT count(*) FROM records WHERE owner = ?1", [owner]),
         do: {:ok, n}
  end

  def put_record(db, record, max, deadline),
    do: transaction(db, deadline, fn -> put_new(db, record, max) end)

  defp put_new(_db, nil, _max), do: :ok
  defp put_new(db, record, :none), do: insert(db, record)

  defp put_new(db, record, max) do
    with {:ok, n} <- count_records(db, record.owner), do: insert(db, record, n < max)
  end

  defp insert(_db, _record, false = _room), do: {:error, :too_many_records}
  defp insert(db, record, true), do: insert(db, record)

  # Feed row may arrive before start completes; preserve its parent link if start has none.
  defp insert(db, r) do
    run(
      db,
      "INSERT INTO records (session_id, owner, cwd, model, prompt, active_at, " <>
        "created_at, updated_at, parent_id, parent_kind) " <>
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7, ?8, ?9) " <>
        "ON CONFLICT(session_id) DO UPDATE SET owner = excluded.owner, " <>
        "cwd = excluded.cwd, model = excluded.model, " <>
        "parent_id = COALESCE(excluded.parent_id, parent_id), " <>
        "parent_kind = COALESCE(excluded.parent_kind, parent_kind)",
      [
        r.session_id,
        r.owner,
        r.cwd,
        r.model,
        r.prompt,
        r.active_at,
        r.created_at,
        Map.get(r, :parent_id),
        Map.get(r, :parent_kind)
      ]
    )
  end

  def seen_record(db, record, deadline) do
    transaction(db, deadline, fn ->
      run(
        db,
        "INSERT INTO records (session_id, owner, cwd, model, prompt, active_at, " <>
          "created_at, updated_at, parent_id, parent_kind) " <>
          "VALUES (?1, ?2, ?3, ?4, '', ?5, ?5, ?5, ?6, ?7) " <>
          "ON CONFLICT(session_id) DO UPDATE SET model = excluded.model, " <>
          "active_at = excluded.active_at",
        [
          record.session_id,
          record.owner,
          record.cwd,
          record.model,
          record.active_at,
          Map.get(record, :parent_id),
          Map.get(record, :parent_kind)
        ]
      )
    end)
  end

  def ensure_records(db, records, deadline),
    do: transaction(db, deadline, fn -> ensure_all(db, records) end)

  defp ensure_all(db, records) do
    Enum.reduce_while(records, :ok, fn record, :ok ->
      case ensure_record(db, record) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp ensure_record(db, r) do
    run(
      db,
      "INSERT INTO records (session_id, owner, cwd, model, prompt, active_at, " <>
        "created_at, updated_at, parent_id, parent_kind) " <>
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7, ?8, ?9) " <>
        "ON CONFLICT(session_id) DO NOTHING",
      [
        r.session_id,
        r.owner,
        r.cwd,
        r.model,
        r.prompt,
        r.active_at,
        r.created_at,
        Map.get(r, :parent_id),
        Map.get(r, :parent_kind)
      ]
    )
  end

  def touch_record(db, session_id, at, prompt, deadline) do
    transaction(db, deadline, fn ->
      run(
        db,
        "UPDATE records SET active_at = ?2, prompt = CASE WHEN prompt = '' AND ?3 IS NOT NULL " <>
          "THEN ?3 ELSE prompt END WHERE session_id = ?1",
        [session_id, at, prompt]
      )
    end)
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
      with {:ok, owner} <- owner(db, session_id),
           :ok <- project_of(db, Map.get(changes, :project_id), owner),
           :ok <- set(db, session_id, changes),
           do: set_labels(db, session_id, Map.get(changes, :labels))
    end)
  end

  defp owner(db, session_id) do
    case one(db, "SELECT owner FROM records WHERE session_id = ?1", [session_id]) do
      {:ok, [owner]} -> {:ok, owner}
      {:ok, nil} -> {:error, :not_found}
      error -> error
    end
  end

  defp project_of(_db, nil, _owner), do: :ok

  defp project_of(db, project_id, owner) do
    case Projects.project(db, owner, project_id) do
      {:ok, _project} -> :ok
      {:error, :not_found} -> {:error, :unknown_project}
      error -> error
    end
  end

  @fields ~w(title visibility archived archived_at project_id)a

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
    transaction(db, deadline, fn ->
      with {:ok, _owner} <- owner(db, session_id), do: organize(db, session_id, changes)
    end)
  end

  defp organize(db, session_id, changes) do
    case for(key <- @inbox, Map.has_key?(changes, key), do: {key, value(key, changes[key])}) do
      [] ->
        :ok

      sets ->
        columns = Enum.map_join(sets, ", ", fn {key, _} -> "#{key} = ?" end)
        sql = "UPDATE records SET #{columns} WHERE session_id = ?"
        run(db, sql, Enum.map(sets, &elem(&1, 1)) ++ [session_id])
    end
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

  def delete_record(db, session_id, deadline),
    do: delete(db, deadline, "DELETE FROM records WHERE session_id = ?1", [session_id])

  def search(db, user, filters) do
    clauses =
      Enum.reject(
        [
          access(user, Map.get(filters, :mine, false)),
          query(filters[:query]),
          archived(filters[:archived]),
          project(filters[:project_id]),
          after_(filters[:after])
          | Enum.map(Map.get(filters, :labels, []), &label/1)
        ],
        &is_nil/1
      )

    sql =
      @select <>
        " WHERE #{Enum.map_join(clauses, " AND ", &elem(&1, 0))} " <>
        "ORDER BY updated_at DESC, session_id ASC LIMIT ?"

    args = Enum.flat_map(clauses, &elem(&1, 1)) ++ [filters.limit + 1]
    with {:ok, rows} <- all(db, sql, args), do: {:ok, Enum.map(rows, &row/1)}
  end

  defp access(user, true), do: {"owner = ?", [user]}
  defp access(user, false), do: {"(owner = ? OR visibility = 'hub')", [user]}

  # Use `instr` instead of `LIKE` to avoid wildcards; SQLite `lower` folds ASCII only.
  defp query(nil), do: nil
  defp query(""), do: nil
  defp query(text), do: {"instr(lower(title), lower(?)) > 0", [text]}

  defp archived(nil), do: nil
  defp archived(archived), do: {"archived = ?", [value(:archived, archived)]}

  defp project(nil), do: nil
  defp project(project_id), do: {"project_id = ?", [project_id]}

  defp after_(nil), do: nil

  defp after_({at, id}),
    do: {"(updated_at < ? OR (updated_at = ? AND session_id > ?))", [at, at, id]}

  defp label(label),
    do:
      {"EXISTS (SELECT 1 FROM labels WHERE labels.session_id = records.session_id AND label = ?)",
       [label]}

  defp marks(ids), do: Enum.map_join(ids, ", ", fn _ -> "?" end)

  def saved(db, user, cwd, cursor, limit) do
    clauses = Enum.reject([access(user, false), cwd(cwd), saved_after(cursor)], &is_nil/1)

    sql =
      @select <>
        " WHERE #{Enum.map_join(clauses, " AND ", &elem(&1, 0))} " <>
        "ORDER BY active_at DESC, session_id DESC LIMIT ?"

    args = Enum.flat_map(clauses, &elem(&1, 1)) ++ [limit]
    with {:ok, rows} <- all(db, sql, args), do: {:ok, Enum.map(rows, &row/1)}
  end

  defp cwd(nil), do: nil
  defp cwd(cwd), do: {"cwd = ?", [cwd]}

  # SQLite cannot bind integers outside signed 64-bit range.
  @max_time 2 ** 63 - 1
  @min_time -(2 ** 63)

  defp saved_after(nil), do: nil
  defp saved_after({time, _id}) when time > @max_time, do: nil
  defp saved_after({time, _id}) when time < @min_time, do: {"0 = 1", []}

  defp saved_after({time, id}),
    do: {"(active_at < ? OR (active_at = ? AND session_id < ?))", [time, time, id]}

  def newest(db, owner, cwd) do
    sql =
      @select <>
        " WHERE owner = ?1 AND cwd = ?2 " <>
        "ORDER BY active_at DESC, session_id DESC LIMIT 1"

    case one(db, sql, [owner, cwd]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> {:ok, row(row)}
      error -> error
    end
  end

  def hub_records?(db, owner) do
    sql = "SELECT EXISTS (SELECT 1 FROM records WHERE owner = ?1 AND visibility = 'hub')"
    with {:ok, [found]} <- one(db, sql, [owner]), do: {:ok, found == 1}
  end

  def owned(db, owner, limit) do
    sql =
      @select <>
        " WHERE owner = ?1 ORDER BY active_at DESC, session_id ASC LIMIT ?2"

    with {:ok, rows} <- all(db, sql, [owner, limit]), do: {:ok, Enum.map(rows, &row/1)}
  end

  def rows(_db, []), do: {:ok, []}

  def rows(db, session_ids) do
    sql = @select <> " WHERE session_id IN (#{marks(session_ids)})"
    with {:ok, rows} <- all(db, sql, session_ids), do: {:ok, Enum.map(rows, &row/1)}
  end
end
