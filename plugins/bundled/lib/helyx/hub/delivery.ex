defmodule Helyx.Hub.Delivery do
  @moduledoc false

  alias Helyx.Hub
  alias Helyx.Hub.{RecordFeed, Wake}
  alias Helyx.Hub.Store.SQLite

  @retry_s 30
  @unattended_at_most %{permission_mode: :supervised, interaction_mode: :default}

  def run(hub, core, db, row) do
    session = %Helyx.Session{id: row.session_id, core: core}

    with :ok <- running(hub, core, db, session, row),
         :ok <- decide(db, row) do
      send_prompt(hub, core, db, session, row)
    end

    :ok
  end

  defp running(hub, core, db, session, row) do
    if Helyx.Session.pid(session), do: :ok, else: resume(hub, core, db, session, row)
  end

  defp resume(hub, core, db, session, row) do
    with :ok <- place(db, row) do
      case Helyx.Sessions.resume(core, id: session.id, permission_mode: :supervised) do
        {:ok, _resumed, _origin} ->
          :ok

        {:error, reason} ->
          _ = handle_resume_error(hub, db, row, failed(reason))
          :stop
      end
    end
  end

  defp place(db, row) do
    deadline = Hub.deadline()

    with :ok <- holds(db, row),
         :ok <- alive(db, row, deadline),
         :ok <- writable(db, row) do
      :ok
    else
      :refused -> refuse(db, row, deadline)
      error -> error
    end
  end

  # Persist `unconfirmed` via CAS before sending so delivery remains at-most-once across crashes.
  @doc false
  def decide(db, row) do
    deadline = Hub.deadline()

    with :ok <- alive(db, row, deadline),
         :ok <- writable(db, row) do
      Wake.write_schedule(db, row, Wake.outcome(row, "unconfirmed", now()), deadline)
    else
      :refused -> refuse(db, row, deadline)
      error -> error
    end
  end

  defp handle_resume_error(_hub, db, row, :wake_retry),
    do: retry(db, row, Hub.deadline())

  defp handle_resume_error(_hub, db, row, :wake_refused),
    do: refuse(db, row, Hub.deadline())

  defp handle_resume_error(hub, db, row, :wake_gone) do
    deadline = Hub.deadline()
    result = refuse(db, row, deadline)
    _ = SQLite.delete_record(db, row.session_id, deadline)
    notify_feed(hub, &RecordFeed.notify_removed(&1, row.session_id))
    result
  end

  defp failed(:too_many_sessions), do: :wake_retry
  defp failed(:editing), do: :wake_retry
  defp failed(:open_timeout), do: :wake_retry
  defp failed(:busy), do: :wake_retry
  defp failed(:timeout), do: :wake_retry
  defp failed(:failed), do: :wake_retry
  defp failed(:not_found), do: :wake_gone
  defp failed(:session_not_found), do: :wake_gone
  defp failed(_reason), do: :wake_refused

  # Only `:turn_running`, `:queue_full`, `:mode_exceeded`, and load failures prove the session
  # took nothing; crashes or exits leave `:unconfirmed` so at-most-once delivery is preserved.
  defp send_prompt(hub, core, db, session, row) do
    result =
      Helyx.Send.text(
        session,
        &prompt(&1, row),
        fn -> reload(core, db, row) end
      )

    case result do
      :ok ->
        if answered(db, row, :delivered) == :ok do
          notify_feed(hub, &RecordFeed.notify_changed(&1, row.session_id))
        end

      {:error, busy} when busy in [:turn_running, :queue_full, :mode_exceeded] ->
        answered(db, row, :back)

      {:error, {:load, reason}} ->
        abandoned(db, row, reason)

      {:error, :session_not_found} ->
        answered(db, row, :unconfirmed)

      :exit ->
        answered(db, row, :unconfirmed)
    end
  end

  defp notify_feed(hub, fun) do
    fun.(Hub.config!(hub))
  catch
    :exit, _reason -> :ok
  end

  defp reload(core, db, row) do
    case writable(db, row) do
      :ok -> resume_reloaded(core, row)
      :refused -> {:error, {:load, :refused}}
      {:error, reason} -> {:error, {:load, reason}}
    end
  end

  defp resume_reloaded(core, row) do
    case Helyx.Sessions.resume(core, id: row.session_id, permission_mode: :supervised) do
      {:ok, loaded, _origin} -> {:ok, loaded}
      {:error, reason} -> {:error, {:load, reason}}
    end
  end

  # Post-decide load failures must update the post-decide row (`run + 1`, `unconfirmed`).
  defp abandoned(db, row, reason) do
    case failed(reason) do
      :wake_retry -> answered(db, row, :back)
      _gone_or_refused -> answered(db, row, :refused)
    end
  end

  @doc false
  def answered(db, row, answer) do
    sent = %{run: row.run + 1, last_outcome: "unconfirmed"}
    deadline = Hub.deadline()
    do_answered(db, row, sent, answer, deadline)
  end

  defp do_answered(db, row, sent, :delivered, deadline) do
    at = now()

    with :ok <- SQLite.update_schedule(db, row.id, sent, %{last_outcome: "delivered"}, deadline),
         do: Wake.settle_subscription(db, row, "delivered", at, deadline)
  end

  defp do_answered(db, row, sent, :back, deadline) do
    before = Map.take(row, [:at, :run, :delivery_id, :due_at, :last_at, :last_outcome])
    changes = Map.put(before, :next_try_at, now() + @retry_s)
    SQLite.update_schedule(db, row.id, sent, changes, deadline)
  end

  defp do_answered(db, row, sent, :refused, deadline) do
    at = now()

    case SQLite.update_schedule(db, row.id, sent, Wake.refused(row, at), deadline) do
      :ok -> Wake.settle_subscription(db, row, "refused", at, deadline)
      other -> other
    end
  end

  defp do_answered(db, row, _sent, :unconfirmed, deadline),
    do: Wake.settle_subscription(db, row, "unconfirmed", now(), deadline)

  defp holds(db, row) do
    case SQLite.schedule(db, row.id) do
      {:ok, %{run: run, next_try_at: at}} when run == row.run and at == row.next_try_at -> :ok
      {:ok, _} -> {:error, :stale}
      error -> error
    end
  end

  defp writable(db, row) do
    case SQLite.exists?(db, row.session_id) do
      {:ok, true} -> :ok
      {:ok, false} -> :refused
      error -> error
    end
  end

  defp alive(db, row, deadline) do
    if Wake.past_life?(row, now()) do
      at = now()

      case Wake.write_schedule(db, row, Wake.outcome(row, "missed", at), deadline) do
        :ok -> _ = Wake.settle_subscription(db, row, "missed", at, deadline)
        _stale -> :ok
      end

      {:error, :missed}
    else
      :ok
    end
  end

  defp retry(db, row, deadline) do
    _ = Wake.write_schedule(db, row, %{next_try_at: now() + @retry_s}, deadline)
    {:error, :retry}
  end

  defp refuse(db, row, deadline) do
    at = now()

    case Wake.write_schedule(db, row, Wake.refused(row, at), deadline) do
      :ok -> _ = Wake.settle_subscription(db, row, "refused", at, deadline)
      _stale -> :ok
    end

    {:error, :refused}
  end

  defp prompt(session, row) do
    opts = [
      origin: %{kind: :product, id: row.delivery_id},
      at_most: @unattended_at_most
    ]

    Helyx.Session.send_text(session, :prompt, row.prompt, opts)
  catch
    :exit, _reason -> :exit
  end

  defp now, do: System.os_time(:second)
end
