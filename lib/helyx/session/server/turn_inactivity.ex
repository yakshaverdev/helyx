defmodule Helyx.Session.Server.TurnInactivity do
  @moduledoc false
  # Unattended turn inactivity deadline.
  #
  # Arms a timer (`state.deadline_ms.turn_inactivity`, default 15 minutes, nil to
  # disable) on `%Flow.Live{}` ONLY while all of the following hold:
  #
  #   * a turn is live (`%Flow.Live{turn: %Turn{}, provider: %Flow.Up{}}`);
  #   * no live subscriber is attached (`map_size(state.subscribers) == 0`), so
  #     interactive turns are never killed while someone is watching;
  #   * no user ask is pending (`turn.asks == []`);
  #   * no approval hook chain is running (`map_size(turn.approval_chains.running) == 0`);
  #   * no Helyx tool is currently running (`map_size(turn.tool_queue.running) == 0`).
  #
  # Any turn activity (`touch/1`) cancels the timer so `sync/1` arms a fresh
  # window at the end of the callback. When the timer fires on a still-eligible
  # turn, the provider process is stopped so hands release its process group
  # and the turn fails cleanly.

  alias Helyx.Session.Server.{Flow, State, TurnLoop}
  alias Helyx.Session.Turn

  @spec sync(State.t()) :: State.t()
  def sync(%State{phase: %Flow.Live{inactivity: ref} = phase} = state) do
    case {eligible?(state), Map.get(state.deadline_ms, :turn_inactivity), ref} do
      {true, ms, nil} when is_integer(ms) ->
        timer = :erlang.start_timer(ms, self(), :turn_inactivity)
        %{state | phase: %{phase | inactivity: timer}}

      {false, _ms, ref} when ref != nil ->
        clear(state, phase, ref)

      {true, nil, ref} when ref != nil ->
        clear(state, phase, ref)

      _other ->
        state
    end
  end

  def sync(%State{} = state), do: state

  @spec touch(State.t()) :: State.t()
  def touch(%State{phase: %Flow.Live{inactivity: ref} = phase} = state) when ref != nil,
    do: clear(state, phase, ref)

  def touch(%State{} = state), do: state

  @spec cancel(Flow.t()) :: :ok
  def cancel(%Flow.Live{inactivity: ref}) when ref != nil do
    _ = :erlang.cancel_timer(ref)
    :ok
  end

  def cancel(_phase), do: :ok

  @spec fired(State.t()) :: State.t()
  def fired(%State{phase: %Flow.Live{} = phase} = state) do
    state = %{state | phase: %{phase | inactivity: nil}}

    if eligible?(state),
      do: TurnLoop.stop_provider(state, :turn_inactivity_timeout),
      else: state
  end

  @spec eligible?(State.t()) :: boolean()
  def eligible?(%State{
        phase: %Flow.Live{turn: %Turn{} = turn, provider: %Flow.Up{}},
        subscribers: subscribers
      })
      when map_size(subscribers) == 0 do
    turn.asks == [] and
      map_size(turn.approval_chains.running) == 0 and
      map_size(turn.tool_queue.running) == 0
  end

  def eligible?(_state), do: false

  defp clear(state, phase, ref) do
    _ = :erlang.cancel_timer(ref)
    %{state | phase: %{phase | inactivity: nil}}
  end
end
