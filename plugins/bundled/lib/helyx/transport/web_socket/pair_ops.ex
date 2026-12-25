defmodule Helyx.Transport.WebSocket.PairOps do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Authorize, Ops, Outbound, Pairing}

  # Pairing a client requires an authority with `paired/4`; otherwise its handshake can never succeed.
  def client?("pair.create", %{"kind" => "client"}, state), do: paired?(state.authority)
  def client?(_op, _params, _state), do: true

  defp paired?({mod, _arg}),
    do: Code.ensure_loaded?(mod) and function_exported?(mod, :paired, 4)

  defp paired?(_authority), do: false

  def start(out, id, op, params, pairing, authority, auth) do
    spawn_link(fn ->
      case Authorize.check(authority, auth, :operator, params) do
        :ok -> Outbound.reply(out, id, run_pairing(pairing, op, params))
        other -> Authorize.answer(out, id, op, other)
      end
    end)
  end

  defp run_pairing(pairing, op, params) do
    case Pairing.request(pairing, op, params) do
      {:ok, result} -> {:ok, result}
      {:error, code} -> Ops.error(op, to_string(code))
    end
  end
end
