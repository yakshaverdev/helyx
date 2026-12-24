defmodule Helyx.Session.Server.UIBlocks do
  @moduledoc false

  import Helyx.Session.Server.Events, only: [emit: 3]

  alias Helyx.Session.Server.{Asks, Flow, State, Wait}
  alias Helyx.Session.{Transcript, Turn}

  @typedoc "A block of `ui_blocks`: its pair of call id and key, and the block."
  @type entry :: {{String.t() | nil, String.t()}, Helyx.UIBlock.t()}

  @max_keys Helyx.UIBlock.max_keys()
  @max_turn_blocks Helyx.UIBlock.max_turn_blocks()
  # Bound helyx_calls by count and bytes since call ids have no length limit.
  @max_calls 256
  @max_call_bytes 65_536

  # Reject tool_request if provider already emitted UI blocks for this call_id.
  def request(%State{phase: %{turn: %Turn{helyx_calls: calls} = turn}} = state, call_id) do
    cond do
      is_map_key(calls, call_id) ->
        {:ok, state}

      Enum.any?(turn.ui_blocks, &of_call?(&1, call_id)) ->
        :shown

      map_size(calls) >= @max_calls or
          Enum.sum_by(calls, fn {id, true} -> byte_size(id) end) + byte_size(call_id) >
            @max_call_bytes ->
        {:ok, put_turn(state, %{turn | helyx_calls_refused: true})}

      true ->
        {:ok, put_turn(state, %{turn | helyx_calls: Map.put(calls, call_id, true)})}
    end
  end

  def helyx_call?(%Turn{helyx_calls: calls}, call_id), do: is_map_key(calls, call_id)

  def result(%State{phase: %{turn: %Turn{} = turn}} = state, call_id, blocks) do
    turn = %{turn | held_results: Map.delete(turn.held_results, call_id)}

    keep? =
      blocks != [] and is_map_key(turn.helyx_calls, call_id) and
        length(blocks) <= @max_turn_blocks - count(turn) and
        not Transcript.answered?(state.transcript, turn.partial, call_id)

    held = if keep?, do: Map.put(turn.held_results, call_id, blocks), else: turn.held_results
    put_turn(state, %{turn | held_results: held})
  end

  def result_blocks(%State{phase: %{turn: %Turn{held_results: held}}}, call_id),
    do: Map.get(held, call_id, [])

  def call_end(%State{phase: %{turn: %Turn{} = turn}} = state, call_id) do
    blocks = Enum.reject(turn.ui_blocks, &of_call?(&1, call_id))

    put_turn(state, %{
      turn
      | ui_blocks: blocks,
        held_results: Map.delete(turn.held_results, call_id)
    })
  end

  def tool_block(%State{phase: %{turn: %Turn{} = turn}} = state, pid, call_id, key, block) do
    cond do
      not Asks.caller?(turn, pid, {:tool, call_id}) ->
        {:reply, {:error, :not_running}, state}

      not is_map_key(turn.helyx_calls, call_id) ->
        {:reply, {:error, :too_many_blocks}, state}

      true ->
        put_tool_block(state, call_id, key, block)
    end
  end

  def tool_block(state, _pid, _call_id, _key, _block),
    do: {:reply, {:error, :not_running}, state}

  defp put_tool_block(state, call_id, key, block) do
    case put(state, call_id, key, block) do
      {:ok, state} -> {:reply, :ok, state}
      :too_many -> {:reply, :too_many, state}
      :full -> {:reply, {:error, :too_many_blocks}, state}
    end
  end

  def provider_block(%State{} = state, call_id, key, block) do
    if call_id == nil or provider_call?(state, call_id) do
      case put(state, call_id, key, block) do
        {:ok, state} -> {:ok, state}
        :full -> {:ok, state}
        :too_many -> {:error, {:too_many_ui_block_keys, @max_keys}}
      end
    else
      {:ok, state}
    end
  end

  defp provider_call?(%State{phase: %{turn: %Turn{} = turn}} = state, call_id) do
    not turn.helyx_calls_refused and not is_map_key(turn.helyx_calls, call_id) and
      Transcript.open_call?(state.transcript, turn.partial, call_id)
  end

  defp put(%State{phase: %{turn: %Turn{ui_blocks: blocks} = turn}} = state, call_id, key, block) do
    pair = {call_id, key}
    new? = not List.keymember?(blocks, pair, 0)

    cond do
      new? and Enum.count(blocks, &of_call?(&1, call_id)) >= @max_keys ->
        :too_many

      new? and count(turn) >= @max_turn_blocks ->
        :full

      true ->
        blocks = List.keystore(blocks, pair, 0, {pair, block})
        state = put_turn(state, %{turn | ui_blocks: blocks})
        {:ok, emit(state, :ui_block, %{call_id: call_id, key: key, block: block})}
    end
  end

  defp put_turn(%State{phase: phase} = state, turn), do: %{state | phase: %{phase | turn: turn}}

  defp of_call?({{id, _key}, _block}, call_id), do: id == call_id

  defp count(%Turn{ui_blocks: blocks, held_results: held}),
    do: length(blocks) + Enum.sum_by(held, fn {_id, blocks} -> length(blocks) end)

  def snapshot(%State{phase: %{turn: %Turn{ui_blocks: blocks}}}), do: data(blocks)

  def snapshot(%State{phase: %Flow.Waiting{wait: %Wait{running: %{ui_blocks: blocks}}}}),
    do: data(blocks)

  def snapshot(_state), do: []

  defp data(blocks) do
    for {{call_id, key}, block} <- blocks, do: %{call_id: call_id, key: key, block: block}
  end
end
