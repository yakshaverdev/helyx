defmodule Helyx.Session.Server.ToolRuns do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4, tool_context: 2]

  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Session.{ApprovalChains, Id, Runs, ToolQueue, Transcript, Turn}
  alias Helyx.Session.Server.{Approvals, Asks, Calls, State, UIBlocks}
  alias Helyx.Session.Server.Flow.Provider

  # Reject call_id already owned by approval so one call never runs two chains.
  def request(%State{phase: %{turn: %Turn{} = turn}} = state, %ToolCall{} = call, bytes) do
    {state, snapshot} = Calls.sync_plugins(state)
    concurrent_fn = fn name -> match?({_tool, true}, state.registry.tools[name]) end
    concurrent? = concurrent_fn.(call.name)

    with false <- ApprovalChains.pending_call?(turn.approval_chains, call.id),
         false <- turn.owners[call.id] == :approval,
         {:ok, {queue, _effects} = step} <-
           ToolQueue.request(turn.tool_queue, call, bytes, concurrent?, concurrent_fn) do
      state =
        if ToolQueue.open?(queue, call.id) do
          put_execution(state, call.id, resolve_execution(state, turn, call.id))
        else
          state
        end

      {:ok,
       state
       |> UIBlocks.request(call.id)
       |> Approvals.own(call.id, :tool)
       |> apply_step(step, snapshot)}
    else
      stop when stop in [true, :open] ->
        {:stop, {:bad_action, {:event, turn.id, {:tool_request, call}}}}
    end
  end

  defp resolve_execution(state, turn, call_id) do
    case Transcript.resolve_call(state.transcript, turn.partial, turn.message_id, call_id) do
      {:persisted, exec_id, msg_id, place} ->
        %{execution_id: exec_id, message_id: msg_id, position: place, persist?: false}

      {:partial, exec_id, msg_id, place} ->
        %{execution_id: exec_id, message_id: msg_id, position: place, persist?: true}

      :unmapped ->
        %{execution_id: "x:" <> Id.new(), message_id: nil, position: nil, persist?: true}
    end
  end

  @max_retained_executions 256

  defp put_execution(
         %State{phase: %{turn: %Turn{executions: execs} = turn} = phase} = state,
         call_id,
         execution
       ) do
    %{state | phase: %{phase | turn: %{turn | executions: Map.put(execs, call_id, execution)}}}
  end

  # Message-backed calls recompute the exact same ID on record_result; only retain
  # unmapped ("x:...") IDs until record_result (bounded) so a late provider echo matches.
  defp drop_mapped_execution(
         %State{phase: %{turn: %Turn{executions: execs} = turn} = phase} = state,
         id
       ) do
    case Map.fetch(execs, id) do
      {:ok, %{message_id: nil}} when map_size(execs) <= @max_retained_executions ->
        state

      {:ok, _exec} ->
        %{state | phase: %{phase | turn: %{turn | executions: Map.delete(execs, id)}}}

      :error ->
        state
    end
  end

  def late(state, pid, turn_id, id),
    do: send_result(state, pid, turn_id, id, Session.aborted_result())

  def end_turn(%State{phase: %{provider: %Provider{status: :up}}} = state, %Turn{} = turn),
    do: Enum.reduce(ToolQueue.end_turn(turn.tool_queue), state, &effect(&2, turn.id, &1, nil))

  def end_turn(state, _turn), do: state

  # Hold tool UI blocks until the provider echoes the result; provider receives text only.
  def result(%State{phase: %{turn: %Turn{tool_queue: queue}}} = state, id, result) do
    {state, snapshot} = Calls.sync_plugins(state)
    {result, blocks} = text_and_blocks(result)
    concurrent? = fn name -> match?({_tool, true}, state.registry.tools[name]) end

    state
    |> drop_mapped_execution(id)
    |> UIBlocks.result(id, blocks)
    |> Asks.call_end(id)
    |> Approvals.own(id, :tool)
    |> apply_step(ToolQueue.result(queue, id, result, concurrent?), snapshot)
  end

  defp text_and_blocks({status, text, blocks}), do: {{status, text}, blocks}
  defp text_and_blocks(result), do: {result, []}

  defp apply_step(%State{phase: %{turn: turn} = phase} = state, {queue, effects}, snapshot) do
    state = %{state | phase: %{phase | turn: %{turn | tool_queue: queue}}}
    Enum.reduce(effects, state, &effect(&2, turn.id, &1, snapshot))
  end

  defp effect(
         %State{phase: %{turn: %Turn{} = turn, provider: %Provider{status: status}}} = state,
         turn_id,
         {:run, call},
         snapshot
       )
       when status != :dying do
    execution =
      Map.get(turn.executions, call.id) || resolve_execution(state, turn, call.id)

    Runs.run_tool(state, turn_id, call, tool_context(state, turn), snapshot, execution)
  end

  defp effect(%State{} = state, _turn_id, {:run, _call}, _snapshot), do: state

  defp effect(
         %State{phase: %{provider: %Provider{status: :up, pid: pid}}} = state,
         turn_id,
         {:result, id, result},
         _snapshot
       ),
       do: send_result(state, pid, turn_id, id, result)

  defp effect(%State{} = state, _turn_id, {:result, _id, _result}, _snapshot), do: state

  defp send_result(state, pid, turn_id, id, result) do
    ask(state, pid, {:tool_result, turn_id, id, result}, :reply)
    state
  end
end
