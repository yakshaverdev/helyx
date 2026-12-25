defmodule Helyx.Session.Server.UIBlocks do
  @moduledoc false

  alias Helyx.Session.Server.State
  alias Helyx.Session.{Transcript, Turn}

  @max_held_blocks 72
  # Bound helyx_calls by count and bytes since call ids have no length limit.
  @max_calls 256
  @max_call_bytes 65_536

  def request(%State{phase: %{turn: %Turn{helyx_calls: calls} = turn}} = state, call_id) do
    cond do
      is_map_key(calls, call_id) ->
        state

      map_size(calls) >= @max_calls or
          Enum.sum_by(calls, fn {id, true} -> byte_size(id) end) + byte_size(call_id) >
            @max_call_bytes ->
        state

      true ->
        put_turn(state, %{turn | helyx_calls: Map.put(calls, call_id, true)})
    end
  end

  def helyx_call?(%Turn{helyx_calls: calls}, call_id), do: is_map_key(calls, call_id)

  def result(%State{phase: %{turn: %Turn{} = turn}} = state, call_id, blocks) do
    turn = %{turn | held_results: Map.delete(turn.held_results, call_id)}

    keep? =
      blocks != [] and is_map_key(turn.helyx_calls, call_id) and
        length(blocks) <= @max_held_blocks - count(turn) and
        not Transcript.answered?(state.transcript, turn.partial, call_id)

    held = if keep?, do: Map.put(turn.held_results, call_id, blocks), else: turn.held_results
    put_turn(state, %{turn | held_results: held})
  end

  def result_blocks(%State{phase: %{turn: %Turn{held_results: held}}}, call_id),
    do: Map.get(held, call_id, [])

  def call_end(%State{phase: %{turn: %Turn{} = turn}} = state, call_id),
    do: put_turn(state, %{turn | held_results: Map.delete(turn.held_results, call_id)})

  defp put_turn(%State{phase: phase} = state, turn), do: %{state | phase: %{phase | turn: turn}}

  defp count(%Turn{held_results: held}),
    do: Enum.sum_by(held, fn {_id, blocks} -> length(blocks) end)
end
