defmodule Helyx.Tool.DataQuery do
  @moduledoc """
  Read-only SQL query tool over the product database (`Helyx.ProductDB`).

  Calling with no `sql` (or `{}`) returns `sqlite_schema` so the agent can
  inspect tables, views, and indexes before querying. Registered as a separate
  tool from `Helyx.Tool.DataWrite` so `Helyx.Hook.Approval` can allow reads
  while gating writes.
  """

  @behaviour Helyx.Tool

  alias Helyx.ProductDB
  alias Helyx.Tool.Args

  @impl true
  def name, do: "data_query"

  @impl true
  def concurrent?, do: true

  @impl true
  def description do
    "Run a read-only SQL query against the product database (supports SQLite JSON functions and views). " <>
      "Omit \"sql\" (pass {}) to inspect sqlite_schema."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "sql" => %{
          "type" => "string",
          "description" =>
            "Single read-only SQL SELECT/WITH/EXPLAIN statement. Omit to inspect sqlite_schema."
        },
        "params" => %{
          "type" => "array",
          "items" => %{},
          "maxItems" => 128,
          "description" =>
            "Optional positional SQL parameters (?1, ?2, ...); scalars only (string, number, boolean, or null)."
        },
        "max_rows" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 500,
          "description" => "Maximum rows to return (default 200, max 500)."
        }
      },
      "additionalProperties" => false
    }
  end

  @impl true
  def output_schema do
    %{
      "type" => "object",
      "properties" => %{
        "columns" => %{"type" => "array", "items" => %{"type" => "string"}},
        "rows" => %{"type" => "array", "items" => %{"type" => "array"}},
        "truncated" => %{"type" => "boolean"}
      },
      "required" => ["columns", "rows", "truncated"]
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, checked} <- Args.check(args, parameters()) do
      ctx = ProductDB.tool_context()
      opts = if is_integer(checked["max_rows"]), do: [max_rows: checked["max_rows"]], else: []
      sql = checked["sql"]

      result =
        if is_nil(sql) or String.trim(sql) == "" do
          ProductDB.schema(ctx, opts)
        else
          ProductDB.query(ctx, sql, Map.get(checked, "params", []), opts)
        end

      case result do
        {:ok, %{columns: columns, rows: rows, truncated: truncated}} ->
          {:ok, JSON.encode!(%{"columns" => columns, "rows" => rows, "truncated" => truncated})}

        {:error, reason} ->
          {:error, format_error(reason)}
      end
    end
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(:no_product_db), do: "no product database is configured"
  defp format_error(:multiple_statements), do: "only a single SQL statement is allowed"
  defp format_error(:empty_sql), do: "sql must not be empty"
  defp format_error(:invalid_params), do: "invalid SQL parameters or parameter count"

  defp format_error(:invalid_result_value),
    do: "query returned a value that cannot be represented (e.g. non-finite float)"

  defp format_error(:result_too_large),
    do: "query column metadata exceeds the response byte limit"

  defp format_error(:timeout), do: "query timed out"
  defp format_error(:cancelled), do: "query was cancelled"
  defp format_error(reason), do: "query failed: #{inspect(reason)}"
end
