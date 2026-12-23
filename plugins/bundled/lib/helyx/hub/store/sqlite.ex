defmodule Helyx.Hub.Store.SQLite do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Exqlite.Sqlite3
  alias Helyx.Hub.Store.SQLite.{Projects, Records, Schedules, Schema, Subscriptions, Tables}

  @version Schema.version()

  @users Tables.select_sql(:users)
  @tokens Tables.select_sql(:tokens)

  @busy_ms 5_000
  @sidecars ["-wal", "-shm", "-journal"]

  def open(opts) do
    case Keyword.get(opts, :path) do
      nil -> open_memory()
      path -> open_file(path)
    end
  end

  defp open_memory do
    {:ok, db} = Sqlite3.open(":memory:")

    case started(db, [
           &exec(&1, "PRAGMA busy_timeout = #{@busy_ms}"),
           &exec(&1, "PRAGMA foreign_keys = ON"),
           &schema/1
         ]) do
      {:ok, db} -> {:ok, %{db: db}}
      error -> error
    end
  end

  defp open_file(path) do
    with :ok <- prepare_path(path),
         {:ok, db} <- open_connection(path),
         {:ok, db} <-
           started(db, [
             &exec(&1, "PRAGMA busy_timeout = #{@busy_ms}"),
             &exec(&1, "PRAGMA foreign_keys = ON"),
             &version/1,
             fn _db -> own_files(path) end,
             &wal/1,
             &exec(&1, "PRAGMA synchronous = NORMAL"),
             &schema/1
           ]) do
      {:ok, %{db: db}}
    end
  end

  defp prepare_path(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        :ok

      {:error, :enoent} ->
        with :ok <- File.mkdir_p(Path.dirname(path)),
             :ok <- File.touch(path),
             :ok <- File.chmod(path, 0o600) do
          :ok
        else
          _ -> {:error, {:invalid_option, :path}}
        end

      _ ->
        {:error, {:invalid_option, :path}}
    end
  end

  defp own_files(path) do
    Enum.reduce_while(["" | @sidecars], :ok, fn suffix, :ok ->
      case File.chmod(path <> suffix, 0o600) do
        :ok -> {:cont, :ok}
        {:error, :enoent} -> {:cont, :ok}
        {:error, _} -> {:halt, {:error, {:invalid_option, :path}}}
      end
    end)
  end

  defp open_connection(path) do
    case Sqlite3.open(path, mode: :readwrite) do
      {:ok, db} -> {:ok, db}
      {:error, _} -> {:error, {:invalid_option, :path}}
    end
  end

  defp started(db, steps) do
    case Enum.reduce_while(steps, :ok, &step(&1, &2, db)) do
      :ok ->
        {:ok, db}

      {:error, _} = error ->
        :ok = Sqlite3.close(db)
        error
    end
  end

  defp step(fun, :ok, db) do
    case fun.(db) do
      :ok -> {:cont, :ok}
      {:error, _} = error -> {:halt, error}
    end
  end

  # SQLite can return BUSY immediately when two new connections switch
  # journal mode. Retry that step only, within the normal busy timeout.
  defp wal(db), do: wal(db, System.monotonic_time(:millisecond) + @busy_ms)

  defp wal(db, deadline) do
    case exec(db, "PRAGMA journal_mode = WAL") do
      {:error, :busy} = error ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          wal(db, deadline)
        else
          error
        end

      result ->
        result
    end
  end

  defp version(db) do
    case one(db, "PRAGMA user_version", []) do
      {:ok, [0]} -> empty(db)
      {:ok, [n]} when n in 2..@version -> :ok
      {:ok, [n]} -> {:error, {:store_version, n}}
      {:error, _} = error -> error
    end
  end

  # SQLite cannot add table-level CHECK constraints via ALTER TABLE; pair invariant is enforced in code.
  defp upgrade_2(db) do
    with :ok <- exec(db, "ALTER TABLE records ADD COLUMN parent_id TEXT"),
         :ok <-
           exec(
             db,
             "ALTER TABLE records ADD COLUMN parent_kind TEXT " <>
               "CHECK (parent_kind IN ('child', 'thread'))"
           ),
         :ok <- exec(db, Schema.peers_sql()),
         do: upgrade_4(db)
  end

  defp upgrade_3(db) do
    with :ok <- exec(db, Schema.peers_sql()), do: upgrade_4(db)
  end

  defp upgrade_4(db) do
    with :ok <- exec(db, Schema.inbox_sql()), do: upgrade_5(db)
  end

  defp upgrade_5(db) do
    with :ok <- exec(db, Schema.project_icon_sql()), do: upgrade_6(db)
  end

  defp upgrade_6(db) do
    with :ok <- exec(db, Schema.schedule_rule_sql()), do: upgrade_7(db)
  end

  defp upgrade_7(db) do
    with :ok <- exec(db, Schema.records_owner_active_all_sql()), do: upgrade_8(db)
  end

  defp upgrade_8(db) do
    with :ok <- exec(db, Schema.grant_token_sql()), do: upgrade_9(db)
  end

  defp upgrade_9(db) do
    with :ok <- exec(db, Schema.nullable_record_cwd_sql()), do: set_version(db)
  end

  # Refuse version-0 databases that already contain another application's schema.
  defp empty(db) do
    case one(
           db,
           "SELECT user_version, (SELECT count(*) FROM sqlite_schema) FROM pragma_user_version",
           []
         ) do
      {:ok, [0, 0]} -> :ok
      {:ok, [@version, _]} -> :ok
      {:ok, [n, _]} -> {:error, {:store_version, n}}
      {:error, _} = error -> error
    end
  end

  defp schema(db) do
    case one(db, "PRAGMA user_version", []) do
      {:ok, [@version]} -> :ok
      {:ok, _} -> migrate_without_fks(db)
      {:error, _} = error -> error
    end
  end

  # Disable foreign_keys outside the transaction so table rebuilds (v10)
  # do not trigger ON DELETE CASCADE on child tables like `labels`.
  defp migrate_without_fks(db) do
    with :ok <- exec(db, "PRAGMA foreign_keys = OFF") do
      result =
        try do
          transaction(db, :infinity, fn -> migrate_and_verify(db) end)
        after
          _ = exec(db, "PRAGMA foreign_keys = ON")
        end

      with :ok <- result, do: exec(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp migrate_and_verify(db) do
    with :ok <- migrate(db),
         {:ok, []} <- all(db, "PRAGMA foreign_key_check", []) do
      :ok
    else
      {:ok, _violations} -> {:error, :failed}
      {:error, _} = error -> error
    end
  end

  defp migrate(db) do
    case one(db, "PRAGMA user_version", []) do
      {:ok, [@version]} -> :ok
      {:ok, [n]} -> upgrade(db, n)
      {:error, _} = error -> error
    end
  end

  defp upgrade(db, 0), do: create_schema(db)
  defp upgrade(db, 2), do: upgrade_2(db)
  defp upgrade(db, 3), do: upgrade_3(db)
  defp upgrade(db, 4), do: upgrade_4(db)
  defp upgrade(db, 5), do: upgrade_5(db)
  defp upgrade(db, 6), do: upgrade_6(db)
  defp upgrade(db, 7), do: upgrade_7(db)
  defp upgrade(db, 8), do: upgrade_8(db)
  defp upgrade(db, 9), do: upgrade_9(db)
  defp upgrade(_db, n), do: {:error, {:store_version, n}}

  defp create_schema(db) do
    with :ok <- exec(db, Schema.sql()), do: set_version(db)
  end

  defp set_version(db), do: exec(db, "PRAGMA user_version = #{@version}")

  def close(%{db: db}) do
    :ok = Sqlite3.close(db)
  end

  def users(db) do
    with {:ok, rows} <- all(db, @users <> " ORDER BY name", []) do
      {:ok, Enum.map(rows, &Tables.row(:users, &1))}
    end
  end

  def user(db, user_id) do
    case one(db, @users <> " WHERE id = ?1", [user_id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> {:ok, Tables.row(:users, row)}
      {:error, _} = error -> error
    end
  end

  def add_user(db, %{id: id, name: name, created_at: at}, max, deadline) do
    sql = "SELECT count(*), count(*) FILTER (WHERE name = ?1) FROM users"

    transaction(db, deadline, fn ->
      with {:ok, [count, taken]} <- one(db, sql, [name]),
           do: insert_user(db, [id, name, at], count >= max, taken > 0)
    end)
  end

  defp insert_user(_db, _row, true = _full, _taken), do: {:error, :too_many_users}
  defp insert_user(_db, _row, false, true = _taken), do: {:error, :name_taken}

  defp insert_user(db, row, false, false), do: run(db, Tables.insert(:users), row)

  def remove_user(db, user_id, deadline) do
    delete(db, deadline, "DELETE FROM users WHERE id = ?1", [user_id])
  end

  def token(db, token_id) do
    case one(db, @tokens <> " WHERE id = ?1", [token_id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> {:ok, Tables.row(:tokens, row)}
      {:error, _} = error -> error
    end
  end

  def tokens(db, user_id) do
    sql = @tokens <> " WHERE user_id = ?1 ORDER BY created_at, rowid"

    with {:ok, rows} <- all(db, sql, [user_id]) do
      {:ok, Enum.map(rows, &Map.delete(Tables.row(:tokens, &1), :key))}
    end
  end

  def add_token(db, token, max, deadline) do
    sql =
      "SELECT (SELECT count(*) FROM users WHERE id = ?1), " <>
        "(SELECT count(*) FROM tokens WHERE user_id = ?1)"

    transaction(db, deadline, fn ->
      with {:ok, [user, count]} <- one(db, sql, [token.user_id]),
           do: checked_token(db, token, user > 0, count >= max)
    end)
  end

  defp checked_token(_db, _token, false = _user?, _full), do: {:error, :unknown_user}
  defp checked_token(_db, _token, true, true = _full), do: {:error, :too_many_tokens}
  defp checked_token(db, token, true, false), do: insert_token(db, token)

  defp insert_token(db, t),
    do: run(db, Tables.insert(:tokens), [t.id, t.user_id, t.name, {:blob, t.key}, t.created_at])

  def revoke_token(db, :any, token_id, deadline),
    do: delete(db, deadline, "DELETE FROM tokens WHERE id = ?1", [token_id])

  def revoke_token(db, user_id, token_id, deadline),
    do:
      delete(db, deadline, "DELETE FROM tokens WHERE id = ?1 AND user_id = ?2", [
        token_id,
        user_id
      ])

  defdelegate record(db, session_id), to: Records
  defdelegate records(db, session_ids), to: Records
  defdelegate search_scope(db, user, default_owner?), to: Records
  defdelegate count_records(db, owner), to: Records
  defdelegate put_record(db, record, max, deadline), to: Records
  defdelegate seen_record(db, record, deadline), to: Records
  defdelegate ensure_records(db, records, deadline), to: Records
  defdelegate touch_record(db, session_id, at, prompt, deadline), to: Records
  defdelegate labels(db, session_ids), to: Records
  defdelegate update_record(db, session_id, changes, deadline), to: Records
  defdelegate organize_record(db, session_id, changes, deadline), to: Records
  defdelegate delete_record(db, session_id, deadline), to: Records
  defdelegate search(db, user, filters), to: Records
  defdelegate projects(db, owner), to: Projects
  defdelegate project(db, owner, project_id), to: Projects
  defdelegate put_project(db, project, max, deadline), to: Projects
  defdelegate update_project(db, owner, project_id, changes, deadline), to: Projects
  defdelegate delete_project(db, owner, project_id, deadline), to: Projects
  defdelegate saved(db, user, cwd, cursor, limit), to: Records
  defdelegate newest(db, owner, cwd), to: Records
  defdelegate hub_records?(db, owner), to: Records
  defdelegate owned(db, owner, limit), to: Records
  defdelegate rows(db, session_ids), to: Records
  defdelegate schedules(db, owner, session_id), to: Schedules
  defdelegate schedule(db, id), to: Schedules
  defdelegate put_schedule(db, schedule, per_session, per_user, deadline), to: Schedules
  defdelegate delete_schedule(db, owner, id, deadline), to: Schedules
  defdelegate due(db, now, limit), to: Schedules
  defdelegate update_schedule(db, id, expect, changes, deadline), to: Schedules
  defdelegate put_delivery(db, row, per_pending, per_hour, window_s, now, deadline), to: Schedules
  defdelegate put_subscription(db, row, per_session, per_user, deadline), to: Subscriptions
  defdelegate subscriptions(db, owner, session_id), to: Subscriptions
  defdelegate subscription(db, id), to: Subscriptions
  defdelegate delete_subscription(db, owner, id, deadline), to: Subscriptions
  defdelegate subscription_sent(db, id, at, outcome, deadline), to: Subscriptions

  def peers(db) do
    with {:ok, rows} <- all(db, Tables.select_sql(:peers) <> " ORDER BY kind, name", []) do
      {:ok, Enum.map(rows, &Tables.row(:peers, &1))}
    end
  end

  def peer(db, kind, name) do
    sql = Tables.select_sql(:peers) <> " WHERE kind = ?1 AND name = ?2"

    case one(db, sql, [kind, name]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> {:ok, Tables.row(:peers, row)}
      {:error, _} = error -> error
    end
  end

  def put_peer(db, peer, max, deadline) do
    sql =
      "SELECT count(*), count(*) FILTER (WHERE name = ?2) FROM peers WHERE kind = ?1"

    transaction(db, deadline, fn ->
      with {:ok, [count, taken]} <- one(db, sql, [peer.kind, peer.name]) do
        insert_peer(db, peer, count >= max, taken > 0)
      end
    end)
  end

  defp insert_peer(_db, _peer, true, false), do: {:error, :too_many_peers}

  defp insert_peer(db, peer, _full, _taken) do
    sql = """
    INSERT INTO peers (name, kind, public_key, created_at) VALUES (?1, ?2, ?3, ?4)
    ON CONFLICT (kind, name) DO UPDATE SET
      public_key = excluded.public_key, created_at = excluded.created_at
    """

    run(db, sql, [peer.name, peer.kind, {:blob, peer.public_key}, peer.created_at])
  end

  def delete_peer(db, kind, name, deadline),
    do: delete(db, deadline, "DELETE FROM peers WHERE kind = ?1 AND name = ?2", [kind, name])
end
