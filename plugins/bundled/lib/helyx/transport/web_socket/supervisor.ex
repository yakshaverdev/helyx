defmodule Helyx.Transport.WebSocket.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(core), do: Supervisor.start_link(__MODULE__, core)

  @impl Supervisor
  def init(core) do
    children =
      case Helyx.MCPServer.ensure_table(core) do
        :created -> [{Helyx.MCPServer, {core, nil}}]
        :existing -> []
      end

    Supervisor.init(children, strategy: :one_for_one, auto_shutdown: :any_significant)
  end
end
