defmodule Helyx.Transport.WebSocket.Hello do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Authorize, Frame, Handshake, Pairing}

  # Check protocol version before auth so mismatched clients know to update.
  def frame(state, %{"protocol" => protocol} = hello) do
    server = Helyx.Transport.WebSocket.protocol()

    if protocol != server do
      refused = %{"type" => "refused", "code" => "protocol", "server_protocol" => server}
      {:stop, {:shutdown, :closed}, 4426, texts(refused), state}
    else
      fields = Map.take(state, [:listener, :pairing, :nonce, :authority, :key])

      case authenticate(fields, hello) do
        {:ok, auth, role, runner} ->
          welcome = texts(%{"type" => "welcome", "protocol" => server})
          state = %{state | phase: :open, auth: auth, role: role, runner: runner}
          {:push, welcome, state}

        {:close, code} ->
          close(code, state)
      end
    end
  end

  def authenticate(%{listener: :public} = state, hello), do: Handshake.public(state, hello)

  def authenticate(%{listener: :loopback} = state, hello) do
    with nil <- hello["pair"],
         nil <- hello["signature"],
         {:ok, role} <- role(hello),
         :ok <- runner(role, hello["runner"]),
         {:ok, auth} <- loopback_auth(state, hello) do
      {:ok, auth, role, hello["runner"]}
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

  defp role(%{"role" => "hands"}), do: {:ok, "hands"}
  defp role(%{"role" => "client"}), do: {:ok, "client"}
  defp role(%{"role" => _other}), do: :error
  defp role(_hello), do: {:ok, "client"}

  defp runner("hands", name), do: if(Pairing.name?(name), do: :ok, else: :error)

  defp runner("client", _name), do: :ok
  defp runner(_role, _name), do: :error

  defp texts(frame), do: Enum.map(Frame.encode(frame), &{:text, &1})

  defp close(code, state), do: {:stop, {:shutdown, :closed}, code, state}
end
