defmodule Helyx.Hub.Connections do
  @moduledoc false

  alias Helyx.Transport.WebSocket

  def init(state), do: Map.put(state, :connections, %{})

  # `token` is nil for the server token.
  def add(state, pid, user, token) do
    ref = Process.monitor(pid)
    %{state | connections: Map.put(state.connections, ref, %{pid: pid, user: user, token: token})}
  end

  def down(state, ref), do: %{state | connections: Map.delete(state.connections, ref)}

  def close_token(state, token_id), do: close(state, &(&1.token == token_id))

  def close_user(state, user_id), do: close(state, &(&1.user == user_id))

  def close_others(state, keep), do: close(state, &(&1.user not in keep))

  defp close(state, which?) do
    for {_ref, connection} <- state.connections,
        which?.(connection),
        do: WebSocket.close(connection.pid, 4403)

    state
  end
end
