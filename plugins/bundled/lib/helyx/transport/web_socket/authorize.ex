defmodule Helyx.Transport.WebSocket.Authorize do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Ops, Outbound}

  @max_token_bytes 64

  def hello({mod, arg}, nonce, hello) do
    with {:ok, token} <- field(hello["token"]),
         {:ok, proof} <- field(hello["proof"]) do
      fields = %{nonce: nonce, token: token, proof: proof, connection: self()}

      case mod.hello(arg, fields) do
        {:ok, auth} -> {:ok, auth}
        :error -> {:close, 4401}
        {:error, :busy} -> {:close, 4503}
      end
    end
  catch
    :exit, _reason -> {:close, 4503}
  end

  defp field(nil), do: {:ok, nil}

  defp field(value) when is_binary(value) and byte_size(value) in 1..@max_token_bytes,
    do: {:ok, value}

  defp field(_value), do: {:close, 4401}

  # Refuse paired peers without a `paired/4` authority so they cannot act as the operator.
  @doc false
  @spec paired({module(), term()} | nil, String.t(), String.t()) ::
          {:ok, term()} | {:close, 4401 | 4503}
  def paired(nil, _kind, _name), do: {:close, 4401}

  def paired({mod, arg}, kind, name) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :paired, 4) do
      case mod.paired(arg, kind, name, self()) do
        {:ok, auth} -> {:ok, auth}
        :error -> {:close, 4401}
        {:error, :busy} -> {:close, 4503}
      end
    else
      {:close, 4401}
    end
  catch
    :exit, _reason -> {:close, 4503}
  end

  @doc false
  @spec proof?((-> binary()) | nil, binary(), term()) :: boolean()
  def proof?(nil, _nonce, _given), do: true

  def proof?(key, nonce, given) when is_binary(given) do
    proof = Base.encode64(:crypto.mac(:hmac, :sha256, key.(), nonce))
    Plug.Crypto.secure_compare(proof, given)
  end

  def proof?(_key, _nonce, _given), do: false

  def worker(conn, out, id, op, params, state) do
    authority = state.authority
    auth = state.auth

    env =
      state
      |> Map.take([:core, :push, :extensions])
      |> Map.put(:authorize, fn target, inner_params ->
        check(authority, auth, target, inner_params)
      end)

    cond do
      Ops.run?(op) and authority == nil ->
        :unknown_op

      Ops.run?(op) ->
        {:ok, fn -> run_authority(conn, out, id, op, params, authority, auth) end}

      true ->
        with {:ok, bound} <- Ops.bind(env, op, params) do
          {:ok,
           fn -> run_bound({conn, out, id}, op, params, bound, env.core, authority, auth) end}
        end
    end
  end

  defp run_authority(conn, out, id, op, params, {mod, arg}, auth) do
    facts = %{slot?: Ops.slot?(op), deadline: Ops.deadline(op)}

    Ops.within(conn, out, id, facts, fn ->
      answer(out, id, op, call(fn -> mod.run(arg, auth, op, params) end))
    end)
  end

  defp run_bound({conn, out, id}, op, params, bound, core, authority, auth) do
    with :ok <- check(authority, auth, bound.access || op, params),
         :ok <- Ops.load(core, op, params) do
      result = Ops.within(conn, out, id, bound, fn -> Ops.run(bound.call) end)
      Outbound.reply(out, id, result)
    else
      other -> answer(out, id, op, other)
    end
  end

  def check(nil, _auth, _target, _params), do: :ok

  def check({mod, arg}, auth, target, params),
    do: call(fn -> mod.check(arg, auth, target, params) end)

  def answer(out, id, op, answer) do
    case answer do
      {:ok, _result} -> Outbound.reply(out, id, answer)
      {:error, _code, _text} -> Outbound.reply(out, id, answer)
      {:error, code} -> Outbound.reply(out, id, Ops.error(op, code))
      :timeout -> Outbound.reply(out, id, Outbound.error("timeout"))
    end
  end

  defp call(fun) do
    fun.()
  catch
    :exit, _reason -> :timeout
  end
end
