defmodule Helyx.Session.Killer do
  @moduledoc false
  # Cancellable deadline killer: unlike :timer.kill_after/1, cancel/1 and disarm/1
  # wait for killer exit so no kill signal can arrive after they return.

  # BEAM receive timeout limit; clamp longer values so the killer never crashes.
  @max_wait_ms 4_294_967_295

  def arm(target \\ self(), ms),
    do: spawn_monitor(fn -> kill_at(target, Process.monitor(target), ms) end)

  def cancel({pid, monitor}) do
    send(pid, :cancel)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end
  end

  def disarm(pid) do
    monitor = Process.monitor(pid)
    send(pid, :cancel)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end
  end

  defp kill_at(owner, monitor, ms) when ms > @max_wait_ms,
    do: kill_at(owner, monitor, @max_wait_ms)

  defp kill_at(owner, monitor, ms) do
    receive do
      :cancel -> :ok
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    after
      ms ->
        Process.exit(owner, :kill)
        exit(:fired)
    end
  end
end
