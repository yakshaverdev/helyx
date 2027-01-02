defmodule Helyx.Tool.DataWrite do
  @moduledoc """
  Snapshotted transactional SQL write tool over the product database (`Helyx.ProductDB`).

  Takes a bounded pre-write snapshot (`VACUUM INTO`), enforces the configured
  DDL policy (`:views_and_indexes` by default) and SQLite authorizer isolation,
  and notifies subscribed clients on `"app.data"` upon commit.
  """

  @behaviour Helyx.Tool

  alias Helyx.ProductDB
  alias Helyx.Tool.Args

  @impl true
  def name, do: "data_write"

  @impl true
  def description do
    "Run a single transactional SQL write (INSERT, UPDATE, DELETE, CREATE/DROP VIEW, CREATE/DROP INDEX, " <>
      "or DDL permitted by product policy) against the product database. Automatically snapshots before " <>
      "mutating and refreshes open UI screens (\"app.data\"). Do not use bash + sqlite3 on the product database."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "sql" => %{
          "type" => "string",
          "description" => "Single SQL write or permitted DDL statement."
        },
        "params" => %{
          "type" => "array",
          "items" => %{},
          "maxItems" => 128,
          "description" =>
            "Optional positional SQL parameters (?1, ?2, ...); scalars only (string, number, boolean, or null)."
        }
      },
      "required" => ["sql"],
      "additionalProperties" => false
    }
  end

  @impl true
  def output_schema do
    %{
      "type" => "object",
      "properties" => %{
        "rows_affected" => %{"type" => "integer"},
        "snapshot" => %{"type" => ["string", "null"]}
      },
      "required" => ["rows_affected", "snapshot"]
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, checked} <- Args.check(args, parameters()) do
      ctx = ProductDB.tool_context()

      case ProductDB.write(ctx, checked["sql"], Map.get(checked, "params", [])) do
        {:ok, %{rows_affected: rows_affected, snapshot: snapshot}} ->
          {:ok, JSON.encode!(%{"rows_affected" => rows_affected, "snapshot" => snapshot})}

        {:error, reason} ->
          {:error, format_error(reason)}
      end
    end
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(:no_product_db), do: "no product database is configured"

  defp format_error(:db_not_running),
    do:
      "product database server is not running (safe mode); fix the app or restart to enable writes"

  defp format_error(:requires_db_server), do: "writes require a running Helyx.DB.Server"
  defp format_error(:multiple_statements), do: "only a single SQL statement is allowed"
  defp format_error(:empty_sql), do: "sql must not be empty"

  defp format_error(:read_only_statement),
    do: "read-only SQL statements must use data_query, not data_write"

  defp format_error(:invalid_params), do: "invalid SQL parameters or parameter count"

  defp format_error(:invalid_result_value),
    do: "statement produced a value that cannot be represented"

  defp format_error(:timeout), do: "write timed out"
  defp format_error(:cancelled), do: "write was cancelled"
  defp format_error(reason), do: "write failed: #{inspect(reason)}"
end
