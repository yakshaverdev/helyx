defmodule Helyx.Transport.WebSocket.TLS.Transport do
  @moduledoc false
  # Wraps ThousandIsland SSL transport to bound `:ssl.handshake/2` by `TLS.handshake_ms/0`.

  @behaviour ThousandIsland.Transport

  alias Helyx.Transport.WebSocket.TLS
  alias ThousandIsland.Transports.SSL

  @impl true
  defdelegate listen(port, options), to: SSL

  @impl true
  defdelegate accept(listener), to: SSL

  @impl true
  def handshake(socket) do
    case :ssl.handshake(socket, TLS.handshake_ms()) do
      {:ok, socket, _extensions} -> {:ok, socket}
      other -> other
    end
  end

  @impl true
  defdelegate upgrade(socket, options), to: SSL

  @impl true
  defdelegate controlling_process(socket, pid), to: SSL

  @impl true
  defdelegate recv(socket, length, timeout), to: SSL

  @impl true
  defdelegate send(socket, data), to: SSL

  @impl true
  defdelegate sendfile(socket, filename, offset, length), to: SSL

  @impl true
  defdelegate getopts(socket, options), to: SSL

  @impl true
  defdelegate setopts(socket, options), to: SSL

  @impl true
  defdelegate shutdown(socket, way), to: SSL

  @impl true
  defdelegate close(socket), to: SSL

  @impl true
  defdelegate sockname(socket), to: SSL

  @impl true
  defdelegate peername(socket), to: SSL

  @impl true
  defdelegate peercert(socket), to: SSL

  @impl true
  defdelegate secure?(), to: SSL

  @impl true
  defdelegate getstat(socket), to: SSL

  @impl true
  defdelegate negotiated_protocol(socket), to: SSL

  @impl true
  defdelegate connection_information(socket), to: SSL
end
