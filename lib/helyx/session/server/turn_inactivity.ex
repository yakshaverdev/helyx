defmodule Helyx.Session.Server.TurnInactivity do
  @moduledoc false
  # Unattended turn inactivity deadline.
  #
  # Arms a single timer (`state.deadline_ms.turn_inactivity`, default 15 minutes,
  # nil to disable) on the active `%Turn{}` ONLY while no attending subscriber is
  # attached (`attends? == true`) and either:
  #
  #   * a summary provider call is running (`state.summary_call` is `%Summary{status: :running}`)
  #     for the active turn (`phase: %{turn: %Turn{}}`); or
  #   * a turn is live (`%Flow.Live{turn: %Turn{}, provider: %Flow.Provider{status: :up}}`) with
  #     no pending user ask (`turn.asks == []`), no running approval hook chain, and
  #     no running Helyx tool.
  #
  # Turn or summary activity (`touch/1`) records a monotonic `active_at` timestamp
  # without cancelling/rearming the timer on every delta. When the timer fires,
  # `fired/1` rearms for any remaining window or stops the hung summary/provider.

  alias Helyx.Session.Server.{Flow, State, Summary, TurnLoop}
  alias Helyx.Session.Server.Flow.Provider
  alias Helyx.Session.Turn

  @spec sync(State.t()) :: State.t()
  def sync(
        %State{
          phase: %{turn: %Turn{inactivity: ref} = turn} = phase,
          deadline_ms: %{turn_inactivity: ms}
        } = state
      ) do
    case {eligible?(state), ms, ref} do
      {true, ms, nil} when is_integer(ms) ->
        now = System.monotonic_time(:millisecond)
        timer = :erlang.start_timer(ms, self(), :turn_inactivity)
        put_turn(state, phase, %{turn | inactivity: timer, active_at: now})

      {false, _ms, ref} when ref != nil ->
        _ = :erlang.cancel_timer(ref)
        put_turn(state, phase, %{turn | inactivity: nil, active_at: nil})

      _other ->
        state
    end
  end

  def sync(%State{} = state), do: state

  @spec touch(State.t()) :: State.t()
  def touch(%State{phase: %{turn: %Turn{inactivity: ref} = turn} = phase} = state)
      when ref != nil,
      do: put_turn(state, phase, %{turn | active_at: System.monotonic_time(:millisecond)})

  def touch(%State{} = state), do: state

  @spec cancel(Turn.t()) :: :ok
  def cancel(%Turn{inactivity: ref}) when ref != nil do
    _ = :erlang.cancel_timer(ref)
    :ok
  end

  def cancel(%Turn{}), do: :ok

  @spec fired(State.t()) :: State.t()
  def fired(
        %State{
          phase: %{turn: %Turn{active_at: active_at} = turn} = phase,
          deadline_ms: %{turn_inactivity: ms}
        } = state
      ) do
    state = put_turn(state, phase, %{turn | inactivity: nil})
    now = System.monotonic_time(:millisecond)

    cond do
      not eligible?(state) or not is_integer(ms) ->
        put_turn(state, state.phase, %{state.phase.turn | active_at: nil})

      is_integer(active_at) and active_at + ms > now ->
        timer = :erlang.start_timer(active_at + ms - now, self(), :turn_inactivity)
        put_turn(state, state.phase, %{state.phase.turn | inactivity: timer})

      match?(%Summary{status: :running}, state.summary_call) ->
        TurnLoop.fail_turn(:turn_inactivity_timeout, state)

      true ->
        TurnLoop.stop_provider(state, :turn_inactivity_timeout)
    end
  end

  @spec eligible?(State.t()) :: boolean()
  def eligible?(%State{subscribers: subscribers} = state) do
    not attending?(subscribers) and eligible_phase?(state)
  end

  defp attending?(subscribers) do
    Enum.any?(subscribers, fn {_pid, {_monitor, _ref, _acked, _answers?, attends?}} ->
      attends?
    end)
  end

  defp eligible_phase?(%State{phase: %{turn: %Turn{}}, summary_call: %Summary{status: :running}}),
    do: true

  defp eligible_phase?(%State{
         phase: %Flow.Live{turn: %Turn{} = turn, provider: %Provider{status: :up}}
       }) do
    turn.asks == [] and
      map_size(turn.approval_chains.running) == 0 and
      map_size(turn.tool_queue.running) == 0
  end

  defp eligible_phase?(_state), do: false

  defp put_turn(state, phase, turn),
    do: %{state | phase: %{phase | turn: turn}}
end
