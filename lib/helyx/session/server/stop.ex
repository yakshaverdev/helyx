defmodule Helyx.Session.Server.Stop do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]

  alias Helyx.Session.{Runs, Turn}
  alias Helyx.Session.Server.State

  @load_shutdown_ms 5_000
  def shutdown_ms, do: State.provider_close_ms() + Runs.release_ms() + @load_shutdown_ms

  # Prepare Task is unlinked under task_supervisor so kill it explicitly; close idle provider cleanly.
  def run(%State{} = state) do
    %{kill: kill, close: close} = work(state)
    Enum.each(kill, &Process.exit(&1, :kill))

    # Bounded by provider_close_ms even if a closing provider calls hold/unhold during terminate/2.
    refs =
      for pid <- close do
        ref = Process.monitor(pid)
        ask(state, pid, :close, :close)
        {pid, ref}
      end

    closed = for {pid, ref} <- refs, await_close(pid, ref) == :clean, do: pid

    deadline = System.monotonic_time(:millisecond) + Runs.release_ms()
    left = Runs.stop(state.runs, state.core, deadline, closed)

    # Remove temp dir only after all Tasks and releases finish so nothing writes to it.
    File.rm_rf(state.background_dir)
    if left == [], do: :ok, else: {:error, {:not_released, left}}
  end

  defp await_close(pid, ref) do
    receive do
      {:DOWN, ^ref, :process, ^pid, {:shutdown, :closed}} -> :clean
      {:DOWN, ^ref, :process, ^pid, _reason} -> :killed
    end
  end

  defp work(%State{phase: %{turn: %Turn{prepare: {_ref, pid, _messages}}}}),
    do: %{kill: [pid], close: []}

  defp work(%State{phase: %{turn: %Turn{}}}), do: %{kill: [], close: []}

  defp work(%State{phase: %{provider: %{pid: pid}}}) when pid != nil,
    do: %{kill: [], close: [pid]}

  defp work(_state), do: %{kill: [], close: []}
end
