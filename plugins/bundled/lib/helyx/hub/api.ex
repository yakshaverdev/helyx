defmodule Helyx.Hub.Api do
  @moduledoc false

  alias Helyx.Hub.Access
  alias Helyx.Hub.{Params, Subscriptions}

  @ops ~w(subscribe history prompt steer follow_up abort set_model set_mode compact answer stop)

  def start_session(arg, user_id, opts) do
    {token, core_opts} = Keyword.pop(opts, :token)
    auth = %{user: user_id, token: token}

    params = %{
      "cwd" => core_opts[:cwd],
      "model" => core_opts[:model],
      "thread_of" => core_opts[:thread_of],
      child_id: child_id(core_opts[:parent])
    }

    with :ok <- cwd(core_opts[:cwd]),
         {:ok, checked} <- check_start(safe(fn -> Access.check(arg, auth, "start", params) end)) do
      core_opts =
        case {is_nil(core_opts[:parent]), checked[:session_id]} do
          {true, id} when is_binary(id) -> Keyword.put(core_opts, :id, id)
          _other -> core_opts
        end

      core_start(arg, auth, params, core_opts)
    end
  end

  defp child_id(%{session_id: session_id, call_id: call_id})
       when is_binary(session_id) and is_binary(call_id),
       do: Helyx.Sessions.child_id(session_id, call_id)

  defp child_id(_other), do: nil

  def resume(arg, user_id, session_id, token \\ nil) do
    auth = %{user: user_id, token: token}

    case safe(fn -> Access.resume(arg, auth, session_id) end) do
      {:ok, session} -> {:ok, session}
      {:close, 4403} -> {:error, :unknown_user}
      {:error, reason} -> {:error, reason}
    end
  end

  defp core_start(arg, auth, params, opts) do
    case Helyx.Sessions.start(arg.core, opts) do
      {:ok, session} ->
        started(arg, auth, params, session)

      {:error, _} = error ->
        _ = safe(fn -> Access.release(arg, auth, "start", params) end)
        error
    end
  end

  # Stop the session if Hub failed to record it; otherwise the default owner would inherit it.
  defp started(arg, auth, params, session) do
    case answer(
           safe(fn -> Access.result(arg, auth, "start", params, %{"session" => session.id}) end)
         ) do
      :ok ->
        {:ok, session}

      error ->
        _ = Helyx.Sessions.stop(session)
        _ = safe(fn -> Access.release(arg, auth, "start", params) end)
        error
    end
  end

  def authorize(arg, user_id, op, params, token \\ nil) when op in @ops,
    do: answer(safe(fn -> Access.check(arg, %{user: user_id, token: token}, op, params) end))

  def owner(arg, session_id) do
    safe(fn -> Helyx.Hub.call(arg.hub, {:owner, session_id}) end)
  end

  def schedules(arg, user_id, session_id) do
    case safe(fn -> Access.Schedules.rows(arg, %{user: user_id, token: nil}, session_id) end) do
      {:ok, rows} -> {:ok, Enum.map(rows, &Helyx.Hub.Schedules.view/1)}
      other -> revoked(other)
    end
  end

  def delete_schedule(arg, user_id, schedule_id) do
    request = {:schedule_delete, %{user: user_id, token: nil}, schedule_id}
    revoked(safe(fn -> Helyx.Hub.call(arg.hub, request) end))
  end

  def subscribe(arg, user_id, params) do
    case Params.check("hub.subscriptions.create", params) do
      {:ok, {id, fields}} -> subscribed(arg, user_id, id, fields)
      code -> {:error, code}
    end
  end

  defp subscribed(arg, user_id, id, fields) do
    request = %{user: user_id, token: nil}

    case revoked(safe(fn -> Access.Subscriptions.create_row(arg, request, id, fields) end)) do
      {:ok, row} ->
        {:ok,
         %{
           subscription: Subscriptions.view(row),
           secret: row.secret,
           path: Subscriptions.path(row)
         }}

      other ->
        other
    end
  end

  def subscriptions(arg, user_id, session_id) do
    case revoked(
           safe(fn ->
             Access.Subscriptions.list_rows(arg, %{user: user_id, token: nil}, session_id)
           end)
         ) do
      {:ok, rows} -> {:ok, Enum.map(rows, &Subscriptions.view/1)}
      other -> other
    end
  end

  def unsubscribe(arg, user_id, subscription_id) do
    request = {:subscription_delete, %{user: user_id, token: nil}, subscription_id}
    revoked(safe(fn -> Helyx.Hub.call(arg.hub, request) end))
  end

  defp revoked(:revoked), do: {:error, :unknown_user}
  defp revoked(other), do: other

  defp cwd(nil), do: :ok
  defp cwd(cwd) when is_binary(cwd), do: :ok
  defp cwd(_cwd), do: {:error, :invalid_cwd}

  defp check_start({:ok, checked}), do: {:ok, checked}
  defp check_start(other), do: answer(other)

  defp answer({:ok, _params_or_result}), do: :ok
  defp answer({:close, 4403}), do: {:error, :unknown_user}
  defp answer({:error, code}) when is_binary(code), do: {:error, String.to_existing_atom(code)}
  defp answer({:error, code}) when is_atom(code), do: {:error, code}

  defp safe(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, :timeout}
  end
end
