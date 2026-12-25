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
    spawn_link(worker(out, id, op, params, pairing, authority, auth))
  end

  defp worker(out, id, op, params, pairing, authority, auth) do
    fn ->
      case check_operator(authority, auth, params) do
        :ok -> Outbound.reply(out, id, run_pairing(pairing, op, params))
        other -> Authorize.answer(out, id, op, other)
      end
    end
  end

  defp run_pairing(pairing, op, params) do
    case Pairing.request(pairing, op, params) do
      {:ok, result} -> {:ok, result}
      {:error, code} -> Ops.error(op, to_string(code))
    end
  end

  defp check_operator(nil, _auth, _params), do: :ok

  defp check_operator({mod, arg}, auth, params) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :access, 4) do
      try do
        mod.access(arg, auth, :operator, params)
      catch
        :exit, _reason -> :timeout
      end
    else
      {:error, "forbidden"}
    end
  end
end
