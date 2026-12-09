defmodule Helyx.Session.Call do
  @moduledoc false
  # Normalizes dead-session exits to :session_not_found while letting :timeout exits propagate.

  def call(session, request, timeout) do
    case Helyx.Session.pid(session) do
      nil -> {:error, :session_not_found}
      pid -> call_pid(pid, request, timeout)
    end
  end

  def call_pid(pid, request, timeout) do
    GenServer.call(pid, with_deadline(request, timeout), timeout)
  catch
    :exit, {:timeout, _call} = reason ->
      :erlang.raise(:exit, reason, __STACKTRACE__)

    :exit, {_reason, _call} ->
      {:error, :session_not_found}
  end

  @doc false
  # Like call/3, but preserves {:stopped, reason} so Helyx.Send can retry on :noproc / idle stop.
  @spec send(Helyx.Session.t(), term(), timeout()) ::
          term() | {:error, {:stopped, term()}}
  def send(session, request, timeout) do
    case Helyx.Session.pid(session) do
      nil -> {:error, {:stopped, :noproc}}
      pid -> send_pid(pid, request, timeout)
    end
  end

  defp send_pid(pid, request, timeout) do
    GenServer.call(pid, with_deadline(request, timeout), timeout)
  catch
    :exit, {:timeout, _call} = reason ->
      :erlang.raise(:exit, reason, __STACKTRACE__)

    :exit, {reason, _call} ->
      {:error, {:stopped, reason}}
  end

  # Monitor before calling so the real exit reason is never lost.
  def subscribe(pid, opts, timeout), do: subscribe(pid, opts, timeout, Process.monitor(pid))

  # Unsubscribe from this pid after the call so a live session processes them in order.
  defp subscribe(pid, opts, timeout, ref) do
    case call_pid(pid, {:subscribe, self(), ref, opts}, timeout) do
      %Helyx.Session.Snapshot{} = snapshot ->
        {:ok, snapshot, ref}

      {:replay, _events} = replay ->
        {:ok, replay, ref}

      {:error, :session_not_found} ->
        unsubscribe(pid, ref)
        {:error, :session_not_found}
    end
  catch
    :exit, reason ->
      unsubscribe(pid, ref)
      :erlang.raise(:exit, reason, __STACKTRACE__)
  end

  defp unsubscribe(pid, ref) do
    Process.demonitor(ref, [:flush])
    send(pid, {:unsubscribe, self()})
  end

  defp with_deadline(request, :infinity), do: request

  defp with_deadline(request, timeout),
    do: {:until, System.monotonic_time(:millisecond) + timeout, request}
end
