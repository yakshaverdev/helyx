defmodule Helyx.Tool.ScheduleDelete do
  @moduledoc """
  Coordinator tool `schedule_delete`: deletes a schedule owned by the calling
  user via `Helyx.Hub.delete_schedule/2`. Unknown or unowned schedules return
  the same missing-schedule error.
  """

  @behaviour Helyx.Tool

  alias Helyx.Coordinator
  alias Helyx.Tool.Args

  @impl true
  def name, do: "schedule_delete"

  @impl true
  def concurrent?, do: true

  @impl true
  def description do
    "Delete a schedule of the user. Its pending wake-up goes, so it sends no later prompt."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "schedule" => %{"type" => "string", "description" => "The id of the schedule"}
      },
      "required" => ["schedule"]
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         true <- Coordinator.id?(args["schedule"]) || {:error, "the id must be a schedule id"},
         {:ok, env} <- Coordinator.setup(),
         :ok <- deleted(Helyx.Hub.delete_schedule(env.hub, args["schedule"])) do
      {:ok, "deleted schedule #{args["schedule"]}"}
    else
      {:error, text} -> {:error, "schedule_delete: " <> text}
    end
  end

  defp deleted(:ok), do: :ok

  defp deleted({:error, :unknown_schedule}),
    do: {:error, "no such schedule, or it is not yours"}

  defp deleted({:error, reason}), do: {:error, Coordinator.text(reason)}
end
