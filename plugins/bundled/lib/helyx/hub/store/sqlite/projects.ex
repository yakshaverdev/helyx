defmodule Helyx.Hub.Store.SQLite.Projects do
  @moduledoc false

  import Helyx.Hub.Store.SQLite.Query

  alias Helyx.Hub.Store.SQLite.Tables

  @select Tables.select_sql(:projects)

  def projects(db, owner) do
    with {:ok, rows} <- all(db, @select <> " WHERE owner = ?1 ORDER BY name", [owner]),
         do: {:ok, Enum.map(rows, &row/1)}
  end

  defp row(values), do: Tables.row(:projects, values)

  def put_project(db, project, max, deadline) do
    transaction(db, deadline, fn ->
      with {:ok, [count, taken]} <- counts(db, project.owner, project.name),
           do: insert(db, project, count < max, taken == 0)
    end)
  end

  defp counts(db, owner, name) do
    one(
      db,
      "SELECT count(*), count(*) FILTER (WHERE name = ?2) FROM projects WHERE owner = ?1",
      [owner, name]
    )
  end

  defp insert(_db, _project, false = _room, _free), do: {:error, :too_many_projects}
  defp insert(_db, _project, true, false = _free), do: {:error, :name_taken}

  defp insert(db, p, true, true),
    do: run(db, Tables.insert(:projects), [p.id, p.owner, p.name, p.created_at, p.icon])

  # `changes` holds `:name`, `:icon`, or both; the keys come from `Helyx.Hub.Params`.
  def update_project(db, owner, project_id, changes, deadline) do
    {sets, values} =
      changes
      |> Enum.with_index(3)
      |> Enum.map(fn {{column, value}, n} -> {"#{column} = ?#{n}", value} end)
      |> Enum.unzip()

    sql = "UPDATE projects SET #{Enum.join(sets, ", ")} WHERE owner = ?1 AND id = ?2"

    transaction(db, deadline, fn ->
      with :ok <- name_free(db, owner, project_id, changes),
           :ok <- run(db, sql, [owner, project_id | values]),
           do: changed(db)
    end)
  end

  defp name_free(db, owner, project_id, %{name: name}) do
    taken = "SELECT count(*) FROM projects WHERE owner = ?1 AND id != ?2 AND name = ?3"

    case one(db, taken, [owner, project_id, name]) do
      {:ok, [0]} -> :ok
      {:ok, [_taken]} -> {:error, :name_taken}
      error -> error
    end
  end

  defp name_free(_db, _owner, _project_id, _changes), do: :ok

  def delete_project(db, owner, project_id, deadline) do
    sql = "DELETE FROM projects WHERE owner = ?1 AND id = ?2"
    delete(db, deadline, sql, [owner, project_id])
  end

  def project(db, owner, project_id) do
    case one(db, @select <> " WHERE owner = ?1 AND id = ?2", [owner, project_id]) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> {:ok, row(row)}
      error -> error
    end
  end
end
