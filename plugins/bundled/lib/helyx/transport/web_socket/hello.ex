defmodule Helyx.Transport.WebSocket.Hello do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Authorize, Extension, Frame, Handshake}

  # Check protocol version before auth so mismatched clients know to update.
  def frame(state, %{"protocol" => protocol} = hello) do
    server = Helyx.Transport.WebSocket.protocol()

    if protocol != server do
      refused = %{"type" => "refused", "code" => "protocol", "server_protocol" => server}
      {:stop, {:shutdown, :closed}, 4426, texts(refused), state}
    else
      fields = Map.take(state, [:listener, :pairing, :nonce, :authority, :key])

      case authenticate(fields, hello) do
        {:ok, auth} ->
          {:push, texts(welcome_frame(state, server)), %{state | phase: :open, auth: auth}}

        {:close, code} ->
          close(code, state)
      end
    end
  end

  defp welcome_frame(state, server) do
    case Extension.advertised(state) do
      [] -> %{"type" => "welcome", "protocol" => server}
      extensions -> %{"type" => "welcome", "protocol" => server, "extensions" => extensions}
    end
  end

  def authenticate(%{listener: :public}, %{"token" => token}) when token != nil,
    do: {:close, 4401}

  def authenticate(%{listener: :public} = state, hello), do: Handshake.public(state, hello)

  def authenticate(%{listener: :loopback} = state, hello) do
    with nil <- hello["pair"],
         nil <- hello["signature"],
         :ok <- role(hello),
         {:ok, auth} <- loopback_auth(state, hello) do
      {:ok, auth}
    else
      {:close, code} -> {:close, code}
      _other -> {:close, 4400}
    end
  end

  defp loopback_auth(%{authority: nil} = state, hello) do
    if Authorize.proof?(state.key, state.nonce, hello["proof"]),
      do: {:ok, nil},
      else: {:close, 4401}
  end

  defp loopback_auth(state, hello), do: Authorize.hello(state.authority, state.nonce, hello)

  defp role(%{"role" => "client"}), do: :ok
  defp role(%{"role" => _other}), do: :error
  defp role(_hello), do: :ok

  defp texts(frame), do: [{:text, Frame.encode(frame)}]

  defp close(code, state), do: {:stop, {:shutdown, :closed}, code, state}
end
