defmodule Helyx.Hub.Api do
  @moduledoc false

  alias Helyx.Hub.{Params, Records, Schedules, Subscriptions}

  def start_session(config, opts) do
    {thread_of, core_opts} = Keyword.pop(opts, :thread_of)

    with :ok <- cwd(core_opts[:cwd]),
         {:ok, session} <- Helyx.Sessions.start(config.core, core_opts) do
      link_thread(config, session, thread_of)
    end
  end

  defp link_thread(_config, session, nil), do: {:ok, session}

  defp link_thread(config, session, thread_of) do
    case safe(fn -> Records.set_thread_of(config, session.id, thread_of) end) do
      :ok ->
        {:ok, session}

      error ->
        _ = Helyx.Sessions.stop(session)
        error
    end
  end

  def resume(config, session_id, opts \\ []) do
    resume_opts =
      [id: session_id, permission_mode: :supervised] ++ Keyword.take(opts, [:interaction_mode])

    case Helyx.Sessions.resume(config.core, resume_opts) do
      {:ok, session, _origin} -> {:ok, session}
      {:error, reason} when reason in [:not_found, :invalid_id] -> {:error, :session_not_found}
      {:error, _} = error -> error
    end
  end

  def schedules(config, session_id) do
    with {:ok, rows} <- safe(fn -> Schedules.list(config, session_id) end) do
      {:ok, Enum.map(rows, &Schedules.view/1)}
    end
  end

  def delete_schedule(config, schedule_id),
    do: safe(fn -> Schedules.delete(config, schedule_id) end)

  def subscribe(config, params) do
    case Params.check("hub.subscriptions.create", params) do
      {:ok, {id, fields}} -> subscribed(config, id, fields)
      code -> {:error, code}
    end
  end

  defp subscribed(config, id, fields) do
    with {:ok, row} <- safe(fn -> Subscriptions.create(config, id, fields) end) do
      {:ok,
       %{
         subscription: Subscriptions.view(row),
         secret: row.secret,
         path: Subscriptions.path(row)
       }}
    end
  end

  def subscriptions(config, session_id) do
    with {:ok, rows} <- safe(fn -> Subscriptions.list(config, session_id) end) do
      {:ok, Enum.map(rows, &Subscriptions.view/1)}
    end
  end

  def unsubscribe(config, subscription_id),
    do: safe(fn -> Subscriptions.delete(config, subscription_id) end)

  defp cwd(nil), do: :ok
  defp cwd(cwd) when is_binary(cwd), do: :ok
  defp cwd(_cwd), do: {:error, :invalid_cwd}

  defp safe(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, :timeout}
  end
end
