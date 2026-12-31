defmodule Helyx.ProductDB.Extension do
  @moduledoc """
  Opt-in read-only WebSocket extension exposing `"data.query"` over `Helyx.ProductDB`.

  Register in a product's `wire_extensions/0` when Desktop/Mobile screens or
  `helyx mcp` should run read-only queries (such as reading agent-created SQL
  views and refreshing on `Helyx.Changes` topic `"app.data"`). Never exposes writes.
  """

  @behaviour Helyx.Transport.WebSocket.Extension

  alias Helyx.ProductDB

  @max_params 128

  @impl true
  def id, do: "product_db"

  @impl true
  def ops(_opts) do
    %{
      "data.query" => %{
        access: :operator,
        deadline: 10_000,
        params: %{
          "sql" => {:optional, :string},
          "params" => {:optional, &__MODULE__.cast_sql_params/1},
          "max_rows" => {:optional, :int}
        }
      }
    }
  end

  @impl true
  def run("data.query", params, %{core: core} = env, _opts) do
    opts =
      case Map.get(params, "max_rows") do
        n when is_integer(n) -> [max_rows: n]
        _ -> []
      end

    sql = Map.get(params, "sql")
    sql_params = Map.get(params, "params", [])

    result =
      if is_nil(sql) or String.trim(sql) == "" do
        ProductDB.schema(env, opts)
      else
        ProductDB.query(env, sql, sql_params, opts)
      end

    case result do
      {:ok, %{columns: columns, rows: rows, truncated: truncated}} ->
        {:ok, %{"columns" => columns, "rows" => rows, "truncated" => truncated}}

      {:error, reason}
      when reason in [:invalid_options, :invalid_params, :empty_sql, :multiple_statements] ->
        {:error, "invalid_params", format_error(reason, core)}

      {:error, :timeout} ->
        {:error, "timeout", "query timed out"}

      {:error, reason} ->
        {:error, "query_failed", format_error(reason, core)}
    end
  end

  @doc false
  def cast_sql_params(list) when is_list(list) and length(list) <= @max_params do
    if Enum.all?(list, &valid_sql_param?/1) do
      {:ok, list}
    else
      :error
    end
  end

  def cast_sql_params(_other), do: :error

  defp valid_sql_param?(v)
       when is_binary(v) or is_integer(v) or is_float(v) or is_boolean(v) or is_nil(v),
       do: true

  defp valid_sql_param?(_other), do: false

  defp format_error(reason, _core) when is_binary(reason), do: reason
  defp format_error(:no_product_db, _core), do: "no product database is configured"
  defp format_error(:multiple_statements, _core), do: "only a single SQL statement is allowed"
  defp format_error(:empty_sql, _core), do: "sql must not be empty"
  defp format_error(:invalid_options, _core), do: "max_rows must be an integer between 1 and 500"
  defp format_error(:invalid_params, _core), do: "invalid SQL parameters or parameter count"
  defp format_error(:invalid_result_value, _core), do: "query returned an unrepresentable value"
  defp format_error(:result_too_large, _core), do: "query column metadata exceeds response limit"
  defp format_error(reason, _core), do: "query failed: #{inspect(reason)}"
end
