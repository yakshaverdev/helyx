defmodule Helyx.Hub.Store.SQLite.Projects do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Helyx.Hub.Store.SQLite.Tables

  @select Tables.select_sql(:projects)

  def projects(db) do
    with {:ok, rows} <- all(db, @select <> " ORDER BY name", []),
         do: {:ok, Enum.map(rows, &row/1)}
  end

  defp row(values), do: Tables.row(:projects, values)

  def put_project(db, project, max, deadline) do
    transaction(db, deadline, fn conn ->
      with {:ok, [count, taken]} <- counts(conn, project.name),
           do: insert(conn, project, count < max, taken == 0)
    end)
  end

  defp counts(db, name) do
    one(db, "SELECT count(*), count(*) FILTER (WHERE name = ?1) FROM projects", [name])
  end

  defp insert(_db, _project, false = _room, _free), do: {:error, :too_many_projects}
  defp insert(_db, _project, true, false = _free), do: {:error, :name_taken}

  defp insert(db, p, true, true),
    do: run(db, Tables.insert(:projects), [p.id, p.name, p.created_at, p.icon])

  # `changes` holds `:name`, `:icon`, or both; the keys come from `Helyx.Hub.Params`.
  def update_project(db, project_id, changes, deadline) do
    {sets, values} =
      changes
      |> Enum.with_index(2)
      |> Enum.map(fn {{column, value}, n} -> {"#{column} = ?#{n}", value} end)
      |> Enum.unzip()

    sql = "UPDATE projects SET #{Enum.join(sets, ", ")} WHERE id = ?1"

    transaction(db, deadline, fn conn ->
      with :ok <- name_free(conn, project_id, changes),
           :ok <- run(conn, sql, [project_id | values]),
           :ok <- changed(conn),
           do: project(conn, project_id)
    end)
  end

  defp name_free(db, project_id, %{name: name}) do
    taken = "SELECT count(*) FROM projects WHERE id != ?1 AND name = ?2"

    case one(db, taken, [project_id, name]) do
      {:ok, [0]} -> :ok
      {:ok, [_taken]} -> {:error, :name_taken}
      error -> error
    end
  end

  defp name_free(_db, _project_id, _changes), do: :ok

  def delete_project(db, project_id, deadline) do
    delete(db, deadline, "DELETE FROM projects WHERE id = ?1", [project_id])
  end

  def project(db, project_id) do
    case one(db, @select <> " WHERE id = ?1", [project_id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> {:ok, row(row)}
      error -> error
    end
  end
end
