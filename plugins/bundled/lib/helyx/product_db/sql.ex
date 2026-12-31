defmodule Helyx.ProductDB.SQL do
  @moduledoc false
  # SQLite safety helpers for `Helyx.ProductDB`: single-statement validation,
  # parameter/value normalization, Exqlite authorizer deny lists, streaming row
  # & byte caps, and `Sqlite3.cancel/1` deadline watchdogs.

  alias Exqlite.Sqlite3

  @max_params 128
  @default_max_rows 200
  @hard_max_rows 500
  @default_max_bytes 48 * 1024
  @default_query_timeout_ms 5_000
  @default_write_timeout_ms 15_000

  @read_deny_actions [
    :attach,
    :detach,
    :pragma,
    :insert,
    :update,
    :delete,
    :create_table,
    :drop_table,
    :create_index,
    :drop_index,
    :create_trigger,
    :drop_trigger,
    :create_view,
    :drop_view,
    :alter_table,
    :reindex,
    :analyze,
    :savepoint,
    :transaction,
    :create_temp_table,
    :create_temp_index,
    :create_temp_trigger,
    :create_temp_view,
    :drop_temp_table,
    :drop_temp_index,
    :drop_temp_trigger,
    :drop_temp_view,
    :create_vtable,
    :drop_vtable
  ]

  @write_base_deny_actions [
    :attach,
    :detach,
    :pragma,
    :transaction,
    :savepoint,
    :create_vtable,
    :drop_vtable
  ]

  @write_table_ddl_deny_actions [
    :create_table,
    :drop_table,
    :alter_table,
    :create_temp_table,
    :drop_temp_table,
    :create_trigger,
    :drop_trigger,
    :create_temp_trigger,
    :drop_temp_trigger
  ]

  @write_all_ddl_deny_actions @write_table_ddl_deny_actions ++
                                [
                                  :create_view,
                                  :drop_view,
                                  :create_temp_view,
                                  :drop_temp_view,
                                  :create_index,
                                  :drop_index,
                                  :create_temp_index,
                                  :drop_temp_index,
                                  :reindex,
                                  :analyze
                                ]

  @spec read_deny_actions() :: [atom()]
  def read_deny_actions, do: @read_deny_actions

  @spec write_deny_actions(:none | :views_and_indexes | :all) ::
          {:ok, [atom()]} | {:error, term()}
  def write_deny_actions(:none),
    do: {:ok, @write_base_deny_actions ++ @write_all_ddl_deny_actions}

  def write_deny_actions(:views_and_indexes),
    do: {:ok, @write_base_deny_actions ++ @write_table_ddl_deny_actions}

  def write_deny_actions(:all), do: {:ok, @write_base_deny_actions}
  def write_deny_actions(other), do: {:error, {:invalid_ddl_policy, other}}

  @spec default_query_timeout_ms() :: pos_integer()
  def default_query_timeout_ms, do: @default_query_timeout_ms

  @spec default_write_timeout_ms() :: pos_integer()
  def default_write_timeout_ms, do: @default_write_timeout_ms

  @doc "Validates that `sql` contains exactly one non-empty SQL statement."
  @spec single_statement(term()) ::
          {:ok, String.t()} | {:error, :empty_sql | :multiple_statements | :invalid_sql}
  def single_statement(sql) when is_binary(sql) do
    case scan_sql(sql, :normal, false, false) do
      {:ok, true} -> {:ok, String.trim(sql)}
      {:ok, false} -> {:error, :empty_sql}
      {:error, reason} -> {:error, reason}
    end
  end

  def single_statement(_other), do: {:error, :invalid_sql}

  @doc "Validates and normalizes positional SQL bind parameters."
  @spec validate_params(term()) :: {:ok, [term()]} | {:error, :invalid_params}
  def validate_params(nil), do: {:ok, []}

  def validate_params(params) when is_list(params) and length(params) <= @max_params do
    Enum.reduce_while(params, {:ok, []}, fn item, {:ok, acc} ->
      case normalize_param(item) do
        {:ok, val} -> {:cont, {:ok, [val | acc]}}
        :error -> {:halt, {:error, :invalid_params}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  def validate_params(_other), do: {:error, :invalid_params}

  @doc "Validates `:max_rows`, `:max_bytes`, and `:timeout_ms` query options."
  @spec query_limits(keyword()) ::
          {:ok, %{max_rows: pos_integer(), max_bytes: pos_integer(), timeout_ms: pos_integer()}}
          | {:error, :invalid_options}
  def query_limits(opts) when is_list(opts) do
    max_rows = Keyword.get(opts, :max_rows, @default_max_rows)
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_query_timeout_ms)

    if is_integer(max_rows) and max_rows >= 1 and max_rows <= @hard_max_rows and
         is_integer(max_bytes) and max_bytes >= 256 and
         is_integer(timeout_ms) and timeout_ms >= 1 do
      {:ok, %{max_rows: max_rows, max_bytes: max_bytes, timeout_ms: timeout_ms}}
    else
      {:error, :invalid_options}
    end
  end

  @doc "Streams rows from a prepared statement under row and encoded byte caps."
  @spec stream_rows(Sqlite3.db(), Sqlite3.statement(), pos_integer(), pos_integer()) ::
          {:ok, %{columns: [String.t()], rows: [[term()]], truncated: boolean()}}
          | {:error, term()}
  def stream_rows(conn, stmt, max_rows, max_bytes) do
    with {:ok, columns} <- Sqlite3.columns(conn, stmt) do
      base_bytes =
        IO.iodata_length(
          JSON.encode_to_iodata!(%{"columns" => columns, "rows" => [], "truncated" => false})
        )

      ctx = %{
        conn: conn,
        stmt: stmt,
        columns: columns,
        max_rows: max_rows,
        max_bytes: max_bytes
      }

      step_rows(ctx, [], 0, base_bytes)
    end
  end

  @doc "Runs `fun.()` with a synchronized watchdog that calls `Sqlite3.cancel/1` on deadline or caller death."
  @spec with_cancel_watchdog(Sqlite3.db(), pos_integer(), (-> result)) ::
          result | {:error, :timeout}
        when result: var
  def with_cancel_watchdog(conn, timeout_ms, fun)
      when is_reference(conn) and is_integer(timeout_ms) and timeout_ms >= 1 and
             is_function(fun, 0) do
    caller = self()
    done_ref = make_ref()
    timed_out = :atomics.new(1, [])

    {watchdog, w_mon} =
      spawn_monitor(fn ->
        c_mon = Process.monitor(caller)

        receive do
          ^done_ref ->
            Process.demonitor(c_mon, [:flush])
            :ok

          {:DOWN, ^c_mon, :process, ^caller, _reason} ->
            _ = Sqlite3.cancel(conn)
            :ok
        after
          timeout_ms ->
            Process.demonitor(c_mon, [:flush])
            :atomics.put(timed_out, 1, 1)
            _ = Sqlite3.cancel(conn)
            :ok
        end
      end)

    result =
      try do
        fun.()
      after
        send(watchdog, done_ref)

        receive do
          {:DOWN, ^w_mon, :process, ^watchdog, _reason} -> :ok
        end
      end

    if :atomics.get(timed_out, 1) == 1 and match?({:error, _}, result) do
      {:error, :timeout}
    else
      result
    end
  end

  @doc "Normalizes a single SQLite column value so `JSON.encode!` never raises on binary blobs."
  @spec normalize_value(term()) :: term()
  def normalize_value(val) when is_binary(val) do
    if String.valid?(val), do: val, else: %{"__blob_base64__" => Base.encode64(val)}
  end

  def normalize_value(val)
      when is_integer(val) or is_float(val) or is_boolean(val) or is_nil(val),
      do: val

  def normalize_value(val), do: inspect(val)

  defp normalize_param(true), do: {:ok, 1}
  defp normalize_param(false), do: {:ok, 0}

  defp normalize_param(val)
       when is_binary(val) or is_integer(val) or is_float(val) or is_nil(val),
       do: {:ok, val}

  defp normalize_param(_other), do: :error

  defp step_rows(ctx, acc, count, bytes) do
    case Sqlite3.step(ctx.conn, ctx.stmt) do
      :done ->
        {:ok, %{columns: ctx.columns, rows: Enum.reverse(acc), truncated: false}}

      {:row, _raw_row} when count >= ctx.max_rows ->
        {:ok, %{columns: ctx.columns, rows: Enum.reverse(acc), truncated: true}}

      {:row, raw_row} ->
        append_row(ctx, acc, count, bytes, raw_row)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp append_row(ctx, acc, count, bytes, raw_row) do
    row = Enum.map(raw_row, &normalize_value/1)
    row_bytes = IO.iodata_length(JSON.encode_to_iodata!(row)) + 1

    if bytes + row_bytes > ctx.max_bytes do
      {:ok, %{columns: ctx.columns, rows: Enum.reverse(acc), truncated: true}}
    else
      step_rows(ctx, [row | acc], count + 1, bytes + row_bytes)
    end
  end

  # Quote- and comment-aware SQL scanner rejecting multiple statements.
  defp scan_sql(<<>>, _state, has_token?, _terminated?), do: {:ok, has_token?}

  defp scan_sql(<<c, rest::binary>>, :normal, has_token?, terminated?)
       when c in [?\s, ?\t, ?\r, ?\n],
       do: scan_sql(rest, :normal, has_token?, terminated?)

  defp scan_sql(<<"--", rest::binary>>, :normal, has_token?, terminated?),
    do: scan_sql(rest, :line_comment, has_token?, terminated?)

  defp scan_sql(<<"/*", rest::binary>>, :normal, has_token?, terminated?),
    do: scan_sql(rest, :block_comment, has_token?, terminated?)

  defp scan_sql(<<";", rest::binary>>, :normal, false, _terminated?),
    do: if(rest == <<>>, do: {:ok, false}, else: {:error, :multiple_statements})

  defp scan_sql(<<";", rest::binary>>, :normal, true, false),
    do: scan_sql(rest, :normal, true, true)

  defp scan_sql(<<";", _rest::binary>>, :normal, true, true),
    do: {:error, :multiple_statements}

  defp scan_sql(_sql, :normal, _has_token?, true),
    do: {:error, :multiple_statements}

  defp scan_sql(<<"'", rest::binary>>, :normal, _has_token?, false),
    do: scan_sql(rest, :single_quote, true, false)

  defp scan_sql(<<"\"", rest::binary>>, :normal, _has_token?, false),
    do: scan_sql(rest, :double_quote, true, false)

  defp scan_sql(<<"`", rest::binary>>, :normal, _has_token?, false),
    do: scan_sql(rest, :backtick, true, false)

  defp scan_sql(<<"[", rest::binary>>, :normal, _has_token?, false),
    do: scan_sql(rest, :bracket, true, false)

  defp scan_sql(<<_c, rest::binary>>, :normal, _has_token?, false),
    do: scan_sql(rest, :normal, true, false)

  defp scan_sql(<<"\n", rest::binary>>, :line_comment, has_token?, terminated?),
    do: scan_sql(rest, :normal, has_token?, terminated?)

  defp scan_sql(<<_c, rest::binary>>, :line_comment, has_token?, terminated?),
    do: scan_sql(rest, :line_comment, has_token?, terminated?)

  defp scan_sql(<<"*/", rest::binary>>, :block_comment, has_token?, terminated?),
    do: scan_sql(rest, :normal, has_token?, terminated?)

  defp scan_sql(<<_c, rest::binary>>, :block_comment, has_token?, terminated?),
    do: scan_sql(rest, :block_comment, has_token?, terminated?)

  defp scan_sql(<<"''", rest::binary>>, :single_quote, has_token?, terminated?),
    do: scan_sql(rest, :single_quote, has_token?, terminated?)

  defp scan_sql(<<"'", rest::binary>>, :single_quote, has_token?, terminated?),
    do: scan_sql(rest, :normal, has_token?, terminated?)

  defp scan_sql(<<_c, rest::binary>>, :single_quote, has_token?, terminated?),
    do: scan_sql(rest, :single_quote, has_token?, terminated?)

  defp scan_sql(<<"\"\"", rest::binary>>, :double_quote, has_token?, terminated?),
    do: scan_sql(rest, :double_quote, has_token?, terminated?)

  defp scan_sql(<<"\"", rest::binary>>, :double_quote, has_token?, terminated?),
    do: scan_sql(rest, :normal, has_token?, terminated?)

  defp scan_sql(<<_c, rest::binary>>, :double_quote, has_token?, terminated?),
    do: scan_sql(rest, :double_quote, has_token?, terminated?)

  defp scan_sql(<<"``", rest::binary>>, :backtick, has_token?, terminated?),
    do: scan_sql(rest, :backtick, has_token?, terminated?)

  defp scan_sql(<<"`", rest::binary>>, :backtick, has_token?, terminated?),
    do: scan_sql(rest, :normal, has_token?, terminated?)

  defp scan_sql(<<_c, rest::binary>>, :backtick, has_token?, terminated?),
    do: scan_sql(rest, :backtick, has_token?, terminated?)

  defp scan_sql(<<"]", rest::binary>>, :bracket, has_token?, terminated?),
    do: scan_sql(rest, :normal, has_token?, terminated?)

  defp scan_sql(<<_c, rest::binary>>, :bracket, has_token?, terminated?),
    do: scan_sql(rest, :bracket, has_token?, terminated?)
end
