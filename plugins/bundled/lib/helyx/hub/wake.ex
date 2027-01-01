defmodule Helyx.Hub.Wake do
  @moduledoc false

  use GenServer

  alias Helyx.Hub
  alias Helyx.Hub.{Delivery, Schedules}
  alias Helyx.Hub.Store.SQLite

  @poll_ms 1_000
  @poll_rows 64
  @max_tasks 4
  @life_s 3_600
  @task_ms 120_000
  # Exceeds @task_ms + call timeout so an in-flight call finishes before re-poll.
  @hold_s 150
  @shutdown_ms 5_000

  def poll_ms, do: @poll_ms
  def life_s, do: @life_s

  def child_spec(config) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [config]},
      shutdown: @shutdown_ms
    }
  end

  def start_link(config) do
    GenServer.start_link(__MODULE__, config)
  end

  # Atomically deletes the schedule or subscription row and kills any matching delivery Tasks
  # inside Wake so caller termination cannot leave an orphaned delivery running.
  def delete(hub, key, id, until \\ :infinity) when key in [:schedule, :subscription] do
    deadline = Hub.deadline(until)

    if deadline <= System.monotonic_time(:millisecond) do
      {:error, :timeout}
    else
      GenServer.call(Hub.wake(hub), {:delete, key, id, deadline}, Hub.call_timeout(deadline))
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :failed}
  end

  def poll_now(wake), do: send(wake, :wake_poll)
  def idle?(wake), do: GenServer.call(wake, :idle?)

  @impl true
  def init(config) do
    Process.set_label({__MODULE__, config.core})
    Process.flag(:trap_exit, true)
    {:ok, sup} = Task.Supervisor.start_link()

    state = %{
      hub: config.hub,
      core: config.core,
      db: config.db,
      sup: sup,
      deliver: &Delivery.run/4,
      tasks: %{},
      poll: nil
    }

    {:ok, state, {:continue, :live}}
  end

  @impl true
  def handle_continue(:live, state), do: {:noreply, poll(state)}

  @impl true
  def handle_call({:delete, key, id, deadline}, _from, state) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:noreply, state}
    else
      case delete_row(state.db, key, id, deadline) do
        :ok -> {:reply, :ok, kill(state, &(Map.fetch!(&1, key) == id))}
        {:error, :not_found} -> {:reply, {:error, not_found(key)}, state}
        error -> {:reply, error, state}
      end
    end
  end

  def handle_call(:idle?, _from, state), do: {:reply, map_size(state.tasks) == 0, state}

  defp delete_row(db, :schedule, id, deadline), do: SQLite.delete_schedule(db, id, deadline)

  defp delete_row(db, :subscription, id, deadline),
    do: SQLite.delete_subscription(db, id, deadline)

  defp not_found(:schedule), do: :unknown_schedule
  defp not_found(:subscription), do: :unknown_subscription

  @impl true
  def handle_info(:wake_poll, state), do: {:noreply, poll(state)}
  def handle_info({:wake_kill, ref}, state), do: {:noreply, expired(state, ref)}

  def handle_info({ref, _result}, state) when is_reference(ref),
    do: {:noreply, ended(state, ref)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, ended(state, ref)}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = kill(state, fn _ -> true end)
    :ok
  end

  @doc false
  def poll(state) do
    if state.poll, do: Process.cancel_timer(state.poll)
    now = now()

    state =
      case SQLite.due(state.db, now, @poll_rows) do
        {:ok, rows} -> Enum.reduce(rows, state, &due(&1, now, &2))
        {:error, _} -> state
      end

    %{state | poll: next_poll()}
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

        case write_schedule(state.db, row, outcome(row, "missed", at), :infinity) do
          :ok -> _ = settle_subscription(state.db, row, "missed", at, :infinity)
          _stale -> :ok
        end

        state

      busy?(state.tasks, row.session_id) ->
        state

      true ->
        start_delivery(state, row, now)
    end
  end

  defp busy?(tasks, session_id),
    do:
      map_size(tasks) >= @max_tasks or Enum.any?(tasks, fn {_, t} -> t.session == session_id end)

  # Persist `next_try_at` before spawning so a crashed Task re-arms automatically.
  defp start_delivery(state, row, now) do
    case write_schedule(state.db, row, %{next_try_at: now + @hold_s}, :infinity) do
      :ok ->
        row = %{row | next_try_at: now + @hold_s}

        %{hub: hub, core: core, db: db, deliver: deliver} = state

        task =
          Task.Supervisor.async(state.sup, fn ->
            deliver.(hub, core, db, row)
          end)

        timer = Process.send_after(self(), {:wake_kill, task.ref}, @task_ms)

        entry = %{
          task: task,
          schedule: row.id,
          session: row.session_id,
          subscription: row.subscription_id,
          timer: timer
        }

        %{state | tasks: Map.put(state.tasks, task.ref, entry)}

      {:error, _} ->
        state
    end
  end

  defp expired(state, ref) do
    case Map.pop(state.tasks, ref) do
      {nil, _} ->
        state

      {entry, tasks} ->
        _ = Task.shutdown(entry.task, :brutal_kill)
        %{state | tasks: tasks}
    end
  end

  defp ended(state, ref) do
    case Map.pop(state.tasks, ref) do
      {nil, _} ->
        state

      {entry, tasks} ->
        Process.cancel_timer(entry.timer)
        Process.demonitor(ref, [:flush])
        %{state | tasks: tasks}
    end
  end

  defp kill(state, match?) do
    {gone, keep} = Enum.split_with(state.tasks, fn {_, entry} -> match?.(entry) end)

    Enum.each(gone, fn {ref, entry} ->
      Process.cancel_timer(entry.timer)
      _ = Task.shutdown(entry.task, :brutal_kill)
      Process.demonitor(ref, [:flush])
    end)

    %{state | tasks: Map.new(keep)}
  end

  # -- Shared schedule outcome helpers (used by Wake and Delivery) --

  @doc false
  def past_life?(row, now), do: now >= row.due_at + @life_s

  @doc false
  def outcome(row, outcome, now) do
    last = %{run: row.run + 1, last_at: now, last_outcome: outcome}

    case next_at(row, now) do
      nil ->
        Map.merge(last, %{delivery_id: nil, due_at: nil, next_try_at: nil})

      at ->
        Map.merge(last, %{at: at, delivery_id: Schedules.new_id(), due_at: at, next_try_at: at})
    end
  end

  @doc false
  def refused(row, now),
    do: %{
      run: row.run + 1,
      last_at: now,
      last_outcome: "refused",
      delivery_id: nil,
      due_at: nil,
      next_try_at: nil
    }

  @doc false
  def write_schedule(db, row, changes, deadline) do
    SQLite.update_schedule(db, row.id, Map.take(row, [:run, :next_try_at]), changes, deadline)
  end

  @doc false
  def settle_subscription(db, %{subscription_id: sub}, outcome, at, deadline)
      when is_binary(sub) do
    SQLite.subscription_sent(db, sub, at, outcome, deadline)
  end

  def settle_subscription(_db, _row, _outcome, _at, _deadline), do: :ok

  # A local wall-clock rule gives the next run in its zone, not a fixed UTC period.
  defp next_at(%{timezone: timezone} = row, now) when is_binary(timezone),
    do: Schedules.next_local_run(max(now, row.at), Schedules.rule(row), Schedules.tz_db())

  defp next_at(%{every: nil}, _now), do: nil

  defp next_at(%{every: every} = row, now),
    do: row.at + every * max(div(now - row.at, every) + 1, 1)

  defp now, do: System.os_time(:second)
end
