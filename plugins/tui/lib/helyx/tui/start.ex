defmodule Helyx.TUI.Start do
  @moduledoc false

  @spec run((-> GenServer.on_start())) :: :ok | {:error, term()}
  def run(start) do
    # Trap exits during start_link so init failures return `{:error, reason}` instead of killing the caller.
    trap = Process.flag(:trap_exit, true)

    case start.() do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        # Monitor before probing status so a live reply guarantees `:DOWN` carries the real reason.
        if Process.info(pid, :status) do
          # Unlink before restoring `:trap_exit` so no kill window opens before waiting on `:DOWN`.
          Process.unlink(pid)
          Process.flag(:trap_exit, trap)

          receive do
            {:DOWN, ^ref, :process, ^pid, reason} -> flush_exit(pid, exit_result(reason))
          end
        else
          reason = receive do: ({:EXIT, ^pid, reason} -> reason)
          Process.demonitor(ref, [:flush])
          Process.flag(:trap_exit, trap)
          exit_result(reason)
        end

      {:error, reason} ->
        Process.flag(:trap_exit, trap)
        {:error, reason}
    end
  end

  defp exit_result(:normal), do: :ok
  defp exit_result(reason), do: {:error, reason}

  # Drain any `:EXIT` queued while trapping before returning.
  defp flush_exit(pid, result) do
    receive do
      {:EXIT, ^pid, _reason} -> result
    after
      0 -> result
    end
  end
end
