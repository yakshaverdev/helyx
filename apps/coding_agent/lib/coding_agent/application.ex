defmodule CodingAgent.Application do
  @moduledoc false
  # Start Recorder before Servers so reverse-order shutdown drains telemetry before the recorder stops.
  use Application

  @impl true
  def start(_type, _args) do
    configure_services()

    Supervisor.start_link(
      [{CodingAgent.Telemetry.Recorder, []}, {Task.Supervisor, name: CodingAgent.Servers}],
      strategy: :one_for_one,
      name: CodingAgent.Supervisor
    )
  end

  # Wire the single-Core service names once at boot so `CodingAgent.Serve` never
  # mutates or restores application env at runtime.
  defp configure_services do
    hubs = Application.get_env(:helyx_plugins, :coordinator_hubs, %{})

    if is_map(hubs) and not Map.has_key?(hubs, Helyx.Core) do
      Application.put_env(
        :helyx_plugins,
        :coordinator_hubs,
        Map.put(hubs, Helyx.Core, CodingAgent.Serve.hub_name())
      )
    end

    if Application.fetch_env(:helyx_plugins, :notify_hook_push) == :error do
      Application.put_env(:helyx_plugins, :notify_hook_push, CodingAgent.Serve.push_name())
    end
  end
end
