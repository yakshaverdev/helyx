defmodule Helyx.Hub.Access.Schedules do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.{Params, Schedules}

  def create(arg, {id, fields}) do
    case call(arg, id, fields) do
      {:ok, schedule} -> {:ok, %{"schedule" => wire(Schedules.view(schedule))}}
      other -> Helyx.Hub.Access.error(other)
    end
  end

  def list(arg, id) do
    case rows(arg, id) do
      {:ok, rows} -> {:ok, %{"schedules" => Enum.map(rows, &wire(Schedules.view(&1)))}}
      other -> Helyx.Hub.Access.error(other)
    end
  end

  def rows(arg, id) do
    Hub.call(arg.hub, {:schedule_list, id}, Map.get(arg, :until, :infinity))
  end

  def schedule(arg, params) do
    case Params.check("hub.schedules.create", params) do
      {:ok, {id, fields}} ->
        case call(arg, id, fields) do
          {:ok, row} -> {:ok, Schedules.view(row)}
          other -> other
        end

      code ->
        {:error, code}
    end
  end

  defp call(arg, id, fields) do
    Hub.call(arg.hub, {:schedule_create, id, fields}, Map.get(arg, :until, :infinity))
  end

  defp wire(schedule), do: Helyx.Hub.Access.wire(schedule)
end
