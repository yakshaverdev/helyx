defmodule Helyx.ProductDB.SQL do
  @moduledoc false
  # SQLite safety helpers for `Helyx.ProductDB`: single-statement validation,
  # parameter/value normalization, Exqlite authorizer deny lists, streaming row
  # & byte caps, and repeating `Sqlite3.cancel/1` deadline watchdogs.

  alias Exqlite.Sqlite3

  @max_params 128
  @default_max_rows 200
  @hard_max_rows 500
  @default_max_bytes 48 * 1024
  @default_query_timeout_ms 5_000
  @default_write_timeout_ms 15_000
  @cancel_retry_ms 25
  @min_i64 -9_223_372_036_854_775_808
  @max_i64 9_223_372_036_854_775_807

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

  # Shared writer connections always deny cross-DB, transaction/savepoint escape,
  # virtual tables, triggers, and temp objects (which would shadow real tables
  # for subsequent trusted Elixir transactions).
  @write_base_deny_actions [
    :attach,
    :detach,
    :pragma,
    :transaction,
    :savepoint,
    :create_vtable,
    :drop_vtable,
    :create_trigger,
    :drop_trigger,
    :create_temp_table,
    :drop_temp_table,
    :create_temp_view,
    :drop_temp_view,
    :create_temp_index,
    :drop_temp_index,
    :create_temp_trigger,
    :drop_temp_trigger
  ]

  @write_table_ddl_deny_actions [
    :create_table,
    :drop_table,
    :alter_table
  ]

  @write_all_ddl_deny_actions @write_table_ddl_deny_actions ++
                                [
                                  :create_view,
                                  :drop_view,
                                  :create_index,
                                  :drop_index,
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

  @doc "Extracts the first uppercase SQL keyword after optional UTF-8 BOM, whitespace, and comments."
  @spec leading_keyword(String.t()) :: String.t() | nil
  def leading_keyword(sql) when is_binary(sql) do
    sql
    |> strip_bom()
    |> skip_ws_and_comments()
    |> take_word("")
    |> case do
      "" -> nil
      word -> String.upcase(word)
    end
  end

  @doc "Validates that `sql` contains exactly one non-empty SQL statement."
  @spec single_statement(term()) ::
          {:ok, String.t()} | {:error, :empty_sql | :multiple_statements | :invalid_sql}
  def single_statement(sql) when is_binary(sql) do
    clean = strip_bom(sql)

    case scan_sql(clean, :normal, false, false) do
      {:ok, true} -> {:ok, String.trim(clean)}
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

  @doc "Checks parameter count and binds safely without raising `ArgumentError`."
  @spec safe_bind(Sqlite3.statement(), [term()]) :: :ok | {:error, :invalid_params | term()}
  def safe_bind(stmt, params) do
    case Sqlite3.bind_parameter_count(stmt) do
      expected when is_integer(expected) and expected == length(params) ->
        Sqlite3.bind(stmt, params)

      {:ok, expected} when is_integer(expected) and expected == length(params) ->
        Sqlite3.bind(stmt, params)

      _other ->
        {:error, :invalid_params}
    end
  rescue
    ArgumentError -> {:error, :invalid_params}
  end

  @doc "Steps a statement without letting non-finite float `ArgumentError` crash the caller."
  @spec safe_step(Sqlite3.db(), Sqlite3.statement()) ::
          :done | {:row, [term()]} | {:error, :invalid_result_value | term()}
  def safe_step(conn, stmt) do
    Sqlite3.step(conn, stmt)
  rescue
    ArgumentError -> {:error, :invalid_result_value}
  end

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

  @doc "Streams rows from a prepared statement under row, byte, and deadline caps."
  @spec stream_rows(Sqlite3.db(), Sqlite3.statement(), pos_integer(), pos_integer(), integer()) ::
          {:ok, %{columns: [String.t()], rows: [[term()]], truncated: boolean()}}
          | {:error, term()}
  def stream_rows(conn, stmt, max_rows, max_bytes, deadline) do
    with {:ok, columns} <- Sqlite3.columns(conn, stmt) do
      base_bytes =
        IO.iodata_length(
          JSON.encode_to_iodata!(%{"columns" => columns, "rows" => [], "truncated" => false})
        )

      if base_bytes > max_bytes do
        {:error, :result_too_large}
      else
        ctx = %{
          conn: conn,
          stmt: stmt,
          columns: columns,
          max_rows: max_rows,
          max_bytes: max_bytes,
          deadline: deadline
        }

        step_rows(ctx, [], 0, base_bytes)
      end
    end
  end

  @doc "Returns true when a monotonic millisecond deadline has elapsed."
  @spec expired?(integer()) :: boolean()
  def expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  @doc """
  Runs `fun.()` with a synchronized watchdog monitoring `requester` and
  `deadline`. Repeats `Sqlite3.cancel/1` until `fun.()` finishes so a cancel
  fired before the first `step/2` cannot be lost.
  """
  @spec with_cancel_watchdog(Sqlite3.db(), pid(), integer(), (-> result)) ::
          result | {:error, :timeout | :cancelled}
        when result: var
  def with_cancel_watchdog(conn, requester, deadline, fun)
      when is_reference(conn) and is_pid(requester) and is_integer(deadline) and
             is_function(fun, 0) do
    cond do
      not Process.alive?(requester) ->
        {:error, :cancelled}

      expired?(deadline) ->
        {:error, :timeout}

      true ->
        run_with_watchdog(conn, requester, deadline, fun)
    end
  end

  defp run_with_watchdog(conn, requester, deadline, fun) do
    executor = self()
    done_ref = make_ref()
    # 0 = active, 1 = timeout, 2 = requester died
    cancel_state = :atomics.new(1, [])

    {watchdog, w_mon} =
      spawn_monitor(fn ->
        exec_mon = Process.monitor(executor)
        req_mon = if requester == executor, do: exec_mon, else: Process.monitor(requester)
        wait_ms = max(deadline - System.monotonic_time(:millisecond), 0)

        ctx = %{
          conn: conn,
          executor: executor,
          requester: requester,
          exec_mon: exec_mon,
          req_mon: req_mon,
          done_ref: done_ref,
          cancel_state: cancel_state
        }

        watchdog_wait(ctx, wait_ms)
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

    map_cancel_result(result, :atomics.get(cancel_state, 1))
  end

  defp watchdog_wait(ctx, wait_ms) do
    %{
      conn: conn,
      executor: executor,
      requester: requester,
      exec_mon: exec_mon,
      req_mon: req_mon,
      done_ref: done_ref,
      cancel_state: cancel_state
    } = ctx

    receive do
      ^done_ref ->
        demonitor_all(exec_mon, req_mon)
        :ok

      {:DOWN, ^exec_mon, :process, ^executor, _reason} ->
        if req_mon != exec_mon, do: Process.demonitor(req_mon, [:flush])
        :atomics.put(cancel_state, 1, 2)
        _ = Sqlite3.cancel(conn)
        :ok

      {:DOWN, ^req_mon, :process, ^requester, _reason} ->
        :atomics.put(cancel_state, 1, 2)
        watchdog_cancel_loop(conn, done_ref, exec_mon, executor)
    after
      wait_ms ->
        if req_mon != exec_mon, do: Process.demonitor(req_mon, [:flush])
        :atomics.put(cancel_state, 1, 1)
        watchdog_cancel_loop(conn, done_ref, exec_mon, executor)
    end
  end

  defp watchdog_cancel_loop(conn, done_ref, exec_mon, executor) do
    _ = Sqlite3.cancel(conn)

    receive do
      ^done_ref ->
        Process.demonitor(exec_mon, [:flush])
        :ok

      {:DOWN, ^exec_mon, :process, ^executor, _reason} ->
        _ = Sqlite3.cancel(conn)
        :ok
    after
      @cancel_retry_ms -> watchdog_cancel_loop(conn, done_ref, exec_mon, executor)
    end
  end

  defp demonitor_all(exec_mon, exec_mon), do: Process.demonitor(exec_mon, [:flush])

  defp demonitor_all(exec_mon, req_mon) do
    Process.demonitor(exec_mon, [:flush])
    Process.demonitor(req_mon, [:flush])
  end

  defp map_cancel_result({:error, _}, 1), do: {:error, :timeout}
  defp map_cancel_result({:error, _}, 2), do: {:error, :cancelled}
  defp map_cancel_result(result, _state), do: result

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

  defp normalize_param(val) when is_integer(val) and val >= @min_i64 and val <= @max_i64,
    do: {:ok, val}

  defp normalize_param(val) when is_binary(val) or is_float(val) or is_nil(val), do: {:ok, val}
  defp normalize_param(_other), do: :error

  defp step_rows(ctx, acc, count, bytes) do
    if expired?(ctx.deadline) do
      {:error, :timeout}
    else
      do_step_row(ctx, acc, count, bytes)
    end
  end

  defp do_step_row(ctx, acc, count, bytes) do
    case safe_step(ctx.conn, ctx.stmt) do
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
    remaining = ctx.max_bytes - bytes

    if raw_row_exceeds_budget?(raw_row, remaining) do
      {:ok, %{columns: ctx.columns, rows: Enum.reverse(acc), truncated: true}}
    else
      encode_and_append_row(ctx, acc, count, bytes, raw_row)
    end
  end

  defp encode_and_append_row(ctx, acc, count, bytes, raw_row) do
    row = Enum.map(raw_row, &normalize_value/1)
    row_bytes = IO.iodata_length(JSON.encode_to_iodata!(row)) + 1

    if bytes + row_bytes > ctx.max_bytes do
      {:ok, %{columns: ctx.columns, rows: Enum.reverse(acc), truncated: true}}
    else
      step_rows(ctx, [row | acc], count + 1, bytes + row_bytes)
    end
  end

  # Pre-check raw binary cell sizes before UTF-8/base64/JSON encoding to bound memory and CPU.
  defp raw_row_exceeds_budget?(raw_row, remaining) do
    Enum.reduce_while(raw_row, 0, fn cell, sum ->
      next = sum + min_encoded_bytes(cell)
      if next > remaining, do: {:halt, :exceeded}, else: {:cont, next}
    end) == :exceeded
  end

  defp min_encoded_bytes(val) when is_binary(val), do: byte_size(val) + 2
  defp min_encoded_bytes(_val), do: 2

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(bin), do: bin

  defp skip_ws_and_comments(<<0xEF, 0xBB, 0xBF, rest::binary>>),
    do: skip_ws_and_comments(rest)

  defp skip_ws_and_comments(<<c, rest::binary>>) when c in [?\s, ?\t, ?\r, ?\n, ?\f, ?\v],
    do: skip_ws_and_comments(rest)

  defp skip_ws_and_comments(<<"--", rest::binary>>),
    do: rest |> drop_line_comment() |> skip_ws_and_comments()

  defp skip_ws_and_comments(<<"/*", rest::binary>>),
    do: rest |> drop_block_comment() |> skip_ws_and_comments()

  defp skip_ws_and_comments(rest), do: rest

  defp drop_line_comment(<<>>), do: <<>>
  defp drop_line_comment(<<"\n", rest::binary>>), do: rest
  defp drop_line_comment(<<_c, rest::binary>>), do: drop_line_comment(rest)

  defp drop_block_comment(<<>>), do: <<>>
  defp drop_block_comment(<<"*/", rest::binary>>), do: rest
  defp drop_block_comment(<<_c, rest::binary>>), do: drop_block_comment(rest)

  defp take_word(<<c, rest::binary>>, acc) when c in ?a..?z or c in ?A..?Z or c == ?_,
    do: take_word(rest, <<acc::binary, c>>)

  defp take_word(_rest, acc), do: acc

  # Quote- and comment-aware SQL scanner rejecting multiple statements.
  defp scan_sql(<<>>, _state, has_token?, _terminated?), do: {:ok, has_token?}

  defp scan_sql(<<0xEF, 0xBB, 0xBF, rest::binary>>, :normal, has_token?, terminated?),
    do: scan_sql(rest, :normal, has_token?, terminated?)

  defp scan_sql(<<c, rest::binary>>, :normal, has_token?, terminated?)
       when c in [?\s, ?\t, ?\r, ?\n, ?\f, ?\v],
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
