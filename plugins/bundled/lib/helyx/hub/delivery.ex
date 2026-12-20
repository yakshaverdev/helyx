defmodule Helyx.Hub.Delivery do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.Params

  def run(hub, core, row) do
    session = %Helyx.Session{id: row.session_id, core: core}

    with :ok <- running(hub, core, session, row),
         :ok <- Hub.call(hub, {:wake_decide, row}) do
      send_prompt(hub, session, row)
    end

    :ok
  end

  defp running(hub, core, session, row) do
    if Helyx.Session.pid(session), do: :ok, else: resume(hub, core, session, row)
  end

  defp resume(hub, core, session, row) do
    with :ok <- Hub.call(hub, {:wake_place, row}) do
      case Helyx.Sessions.resume(core, id: session.id, permission_mode: :supervised) do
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
  defp failed(:not_found), do: :wake_gone
  defp failed(:session_not_found), do: :wake_gone
  defp failed(_reason), do: :wake_refused

  # Only `:turn_running`, `:queue_full`, and load failures prove the session took nothing;
  # crashes or exits leave `:unconfirmed` so at-most-once delivery is preserved.
  defp send_prompt(hub, session, row) do
    result =
      Helyx.Send.text(
        session,
        &prompt(&1, row),
        fn ->
          case Helyx.Hub.resume(hub, row.owner, row.session_id) do
            {:ok, loaded} -> {:ok, loaded}
            {:error, reason} -> {:error, {:load, reason}}
          end
        end
      )

    case result do
      :ok -> Hub.call(hub, {:wake_outcome, row, {:delivered, Params.cut(row.prompt)}})
      {:error, busy} when busy in [:turn_running, :queue_full] -> back(hub, row)
      {:error, {:load, reason}} -> abandoned(hub, row, reason)
      {:error, :session_not_found} -> unconfirmed(hub, row)
      :exit -> unconfirmed(hub, row)
    end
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
    Helyx.Session.send_text(session, :prompt, row.prompt,
      origin: %{kind: :product, id: row.delivery_id}
    )
  catch
    :exit, _reason -> :exit
  end
end
