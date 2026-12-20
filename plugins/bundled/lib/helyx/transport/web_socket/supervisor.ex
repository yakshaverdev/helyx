defmodule Helyx.Transport.WebSocket.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(core), do: Supervisor.start_link(__MODULE__, core)

  @impl Supervisor
  def init(core) do
    Helyx.MCPServer.ensure_table(core)
    Supervisor.init([], strategy: :one_for_one, auto_shutdown: :any_significant)
  end
end
