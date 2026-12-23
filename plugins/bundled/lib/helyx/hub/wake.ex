defmodule Helyx.Hub.Wake do
  @moduledoc false

  alias Helyx.Hub.{Delivery, Live, Rules, Schedules}

  @poll_ms 1_000
  @poll_rows 64
  @max_tasks 4
  @life_s 3_600
  @task_ms 120_000
  # Exceeds @task_ms + Hub call timeout so an in-flight call finishes before re-poll.
  @hold_s 150
  @retry_s 30

  def poll_ms, do: @poll_ms

  def init(state) do
    {:ok, sup} = Task.Supervisor.start_link()
    Map.put(state, :wake, %{sup: sup, tasks: %{}, poll: nil})
  end

  def poll(state) do
    if state.wake.poll, do: Process.cancel_timer(state.wake.poll)
    now = System.os_time(:second)

    state =
      case state.store.due(state.db, now, @poll_rows) do
        {:ok, rows} -> Enum.reduce(rows, state, &due(&1, now, &2))
        {:error, _} -> state
      end

    put_in(state.wake.poll, next_poll())
  end

  # Tests disable the timer via `:hub_poll_timer` and drive polls manually.
  defp next_poll do
    if Application.get_env(:helyx_plugins, :hub_poll_timer) != false,
      do: Process.send_after(self(), :wake_poll, @poll_ms)
  end

  defp due(row, now, state) do
    cond do
      past_life?(row, now) ->
        at = now()

        case write(state, row, outcome(row, "missed", at), :infinity) do
          :ok -> _ = settle(state, row, "missed", at, :infinity)
          _stale -> :ok
        end

        state

      busy?(state.wake.tasks, row.session_id) ->
        state

      true ->
        start(state, row, now)
    end
  end

  defp busy?(tasks, session_id),
    do:
      map_size(tasks) >= @max_tasks or Enum.any?(tasks, fn {_, t} -> t.session == session_id end)

  # Persist `next_try_at` before spawning so a crashed Task re-arms automatically.
  defp start(state, row, now) do
    case write(state, row, %{next_try_at: now + @hold_s}, :infinity) do
      :ok ->
        row = %{row | next_try_at: now + @hold_s}
        task = Task.Supervisor.async(state.wake.sup, Delivery, :run, [self(), state.core, row])
        timer = Process.send_after(self(), {:wake_kill, task.ref}, @task_ms)

        entry = %{
          task: task,
          schedule: row.id,
          session: row.session_id,
          owner: row.owner,
          token: row.token_id,
          subscription: row.subscription_id
        }

        put_in(state.wake.tasks[task.ref], Map.put(entry, :timer, timer))

      {:error, _} ->
        state
    end
  end

  def outcome(row, outcome, now) do
    last = %{run: row.run + 1, last_at: now, last_outcome: outcome}

    case next_at(row, now) do
      nil ->
        Map.merge(last, %{delivery_id: nil, due_at: nil, next_try_at: nil})

      at ->
        Map.merge(last, %{at: at, delivery_id: Schedules.new_id(), due_at: at, next_try_at: at})
    end
  end

  # A local wall-clock rule gives the next run in its zone, not a fixed UTC period.
  defp next_at(%{timezone: timezone} = row, now) when is_binary(timezone),
    do: Schedules.next_local_run(max(now, row.at), Schedules.rule(row), Schedules.tz_db())

  defp next_at(%{every: nil}, _now), do: nil

  defp next_at(%{every: every} = row, now),
    do: row.at + every * max(div(now - row.at, every) + 1, 1)

  defp refused(row, now),
    do: %{
      run: row.run + 1,
      last_at: now,
      last_outcome: "refused",
      delivery_id: nil,
      due_at: nil,
      next_try_at: nil
    }

  defp write(state, row, changes, deadline) do
    state.store.update_schedule(
      state.db,
      row.id,
      Map.take(row, [:run, :next_try_at]),
      changes,
      deadline
    )
  end

  defp settle(state, %{subscription_id: sub}, outcome, at, deadline)
       when is_binary(sub) do
    state.store.subscription_sent(state.db, sub, at, outcome, deadline)
  end

  defp settle(_state, _row, _outcome, _at, _deadline), do: :ok

  def serve({:wake_place, row}, caller, deadline, state) do
    with :ok <- holds(state, row),
         :ok <- alive(state, row, deadline),
         :ok <- writable(state, row),
         {:ok, state} <- Live.reserve(state, row.owner, caller, false) do
      {:ok, state}
    else
      :refused -> {refuse(state, row, deadline), state}
      {:error, :too_many_sessions} -> {retry(state, row, deadline), state}
      error -> {error, state}
    end
  end

  def serve({:wake_reload, row}, caller, _deadline, state) do
    with :ok <- writable(state, row),
         {:ok, state} <- Live.reserve(state, row.owner, caller, false) do
      {:ok, state}
    else
      :refused -> {{:error, :refused}, state}
      error -> {error, state}
    end
  end

  def serve({:wake_resumed, row, pid}, caller, _deadline, state),
    do: {:ok, Live.started(state, caller, row.session_id, pid, row.owner)}

  def serve({:wake_retry, row}, caller, deadline, state),
    do: {retry(state, row, deadline), Live.release(state, caller)}

  def serve({:wake_refused, row}, caller, deadline, state),
    do: {refuse(state, row, deadline), Live.release(state, caller)}

  # Persist `unconfirmed` before sending so delivery remains at-most-once across crashes.
  def serve({:wake_decide, row}, _caller, deadline, state) do
    with :ok <- alive(state, row, deadline),
         :ok <- writable(state, row) do
      {write(state, row, outcome(row, "unconfirmed", now()), deadline), state}
    else
      :refused -> {refuse(state, row, deadline), state}
      error -> {error, state}
    end
  end

  def serve({:wake_outcome, row, answer}, _caller, deadline, state) do
    sent = %{run: row.run + 1, last_outcome: "unconfirmed"}
    {answered(state, row, sent, answer, deadline), state}
  end

  defp answered(state, row, sent, {:delivered, head}, deadline) do
    %{store: mod, db: db} = state
    changes = %{last_outcome: "delivered"}
    at = now()

    with :ok <- mod.update_schedule(db, row.id, sent, changes, deadline),
         :ok <- settle(state, row, "delivered", at, deadline),
         do: mod.touch_record(db, row.session_id, at, head, deadline)
  end

  defp answered(state, row, sent, :back, deadline) do
    before = Map.take(row, [:at, :run, :delivery_id, :due_at, :last_at, :last_outcome])
    changes = Map.put(before, :next_try_at, now() + @retry_s)
    state.store.update_schedule(state.db, row.id, sent, changes, deadline)
  end

  defp answered(state, row, sent, :refused, deadline) do
    at = now()

    case state.store.update_schedule(state.db, row.id, sent, refused(row, at), deadline) do
      :ok -> settle(state, row, "refused", at, deadline)
      other -> other
    end
  end

  defp answered(state, row, _sent, :unconfirmed, deadline),
    do: settle(state, row, "unconfirmed", now(), deadline)

  defp holds(%{store: mod, db: db}, row) do
    case mod.schedule(db, row.id) do
      {:ok, %{run: run, next_try_at: at}} when run == row.run and at == row.next_try_at -> :ok
      {:ok, _} -> {:error, :stale}
      error -> error
    end
  end

  defp writable(state, row) do
    with :ok <- grant_holds(state, row),
         {:ok, access} <- Rules.access(row.session_id, true, state) do
      case Rules.allowed(:write, access, row.owner) do
        :ok -> :ok
        {:error, _} -> :refused
      end
    end
  end

  defp grant_holds(_state, %{token_id: nil}), do: :refused

  defp grant_holds(state, %{owner: owner, token_id: token_id}) do
    token = if token_id == "", do: nil, else: token_id

    case Rules.credential(%{user: owner, token: token}, state) do
      :ok -> :ok
      :revoked -> :refused
      error -> error
    end
  end

  defp alive(state, row, deadline) do
    if past_life?(row, now()) do
      at = now()

      case write(state, row, outcome(row, "missed", at), deadline) do
        :ok -> _ = settle(state, row, "missed", at, deadline)
        _stale -> :ok
      end

      {:error, :missed}
    else
      :ok
    end
  end

  defp past_life?(row, now), do: now >= row.due_at + @life_s

  defp retry(state, row, deadline) do
    _ = write(state, row, %{next_try_at: now() + @retry_s}, deadline)
    {:error, :retry}
  end

  defp refuse(state, row, deadline) do
    at = now()

    case write(state, row, refused(row, at), deadline) do
      :ok -> _ = settle(state, row, "refused", at, deadline)
      _stale -> :ok
    end

    {:error, :refused}
  end

  defp now, do: System.os_time(:second)

  def kill(state, which?) do
    Enum.reduce(state.wake.tasks, state, fn {ref, task}, state ->
      if which?.(task) do
        Task.shutdown(task.task, :brutal_kill)
        ended(state, ref)
      else
        state
      end
    end)
  end

  # Keep the task entry until `:DOWN` so in-flight calls settle before another task starts.
  def expired(state, ref) do
    case state.wake.tasks do
      %{^ref => task} -> Process.exit(task.task.pid, :kill)
      _ -> :ok
    end

    state
  end

  def ended(state, ref) do
    case Map.pop(state.wake.tasks, ref) do
      {nil, _tasks} ->
        state

      {task, tasks} ->
        Process.demonitor(ref, [:flush])
        Process.cancel_timer(task.timer)
        put_in(state.wake.tasks, tasks)
    end
  end

  def stop(state), do: kill(state, fn _task -> true end)
end
