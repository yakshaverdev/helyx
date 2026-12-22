defmodule Helyx.Hub.Store.SQLite.Tables do
  @moduledoc false

  @columns %{
    users: ~w(id name created_at)a,
    tokens: ~w(id user_id name key created_at)a,
    projects: ~w(id owner name created_at icon)a,
    records: ~w(session_id owner project_id title cwd model prompt active_at visibility archived
         created_at updated_at parent_id parent_kind pinned snoozed_until settled_at archived_at
         last_read_seq)a,
    labels: ~w(session_id label)a,
    schedules: ~w(id owner session_id prompt at every run delivery_id due_at next_try_at last_at
         last_outcome created_at subscription_id timezone local_time weekdays token_id)a,
    subscriptions: ~w(id owner session_id template label secret created_at last_at last_outcome
         token_id)a,
    peers: ~w(name kind public_key created_at)a
  }

  @conversions %{archived: :boolean, pinned: :boolean, weekdays: :weekdays}

  @doc "The columns of `table`, in the order of its rows."
  def columns(table), do: Map.fetch!(@columns, table)

  @doc "The column text of a `SELECT`, each name with `prefix`."
  def select(table, prefix \\ ""),
    do: Enum.map_join(columns(table), ", ", &(prefix <> Atom.to_string(&1)))

  @doc "The `SELECT` of every column of `table`."
  def select_sql(table), do: "SELECT #{select(table)} FROM #{table}"

  @doc "The `INSERT` of a full row of `table`, with one placeholder for each column."
  def insert(table) do
    marks = Enum.map_join(1..length(columns(table)), ", ", &"?#{&1}")
    "INSERT INTO #{table} (#{select(table)}) VALUES (#{marks})"
  end

  @doc "The row of `table` as a map, `values` in the order of its columns."
  def row(table, values), do: table |> columns() |> Enum.zip(values) |> Map.new(&cell/1)

  defp cell({column, value}), do: {column, convert(Map.get(@conversions, column), value)}

  @doc "The stored value of `value` in `column`, the reverse of the conversion of `row/2`."
  def stored(:weekdays, days) when is_list(days), do: Enum.join(days, ",")
  def stored(_column, value), do: value

  defp convert(:boolean, value), do: value == 1
  defp convert(:weekdays, nil), do: nil

  defp convert(:weekdays, days),
    do: days |> String.split(",") |> Enum.map(&String.to_integer/1)

  defp convert(nil, value), do: value
end
