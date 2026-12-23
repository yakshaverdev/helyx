defmodule Helyx.Hub.Access.Schedules do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.{Params, Schedules}

  def create(arg, auth, {id, fields}) do
    case call(arg, auth, id, fields) do
      {:ok, schedule} -> {:ok, %{"schedule" => wire(Schedules.view(schedule))}}
      other -> Helyx.Hub.Access.error(other)
    end
  end

  def list(arg, auth, id) do
    case rows(arg, auth, id) do
      {:ok, rows} -> {:ok, %{"schedules" => Enum.map(rows, &wire(Schedules.view(&1)))}}
      other -> Helyx.Hub.Access.error(other)
    end
  end

  def rows(arg, auth, id) do
    exists? = id != nil and Helyx.Hub.Access.found?(arg, id)
    Hub.call(arg.hub, {:schedule_list, auth, id, exists?}, Map.get(arg, :until, :infinity))
  end

  def schedule(arg, user_id, params, token \\ nil) do
    case Params.check("hub.schedules.create", params) do
      {:ok, {id, fields}} ->
        case call(arg, %{user: user_id, token: token}, id, fields) do
          {:ok, row} -> {:ok, Schedules.view(row)}
          :revoked -> {:error, :unknown_user}
          other -> other
        end

      code ->
        {:error, code}
    end
  end

  defp call(arg, auth, id, fields) do
    request = {:schedule_create, auth, id, Helyx.Hub.Access.found?(arg, id), fields}

    Hub.call(arg.hub, request, Map.get(arg, :until, :infinity))
  end

  defp wire(schedule), do: Helyx.Hub.Access.wire(schedule)
end
