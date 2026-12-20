defmodule Helyx.Transport.WebSocket.Handshake do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Authorize, Pairing}

  @spec public(map(), map()) :: {:ok, term()} | {:close, 4401 | 4503}
  def public(state, hello) do
    case Pairing.hello(state.pairing, state.nonce, hello, self()) do
      {:ok, "client", name} ->
        Authorize.paired(state.authority, "client", name)

      {:close, code} ->
        {:close, code}
    end
  end
end
