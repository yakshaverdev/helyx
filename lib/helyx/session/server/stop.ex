defmodule Helyx.Session.Server.Stop do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]

  alias Helyx.Session.Hands
  alias Helyx.Session.Server.State
  alias Helyx.Session.Turn

  @load_hands_stop_ms 2_000
  @load_shutdown_ms 3_000
  @hands_stop_ms Hands.State.release_ms() + @load_hands_stop_ms
  def shutdown_ms, do: State.provider_close_ms() + @hands_stop_ms + @load_shutdown_ms

  # Prepare Task is unlinked under task_supervisor so kill it explicitly; close providers in parallel.
  def run(%State{} = state) do
    %{kill: kill, close: close} = work(state)
    Enum.each(kill, &Process.exit(&1, :kill))

    refs =
      for pid <- close do
        ref = Process.monitor(pid)
        ask(state, pid, :close, :close)
        ref
      end

    for ref <- refs do
      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      end
    end

    left = stop_hands(state.hands)
    # Push in-flight turn messages before sync sees session :DOWN.
    Helyx.Session.Sync.push_turn(state)

    # Remove temp dir only after hands stop so no background Task writes to it.
    File.rm_rf(state.background_dir)
    if left == [], do: :ok, else: {:error, {:not_released, left}}
  end

  # Wait for hands exit; if Hands.stop times out, kill hands and report :unknown.
  defp stop_hands(hands) do
    ref = Process.monitor(hands)
    deadline = System.monotonic_time(:millisecond) + Hands.State.release_ms()

    left =
      try do
        Hands.stop(hands, deadline, @hands_stop_ms)
      catch
        :exit, _reason ->
          Process.exit(hands, :kill)
          :unknown
      end

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> left
    end
  end

  defp work(%State{phase: %{turn: %Turn{prepare: {_ref, pid, _messages}}}}),
    do: %{kill: [pid], close: []}

  defp work(%State{phase: %{turn: %Turn{}}}), do: %{kill: [], close: []}

  defp work(%State{phase: %{provider: %{pid: pid}}}) when pid != nil,
    do: %{kill: [], close: [pid]}

  defp work(_state), do: %{kill: [], close: []}
end
