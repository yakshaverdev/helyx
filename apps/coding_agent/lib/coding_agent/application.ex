defmodule CodingAgent.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [{Task.Supervisor, name: CodingAgent.Servers}],
      strategy: :one_for_one,
      name: CodingAgent.Supervisor
    )
  end
end
