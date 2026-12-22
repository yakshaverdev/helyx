defmodule Helyx.Hub.Delivery do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.Params

  @unattended_limits [permission_mode: :supervised]

  def run(hub, core, row) do
    session = %Helyx.Session{id: row.session_id, core: core}

    with :ok <- running(hub, core, session, row),
         :ok <- Hub.call(hub, {:wake_decide, row}) do
      send_prompt(hub, core, session, row)
    end

    :ok
  end

  defp running(hub, core, session, row) do
    if Helyx.Session.pid(session), do: :ok, else: resume(hub, core, session, row)
  end

  defp resume(hub, core, session, row) do
    with :ok <- Hub.call(hub, {:wake_place, row}) do
      case Helyx.Sessions.resume(
             core,
             [id: session.id, require_limits: true, persist_limits: false] ++ @unattended_limits
           ) do
        {:ok, resumed, _origin} ->
          Hub.call(hub, {:wake_resumed, row, Helyx.Session.pid(resumed)})

        {:error, reason} ->
          _ = Hub.call(hub, {failed(reason), row})
          :stop
      end
    end
  end

  defp failed(:too_many_sessions), do: :wake_retry
  defp failed(:editing), do: :wake_retry
  defp failed(:open_timeout), do: :wake_retry
  defp failed(:busy), do: :wake_retry
  defp failed(:timeout), do: :wake_retry
  defp failed(:failed), do: :wake_retry
  defp failed(:limits_exceeded), do: :wake_retry
  defp failed(:not_found), do: :wake_gone
  defp failed(:session_not_found), do: :wake_gone
  defp failed(_reason), do: :wake_refused

  # Only `:turn_running`, `:queue_full`, `:limits_exceeded`, and load failures prove the session
  # took nothing; crashes or exits leave `:unconfirmed` so at-most-once delivery is preserved.
  defp send_prompt(hub, core, session, row) do
    result =
      Helyx.Send.text(
        session,
        &prompt(&1, row),
        fn -> reload(hub, core, row) end
      )

    case result do
      :ok -> Hub.call(hub, {:wake_outcome, row, {:delivered, Params.cut(row.prompt)}})
      {:error, busy} when busy in [:turn_running, :queue_full, :limits_exceeded] -> back(hub, row)
      {:error, {:load, reason}} -> abandoned(hub, row, reason)
      {:error, :session_not_found} -> unconfirmed(hub, row)
      :exit -> unconfirmed(hub, row)
    end
  end

  defp reload(hub, core, row) do
    case safe_hub_call(hub, {:wake_reload, row}) do
      :ok ->
        resume_reloaded(hub, core, row)

      {:error, reason} ->
        {:error, {:load, reason}}
    end
  end

  defp resume_reloaded(hub, core, row) do
    case Helyx.Sessions.resume(
           core,
           [id: row.session_id, require_limits: true, persist_limits: false] ++ @unattended_limits
         ) do
      {:ok, loaded, _origin} ->
        _ = safe_hub_call(hub, {:wake_resumed, row, Helyx.Session.pid(loaded)})
        {:ok, loaded}

      {:error, reason} ->
        _ = safe_hub_call(hub, :release)
        {:error, {:load, reason}}
    end
  end

  defp safe_hub_call(hub, request) do
    Hub.call(hub, request)
  catch
    :exit, _reason -> {:error, :timeout}
  end

  defp back(hub, row), do: Hub.call(hub, {:wake_outcome, row, :back})
  defp unconfirmed(hub, row), do: Hub.call(hub, {:wake_outcome, row, :unconfirmed})

  # Post-decide load failures must use `:wake_outcome`; `:wake_retry`/`:wake_refused` expect pre-decide `run`.
  defp abandoned(hub, row, reason) do
    case failed(reason) do
      :wake_retry -> back(hub, row)
      _gone_or_refused -> Hub.call(hub, {:wake_outcome, row, :refused})
    end
  end

  defp prompt(session, row) do
    opts = [
      origin: %{kind: :product, id: row.delivery_id},
      limits: @unattended_limits
    ]

    opts =
      if is_binary(row.token_id) and row.token_id != "",
        do: Keyword.put(opts, :grant, row.token_id),
        else: opts

    Helyx.Session.send_text(session, :prompt, row.prompt, opts)
  catch
    :exit, _reason -> :exit
  end
end
