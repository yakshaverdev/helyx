defmodule Helyx.Hub.Api do
  @moduledoc false

  alias Helyx.Hub.{Access, Params, Subscriptions}

  def start_session(arg, opts) do
    {thread_of, core_opts} = Keyword.pop(opts, :thread_of)

    with :ok <- cwd(core_opts[:cwd]),
         {:ok, session} <- Helyx.Sessions.start(arg.core, core_opts) do
      link_thread(arg, session, thread_of)
    end
  end

  defp link_thread(_arg, session, nil), do: {:ok, session}

  defp link_thread(arg, session, thread_of) do
    case safe(fn -> Helyx.Hub.call(arg.hub, {:thread, session.id, thread_of}) end) do
      :ok ->
        {:ok, session}

      error ->
        _ = Helyx.Sessions.stop(session)
        error
    end
  end

  def resume(arg, session_id, opts \\ []) do
    resume_opts =
      [id: session_id, permission_mode: :supervised] ++ Keyword.take(opts, [:interaction_mode])

    case Helyx.Sessions.resume(arg.core, resume_opts) do
      {:ok, session, _origin} -> {:ok, session}
      {:error, reason} when reason in [:not_found, :invalid_id] -> {:error, :session_not_found}
      {:error, _} = error -> error
    end
  end

  def schedules(arg, session_id) do
    with {:ok, rows} <- safe(fn -> Access.Schedules.rows(arg, session_id) end) do
      {:ok, Enum.map(rows, &Helyx.Hub.Schedules.view/1)}
    end
  end

  def delete_schedule(arg, schedule_id),
    do: safe(fn -> Helyx.Hub.call(arg.hub, {:schedule_delete, schedule_id}) end)

  def subscribe(arg, params) do
    case Params.check("hub.subscriptions.create", params) do
      {:ok, {id, fields}} -> subscribed(arg, id, fields)
      code -> {:error, code}
    end
  end

  defp subscribed(arg, id, fields) do
    with {:ok, row} <- safe(fn -> Access.Subscriptions.create_row(arg, id, fields) end) do
      {:ok,
       %{
         subscription: Subscriptions.view(row),
         secret: row.secret,
         path: Subscriptions.path(row)
       }}
    end
  end

  def subscriptions(arg, session_id) do
    with {:ok, rows} <- safe(fn -> Access.Subscriptions.list_rows(arg, session_id) end) do
      {:ok, Enum.map(rows, &Subscriptions.view/1)}
    end
  end

  def unsubscribe(arg, subscription_id),
    do: safe(fn -> Helyx.Hub.call(arg.hub, {:subscription_delete, subscription_id}) end)

  defp cwd(nil), do: :ok
  defp cwd(cwd) when is_binary(cwd), do: :ok
  defp cwd(_cwd), do: {:error, :invalid_cwd}

  defp safe(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, :timeout}
  end
end
