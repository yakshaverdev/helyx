defmodule Helyx.Session.Server.Approvals do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4, tool_context: 2]

  alias Helyx.Message
  alias Helyx.Session.{ApprovalChains, Runs, ToolQueue, Transcript, Turn}
  alias Helyx.Session.Server.Flow.Provider
  alias Helyx.Session.Server.{State, UIBlocks}

  @no_hook "no before_tool hook decides a call of the provider's own tools"
  @no_call "the approval request names no open call of the provider's own tools in the turn"
  @ended "the turn ended before the approval was decided"

  def request(%State{phase: %{turn: %Turn{} = turn}} = state, approval_id, call_id) do
    chains = turn.approval_chains
    call = open_call(state, call_id)

    cond do
      ApprovalChains.pending?(chains, approval_id) ->
        {:stop, {:bad_action, {:event, turn.id, {:approval, approval_id, call_id}}}}

      call == nil or ToolQueue.open?(turn.tool_queue, call_id) or turn.owners[call_id] == :tool or
          UIBlocks.helyx_call?(turn, call_id) ->
        {:ok, answer(state, turn.id, approval_id, {:deny, @no_call})}

      Map.get(Helyx.Core.hooks(state.core), :before_tool, []) == [] ->
        state = put_owner(state, call_id, :approval)
        {:ok, answer(state, turn.id, approval_id, {:deny, @no_hook})}

      true ->
        state = put_owner(state, call_id, :approval)
        {:ok, apply_step(state, ApprovalChains.request(chains, approval_id, call))}
    end
  end

  def own(%State{phase: %{turn: %Turn{owners: owners}}} = state, call_id, owner) do
    if is_map_key(owners, call_id) or open_call(state, call_id) == nil,
      do: state,
      else: put_owner(state, call_id, owner)
  end

  # Keep owner until no open call shares call_id (a single message can have duplicate call ids).
  def drop(%State{phase: %{turn: %Turn{owners: owners} = turn} = phase} = state, call_id)
      when is_map_key(owners, call_id) do
    if open_call(state, call_id),
      do: state,
      else: %{state | phase: %{phase | turn: %{turn | owners: Map.delete(owners, call_id)}}}
  end

  def drop(%State{phase: %{turn: %Turn{}}} = state, _call_id), do: state

  def late(state, pid, turn_id, approval_id) do
    ask(state, pid, {:approval, turn_id, approval_id, {:deny, @ended}}, :reply)
    state
  end

  def result(%State{phase: %{turn: %Turn{approval_chains: chains}}} = state, call_id, decision),
    do: apply_step(state, ApprovalChains.result(chains, call_id, decision))

  def end_turn(%State{phase: %{provider: %Provider{status: :up}}} = state, %Turn{} = turn) do
    Enum.reduce(ApprovalChains.pending(turn.approval_chains), state, fn approval_id, state ->
      answer(state, turn.id, approval_id, {:deny, @ended})
    end)
  end

  def end_turn(state, _turn), do: state

  defp open_call(%State{phase: %{turn: %Turn{partial: partial}}} = state, call_id) do
    Enum.find(partial || [], &match?(%Message.ToolCall{id: ^call_id}, &1)) ||
      Enum.find(Transcript.open_calls(state.transcript), &(&1.id == call_id))
  end

  defp put_owner(
         %State{phase: %{turn: %Turn{owners: owners} = turn} = phase} = state,
         call_id,
         owner
       ),
       do: %{state | phase: %{phase | turn: %{turn | owners: Map.put(owners, call_id, owner)}}}

  defp apply_step(%State{phase: %{turn: turn} = phase} = state, {chains, effects}) do
    turn = %{turn | approval_chains: chains}
    Enum.reduce(effects, %{state | phase: %{phase | turn: turn}}, &effect(&2, turn, &1))
  end

  defp effect(
         %State{phase: %{provider: %Provider{status: :up}}} = state,
         %Turn{model: model} = turn,
         {:run, _approval_id, call}
       ),
       do: Runs.start_approval(state, turn.id, call, tool_context(state, turn), model.provider)

  defp effect(state, _turn, {:run, _approval_id, _call}), do: state

  defp effect(state, %Turn{id: turn_id}, {:answer, approval_id, decision}),
    do: answer(state, turn_id, approval_id, decision)

  defp answer(
         %State{phase: %{provider: %Provider{status: :up, pid: pid}}} = state,
         turn_id,
         approval_id,
         decision
       ) do
    ask(state, pid, {:approval, turn_id, approval_id, decision}, :reply)
    state
  end

  defp answer(state, _turn_id, _approval_id, _decision), do: state
end
