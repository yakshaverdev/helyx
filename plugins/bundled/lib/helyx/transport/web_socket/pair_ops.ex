defmodule Helyx.Transport.WebSocket.PairOps do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Ops, Outbound, Pairing}

  def allowed?(%{authority: nil}), do: true
  def allowed?(%{auth: %{token: nil}}), do: true
  def allowed?(_state), do: false

  # Pairing a client requires an authority with `paired/4`; otherwise its handshake can never succeed.
  def client?("pair.create", %{"kind" => "client"}, state), do: paired?(state.authority)
  def client?(_op, _params, _state), do: true

  defp paired?({mod, _arg}),
    do: Code.ensure_loaded?(mod) and function_exported?(mod, :paired, 4)

  defp paired?(_authority), do: false

  def start(out, id, op, params, pairing) do
    spawn_link(worker(out, id, op, params, pairing))
  end

  defp worker(out, id, op, params, pairing) do
    fn ->
      answer =
        case Pairing.request(pairing, op, params) do
          {:ok, result} -> {:ok, result}
          {:error, code} -> Ops.error(op, to_string(code))
        end

      Outbound.reply(out, id, answer)
    end
  end
end
