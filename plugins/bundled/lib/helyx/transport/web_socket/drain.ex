defmodule Helyx.Transport.WebSocket.Drain do
  @moduledoc false
  # Suspends listener and kills pre-upgrade sockets on shutdown so Thousand Island stops promptly.

  use GenServer, shutdown: 5_000

  alias Helyx.Transport.WebSocket.Gate

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl true
  def init(state) do
    Process.flag(:trap_exit, true)
    {:ok, state}
  end

  # Skip if gate or listener already crashed; Thousand Island stops remaining connections.
  @impl true
  def terminate(_reason, {bandit, gate}) do
    if Process.alive?(bandit) and Process.alive?(gate) do
      :ok = ThousandIsland.suspend(bandit)
      {:ok, pids} = ThousandIsland.connection_pids(bandit)
      for pid <- pids -- Gate.close(gate), do: Process.exit(pid, :kill)
    end
  end
end
