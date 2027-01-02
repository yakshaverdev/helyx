defmodule Helyx.Plugins.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :duplicate, name: Helyx.Changes.Registry},
      Helyx.Changes.Store,
      Helyx.ApprovalPrompt.SessionGrants,
      Helyx.Transport.WebSocket.ProductExtensions
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Helyx.Plugins.Supervisor)
  end
end
