defmodule Helyx.Tool.Schedule do
  @moduledoc """
  The coordinator tool `schedule`: a Hub wake-up that sends a prompt to a
  session that the user of the calling session owns, at a time, once or
  each period (`Helyx.Hub.schedule/3`, `docs/features/hub.md`, decisions
  11 and 12). The Hub caps hold: 16 schedules of a session, 256 of a user.
  See `docs/features/coordinator.md`.
  """

  @behaviour Helyx.Tool

  alias Helyx.Coordinator
  alias Helyx.Tool.Args

  @impl true
  def name, do: "schedule"

  @impl true
  def concurrent?, do: true

  @impl true
  def description do
    "Schedule a prompt that the server sends to a session at a time, once or each period, " <>
      "also when the session is stopped then. at is in POSIX seconds, UTC. " <>
      "For a local wall-clock time each day, give timezone (an IANA name such as " <>
      "Asia/Kolkata) and local_time (HH:MM), and optionally weekdays (1 is Monday, " <>
      "7 is Sunday) and at, the earliest run; such a schedule takes no every."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "description" => "The id of the session"},
        "at" => %{
          "type" => "integer",
          "description" => "When, in POSIX seconds, from now to #{days()} days on"
        },
        "prompt" => %{
          "type" => "string",
          "description" => "The prompt, at most #{bounds().max_prompt_bytes} bytes"
        },
        "every" => %{
          "type" => "integer",
          "description" => "Optional: the period in seconds, #{every()}"
        },
        "timezone" => %{
          "type" => "string",
          "description" => "Optional: the IANA time zone of local_time, such as Europe/Berlin"
        },
        "local_time" => %{
          "type" => "string",
          "description" => "Optional, with timezone: the local time of each run, HH:MM, 24-hour"
        },
        "weekdays" => %{
          "type" => "array",
          "items" => %{"type" => "integer", "minimum" => 1, "maximum" => 7},
          "minItems" => 1,
          "maxItems" => 7,
          "description" => "Optional, with timezone: the days of the runs, 1 is Monday, 7 Sunday"
        }
      },
      "required" => ["id", "prompt"]
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         true <- Coordinator.id?(args["id"]) || {:error, "the id must be a session id"},
         {:ok, env} <- Coordinator.setup(),
         {:ok, schedule} <-
           made(Helyx.Hub.schedule(env.hub, env.user, params(args), token: env.token)) do
      {:ok,
       "schedule #{schedule.id}: session #{schedule.session} at #{schedule.at}#{period(schedule)}"}
    else
      {:error, text} -> {:error, "schedule: " <> text}
    end
  end

  defp params(args) do
    Map.merge(
      %{"session" => args["id"], "prompt" => args["prompt"]},
      Map.take(args, ["at", "every", "timezone", "local_time", "weekdays"])
    )
  end

  @doc false
  def period(%{timezone: timezone} = schedule) when is_binary(timezone) do
    days = if schedule.weekdays, do: " on weekdays #{Enum.join(schedule.weekdays, ",")}", else: ""
    " each day at #{schedule.local_time} #{timezone}#{days}"
  end

  def period(%{every: nil}), do: " once"
  def period(%{every: every}), do: " each #{every} s"

  defp made({:ok, schedule}), do: {:ok, schedule}

  defp made({:error, :bad_params}),
    do:
      {:error,
       "at must be from now to #{days()} days on, every from #{every()} s, " <>
         "and the prompt not empty; give at, or timezone and local_time (HH:MM) " <>
         "with no every; timezone must be an IANA name and weekdays from 1 to 7"}

  defp made({:error, reason}), do: {:error, Coordinator.text(reason)}

  defp bounds, do: Helyx.Hub.Params.schedule_bounds()
  defp days, do: div(bounds().max_ahead_s, 86_400)
  defp every, do: "#{bounds().every_s.first} to #{bounds().every_s.last}"
end
