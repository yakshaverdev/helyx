defmodule Helyx.Hub.Access.Schedules do
  @moduledoc false

  alias Helyx.Hub.{Access, Params, Schedules}

  def create(config, {id, fields}, until \\ :infinity) do
    case Schedules.create(config, id, fields, until) do
      {:ok, schedule} -> {:ok, %{"schedule" => wire(Schedules.view(schedule))}}
      other -> Access.error(other)
    end
  end

  def list(config, id) do
    case Schedules.list(config, id) do
      {:ok, rows} -> {:ok, %{"schedules" => Enum.map(rows, &wire(Schedules.view(&1)))}}
      other -> Access.error(other)
    end
  end

  def schedule(config, params) do
    case Params.check("hub.schedules.create", params) do
      {:ok, {id, fields}} ->
        case Schedules.create(config, id, fields) do
          {:ok, row} -> {:ok, Schedules.view(row)}
          other -> other
        end

      code ->
        {:error, code}
    end
  end

  defp wire(schedule), do: Access.wire(schedule)
end
