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

  def worker(conn, out, id, op, params, %{authority: authority, auth: auth} = state) do
    env = state |> Map.take([:core, :push, :mobile, :extensions]) |> Map.put(:grant, grant(auth))

    if Ops.run?(op) do
      {:ok, fn -> run(conn, out, id, op, params, authority, auth) end}
    else
      load = loader(env.core, op, params, authority, auth)

      with {:ok, bound} <- Ops.bind(env, op, params, load) do
        {:ok, fn -> checked({conn, out, id}, op, params, bound, env, authority, auth) end}
      end
    end
  end

  defp grant(%{token: token}) when is_binary(token) and token != "", do: token
  defp grant(_auth), do: nil

  defp run(conn, out, id, op, params, {mod, arg}, auth) do
    facts = %{slot?: Ops.slot?(op), deadline: Ops.deadline(op, true)}

    Ops.within(conn, out, id, facts, fn ->
      answer(out, id, op, call(fn -> mod.run(arg, auth, op, params) end))
    end)
  end

  defp checked({conn, out, id}, op, params, bound, env, authority, auth) do
    case authorize(op, params, bound, env, authority, auth) do
      {:ok, checked, call} -> loaded(conn, out, id, op, checked, call, authority, auth)
      other -> answer(out, id, op, other)
    end
  end

  defp authorize(op, params, %{access: nil} = bound, env, {mod, arg} = authority, auth) do
    with {:ok, checked} <- call(fn -> mod.check(arg, auth, op, params) end) do
      bound =
        if checked === params do
          bound
        else
          {:ok, updated} =
            Ops.bind(env, op, checked, loader(env.core, op, checked, authority, auth))

          updated
        end

      with :ok <- load(env.core, op, checked, authority, auth), do: {:ok, checked, bound}
    end
  end

  defp authorize(_op, params, bound, _env, {mod, arg}, auth) do
    with :ok <- call(fn -> mod.access(arg, auth, bound.access, params) end),
         do: {:ok, params, bound}
  end

  defp load(core, op, params, {mod, arg}, auth) do
    if function_exported?(mod, :load, 4),
      do: call(fn -> mod.load(arg, auth, op, params) end),
      else: Ops.load(core, op, params)
  end

  defp loader(core, op, params, authority, auth) do
    fn session ->
      case load(core, op, params, authority, auth) do
        :ok -> {:ok, session}
        {:error, code, text} -> {:error, code, text}
        {:error, code} -> Ops.error(op, code)
        {:close, 4403} -> Outbound.error("failed")
      end
    end
  end

  defp loaded(conn, out, id, op, params, bound, authority, auth) do
    result =
      Ops.within(conn, out, id, bound, fn ->
        core_call(op, params, bound.call, authority, auth)
      end)

    reply(out, id, op, params, result, authority, auth)
  end

  # Release reserved slot on failure/exit; `result/5` runs outside the op deadline.
  defp core_call(op, params, call, authority, auth) do
    Ops.run(call)
  catch
    kind, reason ->
      if Ops.release?(op), do: release(op, params, authority, auth)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp reply(out, id, "start", params, {:started, result, cwd}, authority, auth),
    do: reply(out, id, "start", Map.put(params, "cwd", cwd), {:ok, result}, authority, auth)

  defp reply(out, id, op, params, {:ok, result} = ok, {mod, arg} = authority, auth) do
    if Ops.result?(op),
      do: answer(out, id, op, call(fn -> mod.result(arg, auth, op, params, result) end)),
      else: plain_reply(out, id, op, params, ok, authority, auth)
  end

  defp reply(out, id, op, params, result, authority, auth),
    do: plain_reply(out, id, op, params, result, authority, auth)

  defp plain_reply(out, id, op, params, result, authority, auth) do
    if Ops.release?(op), do: release(op, params, authority, auth)
    Outbound.reply(out, id, result)
  end

  defp release(op, params, {mod, arg}, auth),
    do: call(fn -> mod.release(arg, auth, op, params) end)

  def subscribe({{mod, arg}, auth}, core, params) do
    case call(fn -> mod.check(arg, auth, "subscribe", params) end) do
      {:ok, params} ->
        {:ok, session, opts} = Ops.subscribe_params(core, params)
        {:ok, session, opts}

      other ->
        other
    end
  end

  def answer(out, id, op, answer) do
    case answer do
      {:ok, _result} -> Outbound.reply(out, id, answer)
      {:error, _code, _text} -> Outbound.reply(out, id, answer)
      {:error, code} -> Outbound.reply(out, id, Ops.error(op, code))
      {:close, 4403} -> Outbound.close(out, 4403)
      :timeout -> Outbound.reply(out, id, Outbound.error("timeout"))
    end
  end

  defp call(fun) do
    fun.()
  catch
    :exit, _reason -> :timeout
  end
end
