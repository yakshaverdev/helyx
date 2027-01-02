defmodule Helyx.Store.Suspension do
  @moduledoc false
  # SQLite persistence for durable mid-turn suspension (`suspensions`,
  # `suspended_calls`, `suspension_tokens`). Every transition is an O(1)
  # row-level write or single-transaction atomic commit.

  alias Exqlite.Sqlite3
  alias Helyx.{DB, ModelRef}
  alias Helyx.Session.Suspension
  alias Helyx.Session.Suspension.Item
  alias Helyx.Store.{Codec, Sqlite}

  @spec load_rows(Sqlite3.db(), String.t()) ::
          {:ok, {list() | nil, [list()]}} | {:error, term()}
  def load_rows(db, session_id) do
    susp_sql = """
    SELECT turn_id, message_id, model, modes, start_index, any_delivered
    FROM suspensions
    WHERE session_id = ?1
    """

    calls_sql = """
    SELECT call_id, kind, tool, execution_id, message_id, position,
           token, metadata, ask_id, request, hook, hook_answers,
           stage, accepted, expires_at
    FROM suspended_calls
    WHERE session_id = ?1
    ORDER BY position ASC, call_id ASC
    """

    with {:ok, susp_rows} <- DB.all(db, susp_sql, [session_id]),
         {:ok, call_rows} <- DB.all(db, calls_sql, [session_id]) do
      {:ok, {List.first(susp_rows), call_rows}}
    end
  end

  @spec decode({list() | nil, [list()]}, [Helyx.Message.t()]) ::
          {:ok, Suspension.t() | nil} | {:error, term()}
  def decode({nil, []}, _messages), do: {:ok, nil}
  def decode({nil, _orphan_calls}, _messages), do: {:ok, nil}

  def decode({susp_row, call_rows}, messages) do
    with {:ok, susp} <- Suspension.decode_row(susp_row, call_rows) do
      susp
      |> Suspension.drop_answered(messages)
      |> Suspension.hydrate_arguments(messages)
    end
  end

  @spec park(Sqlite3.db(), String.t(), Suspension.t(), Item.t()) :: :ok | {:error, term()}
  def park(db, session_id, %Suspension{} = susp, %Item{} = item) do
    DB.transaction(db, fn conn ->
      with :ok <- reserve_token(conn, session_id, item.token),
           :ok <- upsert_suspension(conn, session_id, susp) do
        upsert_call(conn, session_id, item)
      end
    end)
  end

  @spec replace_call(Sqlite3.db(), String.t(), Item.t()) :: :ok | {:error, term()}
  def replace_call(db, session_id, %Item{} = item) do
    DB.transaction(db, fn conn ->
      with :ok <- reserve_token(conn, session_id, item.token) do
        upsert_call(conn, session_id, item)
      end
    end)
  end

  @spec accept_call(Sqlite3.db(), String.t(), String.t(), Item.delivery()) ::
          :ok | {:error, term()}
  def accept_call(db, session_id, call_id, delivery) do
    accepted_json = JSON.encode!(Suspension.encode_delivery(delivery))

    DB.transaction(db, fn conn ->
      with :ok <-
             DB.run(
               conn,
               "UPDATE suspended_calls SET stage = 'accepted', accepted = ?1 WHERE session_id = ?2 AND call_id = ?3",
               [accepted_json, session_id, call_id]
             ) do
        DB.run(
          conn,
          "UPDATE suspensions SET any_delivered = 1 WHERE session_id = ?1",
          [session_id]
        )
      end
    end)
  end

  @spec update_modes(Sqlite3.db(), String.t(), map()) :: :ok | {:error, term()}
  def update_modes(db, session_id, modes) do
    modes_json = JSON.encode!(Suspension.encode_modes(modes))

    DB.run(
      db,
      "UPDATE suspensions SET modes = ?1 WHERE session_id = ?2",
      [modes_json, session_id]
    )
  end

  @spec mark_executing(Sqlite3.db(), String.t(), String.t()) :: :ok | {:error, term()}
  def mark_executing(db, session_id, call_id) do
    DB.run(
      db,
      "UPDATE suspended_calls SET stage = 'executing', accepted = NULL WHERE session_id = ?1 AND call_id = ?2",
      [session_id, call_id]
    )
  end

  @spec complete_calls(
          Sqlite3.db(),
          map(),
          String.t(),
          [Helyx.Message.t()],
          [String.t()],
          boolean(),
          boolean()
        ) :: :ok | {:error, term()}
  def complete_calls(db, stmts, session_id, messages, call_ids, clear_suspension?, any_delivered?) do
    ts = DateTime.to_iso8601(DateTime.utc_now())
    now = System.os_time(:second)

    DB.transaction(db, fn conn ->
      with :ok <- insert_messages(conn, stmts, session_id, messages, ts, now) do
        update_or_clear_calls(conn, session_id, call_ids, clear_suspension?, any_delivered?)
      end
    end)
  end

  @spec clear(Sqlite3.db(), String.t()) :: :ok | {:error, term()}
  def clear(db, session_id),
    do: DB.run(db, "DELETE FROM suspensions WHERE session_id = ?1", [session_id])

  defp reserve_token(_conn, _session_id, nil), do: :ok

  defp reserve_token(conn, session_id, token) when is_binary(token) do
    hash = Suspension.token_hash(token)

    case DB.run(
           conn,
           "INSERT INTO suspension_tokens (session_id, token_hash) VALUES (?1, ?2)",
           [session_id, {:blob, hash}]
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        cond do
          DB.foreign_key_error?(reason) -> {:error, :not_found}
          DB.constraint_error?(reason) -> {:error, :duplicate_token}
          true -> {:error, reason}
        end
    end
  end

  defp upsert_suspension(conn, session_id, %Suspension{} = susp) do
    sql = """
    INSERT INTO suspensions (session_id, turn_id, message_id, model, modes, start_index, any_delivered)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
    ON CONFLICT (session_id) DO UPDATE SET
      turn_id = excluded.turn_id,
      message_id = excluded.message_id,
      model = excluded.model,
      modes = excluded.modes,
      start_index = excluded.start_index,
      any_delivered = MAX(suspensions.any_delivered, excluded.any_delivered)
    """

    args = [
      session_id,
      susp.turn_id,
      susp.message_id,
      ModelRef.to_string(susp.model),
      JSON.encode!(Suspension.encode_modes(susp.modes)),
      susp.start,
      if(susp.any_delivered, do: 1, else: 0)
    ]

    case DB.run(conn, sql, args) do
      :ok ->
        :ok

      {:error, reason} ->
        if DB.foreign_key_error?(reason), do: {:error, :not_found}, else: {:error, reason}
    end
  end

  defp upsert_call(conn, session_id, %Item{} = item) do
    sql = """
    INSERT OR REPLACE INTO suspended_calls (
      session_id, call_id, kind, tool, execution_id, message_id, position,
      token, metadata, ask_id, request, hook, hook_answers, stage, accepted, expires_at
    )
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)
    """

    accepted_json =
      if item.stage == :accepted and item.accepted != nil,
        do: JSON.encode!(Suspension.encode_delivery(item.accepted)),
        else: nil

    args = [
      session_id,
      item.call_id,
      Atom.to_string(item.kind),
      item.tool,
      item.execution_id,
      item.message_id,
      item.position,
      item.token,
      JSON.encode!(item.metadata),
      item.ask_id,
      item.request && JSON.encode!(item.request),
      item.hook,
      JSON.encode!(item.hook_answers),
      Atom.to_string(item.stage),
      accepted_json,
      item.expires_at
    ]

    case DB.run(conn, sql, args) do
      :ok ->
        :ok

      {:error, reason} ->
        if DB.foreign_key_error?(reason), do: {:error, :not_found}, else: {:error, reason}
    end
  end

  defp insert_messages(conn, stmts, session_id, messages, ts, now) do
    Enum.reduce_while(messages, :ok, fn msg, :ok ->
      payload = JSON.encode!(Codec.encode(msg))

      case insert_message_entry(conn, stmts, session_id, payload, ts, now) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp insert_message_entry(conn, stmts, session_id, payload, ts, now) do
    case Sqlite.run_stmt(conn, stmts.insert_entry, [session_id, "message", ts, payload]) do
      :ok ->
        case Sqlite3.changes(conn) do
          {:ok, 0} -> :ok
          {:ok, _} -> Sqlite.run_stmt(conn, stmts.update_touch, [now, session_id])
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        if DB.foreign_key_error?(reason), do: {:error, :not_found}, else: {:error, reason}
    end
  end

  defp update_or_clear_calls(conn, session_id, _call_ids, true, _any_delivered?),
    do: clear(conn, session_id)

  defp update_or_clear_calls(conn, session_id, call_ids, false, any_delivered?) do
    with :ok <- delete_calls(conn, session_id, call_ids) do
      if any_delivered?,
        do:
          DB.run(conn, "UPDATE suspensions SET any_delivered = 1 WHERE session_id = ?1", [
            session_id
          ]),
        else: :ok
    end
  end

  defp delete_calls(conn, session_id, call_ids) do
    Enum.reduce_while(call_ids, :ok, fn call_id, :ok ->
      case DB.run(
             conn,
             "DELETE FROM suspended_calls WHERE session_id = ?1 AND call_id = ?2",
             [session_id, call_id]
           ) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end
end
