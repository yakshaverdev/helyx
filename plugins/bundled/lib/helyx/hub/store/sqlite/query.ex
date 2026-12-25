defmodule Helyx.Hub.Store.SQLite.Query do
  @moduledoc false

  alias Helyx.DB

  def delete(db, deadline, sql, args) do
    transaction(db, deadline, fn conn ->
      with :ok <- run(conn, sql, args), do: changed(conn)
    end)
  end

  def changed(conn) do
    case DB.changes(conn) do
      {:ok, 0} -> {:error, :not_found}
      {:ok, _} -> :ok
      {:error, _} -> {:error, :failed}
    end
  end

  def transaction(db, deadline, body) when is_function(body, 1) do
    case DB.transaction(db, body, deadline: deadline) do
      {:error, reason} when is_binary(reason) -> {:error, error(reason)}
      other -> other
    end
  end

  def read_transaction(db, body) when is_function(body, 1) do
    case DB.read_transaction(db, body) do
      {:error, reason} when is_binary(reason) -> {:error, error(reason)}
      other -> other
    end
  end

  def exec(conn, sql) do
    case DB.exec(conn, sql) do
      :ok -> :ok
      {:error, reason} -> {:error, error(reason)}
    end
  end

  def run(conn, sql, args) do
    case DB.run(conn, sql, args) do
      :ok -> :ok
      {:error, reason} -> {:error, error(reason)}
    end
  end

  def one(db, sql, args) do
    with {:ok, rows} <- all(db, sql, args), do: {:ok, List.first(rows)}
  end

  def all(db, sql, args) do
    case DB.all(db, sql, args) do
      {:ok, _rows} = ok -> ok
      {:error, reason} -> {:error, error(reason)}
    end
  end

  defp error(reason), do: if(DB.busy_error?(reason), do: :busy, else: :failed)
end
