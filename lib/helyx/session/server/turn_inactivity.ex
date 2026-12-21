defmodule Helyx.Session.Server.TurnInactivity do
  @moduledoc false
  # Unattended turn inactivity deadline.
  #
  # Arms a timer (`state.deadline_ms.turn_inactivity`, default 15 minutes, nil to
  # disable) on the active `%Turn{}` ONLY while no attending subscriber is attached
  # (`attends? == true`) and either:
  #
  #   * a summary provider call is running (`state.summary_call` is `%Summary{status: :running}`)
  #     for the active turn (`phase: %{turn: %Turn{}}`); or
  #   * a turn is live (`%Flow.Live{turn: %Turn{}, provider: %Flow.Up{}}`) with no
  #     pending user ask (`turn.asks == []`), no running approval hook chain, and
  #     no running Helyx tool.
  #
  # Any turn or summary activity (`touch/1`) cancels the timer so `sync/1` arms a
  # fresh window at the end of the callback. When the timer fires on a still-eligible
  # state, the hung summary or provider is stopped and the turn fails cleanly.

  alias Helyx.Session.Server.{Flow, State, Summary, TurnLoop}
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
        timer = :erlang.start_timer(ms, self(), :turn_inactivity)
        put_timer(state, phase, turn, timer)

      {false, _ms, ref} when ref != nil ->
        clear(state, phase, turn, ref)

      _other ->
        state
    end
  end

  def sync(%State{} = state), do: state

  @spec touch(State.t()) :: State.t()
  def touch(%State{phase: %{turn: %Turn{inactivity: ref} = turn} = phase} = state)
      when ref != nil,
      do: clear(state, phase, turn, ref)

  def touch(%State{} = state), do: state

  @spec cancel(Turn.t()) :: :ok
  def cancel(%Turn{inactivity: ref}) when ref != nil do
    _ = :erlang.cancel_timer(ref)
    :ok
  end

  def cancel(%Turn{}), do: :ok

  @spec fired(State.t()) :: State.t()
  def fired(%State{phase: %{turn: %Turn{} = turn} = phase} = state) do
    state = put_timer(state, phase, turn, nil)

    cond do
      not eligible?(state) ->
        state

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

  defp eligible_phase?(%State{phase: %Flow.Live{turn: %Turn{} = turn, provider: %Flow.Up{}}}) do
    turn.asks == [] and
      map_size(turn.approval_chains.running) == 0 and
      map_size(turn.tool_queue.running) == 0
  end

  defp eligible_phase?(_state), do: false

  defp clear(state, phase, turn, ref) do
    _ = :erlang.cancel_timer(ref)
    put_timer(state, phase, turn, nil)
  end

  defp put_timer(state, phase, turn, ref),
    do: %{state | phase: %{phase | turn: %{turn | inactivity: ref}}}
end
