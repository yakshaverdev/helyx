defmodule Helyx.Transport.WebSocket.Handshake do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Authorize, Pairing}

  @spec public(map(), map()) ::
          {:ok, term(), String.t(), String.t() | nil} | {:close, 4401 | 4503}
  def public(state, hello) do
    case Pairing.hello(state.pairing, state.nonce, hello, self()) do
      {:ok, "hands", name} ->
        {:ok, nil, "hands", name}

      {:ok, "client", name} ->
        case Authorize.paired(state.authority, "client", name) do
          {:ok, auth} -> {:ok, auth, "client", nil}
          {:close, code} -> {:close, code}
        end

      {:close, code} ->
        {:close, code}
    end
  end
end
