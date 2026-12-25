defmodule Helyx.Hub.Store.SQLite.Records do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Exqlite.Sqlite3
  alias Helyx.Hub.Params
  alias Helyx.Hub.Store.SQLite.{Projects, Tables}

  # Strict 1:1 join between Hub's metadata table `records` and Core's `sessions` table.
  @select_cols """
    s.id,
    r.owner,
    r.project_id,
    r.title,
    s.cwd,
    s.model,
    CASE WHEN s.prompt IS NULL OR s.prompt = '' THEN '' ELSE substr(CAST(s.prompt AS BLOB), 1, 1024) END,
    s.updated_at,
    r.visibility,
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

  @saved_session_sql "s.parent_session_id IS NULL AND EXISTS " <>
                       "(SELECT 1 FROM session_entries e WHERE e.session_id = s.id AND e.type = 'message')"

  @reset_cols """
  owner = ?2, project_id = NULL, title = '', visibility = 'private',
  archived = 0, updated_at = (SELECT created_at FROM sessions WHERE id = records.session_id),
  pinned = 0, snoozed_until = NULL, settled_at = NULL, archived_at = NULL, last_read_seq = 0
  """

  def record(db, session_id) do
    case one(db, @select <> " WHERE r.session_id = ?1", [session_id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, values} -> {:ok, row(values)}
      {:error, _} = error -> error
    end
  end

  def access(db, session_id) do
    case one(db, "SELECT owner, visibility FROM records WHERE session_id = ?1", [session_id]) do
      {:ok, [owner, visibility]} -> {:ok, %{owner: owner, visibility: visibility}}
      {:ok, nil} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp row(values) do
    map = Tables.row(:records, values)
    %{map | prompt: Params.cut(map.prompt)}
  end

  def records(_db, []), do: {:ok, %{}}

  def records(db, session_ids) do
    sql =
      "SELECT session_id, owner, visibility FROM records WHERE session_id IN (#{marks(session_ids)})"

    with {:ok, rows} <- all(db, sql, session_ids) do
      {:ok, Map.new(rows, fn [id, owner, vis] -> {id, %{owner: owner, visibility: vis}} end)}
    end
  end

  # Drive the default-owner exclusion from `users` (capped at 64) so single-user hubs never
  # scan the default owner's own records.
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
    sql = "SELECT session_id FROM records WHERE owner = ?1 OR visibility = 'hub'"

    with {:ok, rows} <- all(db, sql, [user]) do
      {:ok, {:only, Enum.map(rows, &hd/1)}}
    end
  end

  def count_records(db, owner) do
    with {:ok, [n]} <- one(db, "SELECT count(*) FROM records WHERE owner = ?1", [owner]),
         do: {:ok, n}
  end

  def put_record(db, session_id, owner, thread_of, max, deadline),
    do: transaction(db, deadline, fn -> put_new(db, session_id, owner, thread_of, max) end)

  defp put_new(db, session_id, owner, thread_of, :none),
    do: upsert_owner(db, session_id, owner, thread_of)

  defp put_new(db, session_id, owner, thread_of, max) do
    with {:ok, n} <- count_records(db, owner),
         do: insert_if_room(db, session_id, owner, thread_of, n < max)
  end

  defp insert_if_room(_db, _session_id, _owner, _thread_of, false),
    do: {:error, :too_many_records}

  defp insert_if_room(db, session_id, owner, thread_of, true),
    do: upsert_owner(db, session_id, owner, thread_of)

  # On owner transfer (e.g. a late `started` after expiry or restart), reset all prior
  # owner metadata and labels atomically so no project, title, visibility, or label leaks.
  defp upsert_owner(db, session_id, owner, thread_of) do
    case access(db, session_id) do
      {:ok, %{owner: ^owner}} ->
        run(
          db,
          "UPDATE records SET thread_of = COALESCE(?2, thread_of) WHERE session_id = ?1",
          [session_id, thread_of]
        )

      {:ok, _other_owner} ->
        transfer_owner(db, session_id, owner, thread_of)

      {:error, :not_found} ->
        insert_owner(db, session_id, owner, thread_of)

      error ->
        error
    end
  end

  defp transfer_owner(db, session_id, owner, thread_of) do
    sql =
      "UPDATE records SET #{@reset_cols}, thread_of = ?3 WHERE session_id = ?1"

    with :ok <- run(db, "DELETE FROM labels WHERE session_id = ?1", [session_id]),
         do: run(db, sql, [session_id, owner, thread_of])
  end

  defp insert_owner(db, session_id, owner, thread_of) do
    sql =
      "INSERT INTO records (session_id, owner, updated_at, thread_of) " <>
        "SELECT id, ?2, created_at, ?3 FROM sessions WHERE id = ?1"

    with :ok <- run(db, sql, [session_id, owner, thread_of]),
         {:ok, n} <- Sqlite3.changes(db.db) do
      if n > 0, do: :ok, else: {:error, :not_found}
    end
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
      with {:ok, %{owner: owner}} <- access(db, session_id),
           :ok <- project_of(db, Map.get(changes, :project_id), owner),
           :ok <- set(db, session_id, changes),
           do: set_labels(db, session_id, Map.get(changes, :labels))
    end)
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
    sets = for key <- @inbox, Map.has_key?(changes, key), do: {key, value(key, changes[key])}
    transaction(db, deadline, fn -> organize(db, session_id, sets) end)
  end

  defp organize(db, session_id, []), do: with({:ok, _} <- access(db, session_id), do: :ok)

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

  # Resets Hub metadata and returns ownership to `default_owner`, preserving the 1:1 row.
  def delete_record(db, session_id, default_owner, deadline),
    do: transaction(db, deadline, fn -> reset_record(db, session_id, default_owner) end)

  defp reset_record(db, session_id, default_owner) do
    sql = "UPDATE records SET #{@reset_cols}, thread_of = NULL WHERE session_id = ?1"

    with :ok <- run(db, "DELETE FROM labels WHERE session_id = ?1", [session_id]),
         :ok <- run(db, sql, [session_id, default_owner]),
         {:ok, n} <- Sqlite3.changes(db.db) do
      if n > 0, do: :ok, else: {:error, :not_found}
    end
  end

  # Resets all records owned by `from_owner` to `to_owner` before deleting `from_owner`.
  def reassign_owner(db, from_owner, to_owner) do
    with :ok <-
           run(
             db,
             "DELETE FROM labels WHERE session_id IN (SELECT session_id FROM records WHERE owner = ?1)",
             [from_owner]
           ) do
      run(
        db,
        "UPDATE records SET #{@reset_cols}, thread_of = NULL WHERE owner = ?1",
        [from_owner, to_owner]
      )
    end
  end

  # Merge the user's `records_owner` stream with the `records_visibility` stream (`'hub'`)
  # in index order; deduplicating in Elixir avoids post-index `r.owner != ?` filtering.
  def search(db, user, filters, excluded \\ []) do
    need = filters.limit + 1
    shared? = not Map.get(filters, :mine, false) and is_nil(filters[:project_id])

    with {:ok, own_rows} <- search_stream(db, {"r.owner = ?", [user]}, filters, excluded, need),
         {:ok, hub_rows} <-
           if(shared?,
             do: search_stream(db, {"r.visibility = 'hub'", []}, filters, excluded, need),
             else: {:ok, []}
           ) do
      merged =
        (own_rows ++ hub_rows)
        |> Enum.uniq_by(& &1.session_id)
        |> Enum.sort_by(&{-&1.updated_at, &1.session_id})
        |> Enum.take(need)

      {:ok, merged}
    end
  end

  defp search_stream(db, scope, filters, excluded, limit) do
    clauses =
      Enum.reject(
        [
          scope,
          exclude(excluded, "r.session_id"),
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
        "ORDER BY r.updated_at DESC, r.session_id ASC LIMIT ?"

    args = Enum.flat_map(clauses, &elem(&1, 1)) ++ [limit]
    with {:ok, rows} <- all(db, sql, args), do: {:ok, Enum.map(rows, &row/1)}
  end

  defp exclude([], _col), do: nil
  defp exclude(ids, col), do: {"#{col} NOT IN (#{marks(ids)})", ids}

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

  # Use `records`-first when the user's rows are small (<= 1,000) or sparse relative to the DB
  # (<= 10,000 and <= 25% of total records); otherwise walk `sessions` indexes without sorting.
  @sparse_low 1_000
  @sparse_high 10_000
  @sparse_probe @sparse_high + 1
  @from_records "FROM records r CROSS JOIN sessions s ON s.id = r.session_id"
  @from_sessions "FROM sessions s CROSS JOIN records r ON r.session_id = s.id"

  def saved(db, user, cwd, cursor, limit, excluded \\ []) do
    with {:ok, sparse?} <- sparse_readable?(db, user),
         {sql, args} = saved_query(sparse?, user, cwd, cursor, limit, excluded),
         {:ok, rows} <- all(db, sql, args) do
      {:ok, Enum.map(rows, &saved_row/1)}
    end
  end

  def saved_query(sparse?, user, cwd, cursor, limit, excluded \\ []) do
    from_sql = if sparse?, do: @from_records, else: @from_sessions

    clauses =
      Enum.reject(
        [
          {@saved_session_sql, []},
          {"(r.owner = ? OR r.visibility = 'hub')", [user]},
          exclude(excluded, "s.id"),
          cwd(cwd),
          saved_after(cursor)
        ],
        &is_nil/1
      )

    sql =
      "SELECT s.id, s.cwd, s.model, " <>
        "CASE WHEN s.prompt IS NULL OR s.prompt = '' THEN '' ELSE substr(CAST(s.prompt AS BLOB), 1, 1024) END, " <>
        "s.updated_at " <>
        "#{from_sql} " <>
        "WHERE #{Enum.map_join(clauses, " AND ", &elem(&1, 0))} " <>
        "ORDER BY s.updated_at DESC, s.id DESC LIMIT ?"

    {sql, Enum.flat_map(clauses, &elem(&1, 1)) ++ [limit]}
  end

  defp saved_row([id, row_cwd, model, prompt, active_at]) do
    %{
      session_id: id,
      cwd: row_cwd,
      model: model,
      prompt: Params.cut(prompt),
      active_at: active_at
    }
  end

  def sparse_readable?(db, user) do
    sql =
      "SELECT count(*) FROM (SELECT 1 FROM records WHERE owner = ?1 OR visibility = 'hub' LIMIT #{@sparse_probe})"

    sparse?(db, sql, [user])
  end

  def sparse_owned?(db, owner) do
    sql = "SELECT count(*) FROM (SELECT 1 FROM records WHERE owner = ?1 LIMIT #{@sparse_probe})"
    sparse?(db, sql, [owner])
  end

  defp sparse?(db, sql, args) do
    with {:ok, [count]} <- one(db, sql, args), do: sparse_count(db, count)
  end

  defp sparse_count(_db, count) when count <= @sparse_low, do: {:ok, true}
  defp sparse_count(_db, count) when count > @sparse_high, do: {:ok, false}

  defp sparse_count(db, count) do
    with {:ok, [total]} <- one(db, "SELECT count(*) FROM records", []) do
      {:ok, count * 4 <= total}
    end
  end

  defp cwd(nil), do: nil
  defp cwd(cwd), do: {"s.cwd = ?", [cwd]}

  # SQLite cannot bind integers outside signed 64-bit range.
  @max_time 2 ** 63 - 1
  @min_time -(2 ** 63)

  defp saved_after(nil), do: nil
  defp saved_after({time, _id}) when time > @max_time, do: nil
  defp saved_after({time, _id}) when time < @min_time, do: {"0 = 1", []}

  defp saved_after({time, id}),
    do: {"(s.updated_at <= ? AND (s.updated_at < ? OR s.id < ?))", [time, time, id]}

  def newest(db, owner, cwd, excluded \\ []) do
    with {:ok, sparse?} <- sparse_owned?(db, owner) do
      {sql, args} = newest_query(sparse?, owner, cwd, excluded)

      case one(db, sql, args) do
        {:ok, [id]} -> {:ok, %{session_id: id}}
        {:ok, nil} -> {:error, :not_found}
        error -> error
      end
    end
  end

  def newest_query(sparse?, owner, cwd, excluded \\ []) do
    from_sql = if sparse?, do: @from_records, else: @from_sessions

    clauses =
      Enum.reject(
        [
          {@saved_session_sql, []},
          {"r.owner = ?", [owner]},
          {"s.cwd = ?", [cwd]},
          exclude(excluded, "s.id")
        ],
        &is_nil/1
      )

    sql =
      "SELECT s.id #{from_sql} " <>
        "WHERE #{Enum.map_join(clauses, " AND ", &elem(&1, 0))} " <>
        "ORDER BY s.updated_at DESC, s.id DESC LIMIT 1"

    {sql, Enum.flat_map(clauses, &elem(&1, 1))}
  end

  def hub_records?(db, owner) do
    sql = "SELECT EXISTS (SELECT 1 FROM records WHERE owner = ?1 AND visibility = 'hub')"
    with {:ok, [found]} <- one(db, sql, [owner]), do: {:ok, found == 1}
  end

  # Ordered by `active_at DESC, session_id ASC` (`docs/features/live-records.md`).
  # Dense owners walk `idx_sessions_updated` with a single-snapshot tie query at the page boundary
  # so neither query needs a temp B-tree sort.
  def owned(db, owner, limit, excluded \\ []) do
    read_transaction(db, fn -> owned_in_tx(db, owner, limit, excluded) end)
  end

  defp owned_in_tx(db, owner, limit, excluded) do
    with {:ok, sparse?} <- sparse_owned?(db, owner) do
      if sparse?,
        do: run_owned(db, owned_query(true, owner, limit, excluded)),
        else: owned_dense(db, owner, limit, excluded)
    end
  end

  def owned_query(sparse?, owner, limit, excluded \\ []) do
    {from_sql, order_sql} =
      if sparse?,
        do: {@from_records, "ORDER BY s.updated_at DESC, s.id ASC"},
        else: {@from_sessions, "ORDER BY s.updated_at DESC, s.id DESC"}

    clauses = Enum.reject([{"r.owner = ?", [owner]}, exclude(excluded, "s.id")], &is_nil/1)

    sql =
      "SELECT #{@select_cols} #{from_sql} " <>
        "WHERE #{Enum.map_join(clauses, " AND ", &elem(&1, 0))} " <>
        "#{order_sql} LIMIT ?"

    {sql, Enum.flat_map(clauses, &elem(&1, 1)) ++ [limit]}
  end

  def owned_tie_query(cutoff, owner, limit, excluded \\ []) do
    clauses =
      Enum.reject(
        [{"s.updated_at = ?", [cutoff]}, {"r.owner = ?", [owner]}, exclude(excluded, "s.id")],
        &is_nil/1
      )

    sql =
      "SELECT #{@select_cols} #{@from_sessions} " <>
        "WHERE #{Enum.map_join(clauses, " AND ", &elem(&1, 0))} " <>
        "ORDER BY s.updated_at ASC, s.id ASC LIMIT ?"

    {sql, Enum.flat_map(clauses, &elem(&1, 1)) ++ [limit]}
  end

  defp owned_dense(db, owner, limit, excluded) do
    with {:ok, rows} <- run_owned(db, owned_query(false, owner, limit, excluded)) do
      resolve_ties(db, rows, owner, limit, excluded)
    end
  end

  defp resolve_ties(_db, rows, _owner, limit, _excluded)
       when length(rows) < limit or limit <= 0,
       do: {:ok, sort_owned(rows)}

  defp resolve_ties(db, rows, owner, limit, excluded) do
    cutoff = List.last(rows).active_at
    newer = rows |> Enum.filter(&(&1.active_at > cutoff)) |> sort_owned()
    rem = limit - length(newer)

    with {:ok, ties} <- run_owned(db, owned_tie_query(cutoff, owner, rem, excluded)) do
      {:ok, newer ++ ties}
    end
  end

  defp run_owned(db, {sql, args}) do
    with {:ok, rows} <- all(db, sql, args), do: {:ok, Enum.map(rows, &row/1)}
  end

  defp sort_owned(rows), do: Enum.sort_by(rows, &{-&1.active_at, &1.session_id})

  def rows(db, session_ids, excluded \\ [])
  def rows(_db, [], _excluded), do: {:ok, []}

  def rows(db, session_ids, excluded) do
    case session_ids -- excluded do
      [] ->
        {:ok, []}

      ids ->
        sql = @select <> " WHERE r.session_id IN (#{marks(ids)})"
        with {:ok, rows} <- all(db, sql, ids), do: {:ok, Enum.map(rows, &row/1)}
    end
  end
end
