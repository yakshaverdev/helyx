defmodule CodingAgent.Application do
  @moduledoc false
  # Start Recorder before Servers so reverse-order shutdown drains telemetry before the recorder stops.
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [{CodingAgent.Telemetry.Recorder, []}, {Task.Supervisor, name: CodingAgent.Servers}],
      strategy: :one_for_one,
      name: CodingAgent.Supervisor
    )
  end
end
