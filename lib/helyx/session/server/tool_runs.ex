defmodule Helyx.Session.Server.ToolRuns do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4, tool_context: 2]

  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Session.{ApprovalChains, Runs, ToolQueue, Turn}
  alias Helyx.Session.Server.{Approvals, Asks, Calls, Executions, State, UIBlocks}
  alias Helyx.Session.Server.Flow.Provider

  @too_many_unmapped "too many unbound tool executions in one turn"

  # Reject call_id already owned by approval so one call never runs two chains.
  def request(
        %State{phase: %{turn: %Turn{} = turn}} = state,
        %ToolCall{} = call,
        bytes,
        origin_call_id \\ nil
      ) do
    {state, snapshot} = Calls.sync_plugins(state)
    concurrent_fn = fn name -> match?({_tool, true}, state.registry.tools[name]) end
    concurrent? = concurrent_fn.(call.name)
    ui_id = if is_binary(origin_call_id), do: origin_call_id, else: call.id

    with false <- ApprovalChains.pending_call?(turn.approval_chains, call.id),
         false <- turn.owners[call.id] == :approval,
         {:ok, {queue, _effects} = step} <-
           ToolQueue.request(turn.tool_queue, call, bytes, concurrent?, concurrent_fn) do
      if ToolQueue.open?(queue, call.id) do
        accept_open_request(state, turn.id, call, origin_call_id, ui_id, step, snapshot)
      else
        {:ok,
         state
         |> UIBlocks.request(ui_id)
         |> Approvals.own(call.id, :tool)
         |> apply_step(step, snapshot)}
      end
    else
      stop when stop in [true, :open] ->
        {:stop, {:bad_action, {:event, turn.id, {:tool_request, call}}}}
    end
  end

  defp accept_open_request(state, turn_id, call, origin_call_id, ui_id, step, snapshot) do
    case Executions.resolve_for_tool_request(state, call, origin_call_id) do
      {:ok, _execution, state} ->
        {:ok,
         state
         |> UIBlocks.request(ui_id)
         |> Approvals.own(call.id, :tool)
         |> apply_step(step, snapshot)}

      {:error, :too_many_unmapped} ->
        {:ok, effect(state, turn_id, {:result, call.id, {:error, @too_many_unmapped}}, nil)}
    end
  end

  def late(state, pid, turn_id, id),
    do: send_result(state, pid, turn_id, id, nil, Session.aborted_result())

  def end_turn(%State{phase: %{provider: %Provider{status: :up}}} = state, %Turn{} = turn),
    do: Enum.reduce(ToolQueue.end_turn(turn.tool_queue), state, &effect(&2, turn.id, &1, nil))

  def end_turn(state, _turn), do: state

  # Hold tool UI blocks until the provider echoes the result; provider receives text only.
  def result(%State{phase: %{turn: %Turn{tool_queue: queue}}} = state, id, result) do
    {state, snapshot} = Calls.sync_plugins(state)
    {result, blocks} = text_and_blocks(result)
    {exec_id, ui_id} = Executions.active_info(state, id)
    concurrent? = fn name -> match?({_tool, true}, state.registry.tools[name]) end

    state
    |> Executions.complete(id, result)
    |> UIBlocks.result(ui_id, blocks)
    |> Asks.call_end(id)
    |> Approvals.own(id, :tool)
    |> apply_step(ToolQueue.result(queue, id, result, concurrent?), snapshot, exec_id)
  end

  defp text_and_blocks({status, text, blocks}), do: {{status, text}, blocks}
  defp text_and_blocks(result), do: {result, []}

  @doc false
  def run_effect(state, turn_id, call, snapshot),
    do: effect(state, turn_id, {:run, call}, snapshot, nil)

  defp apply_step(state, step, snapshot, completed_exec_id \\ nil)

  defp apply_step(
         %State{phase: %{turn: turn} = phase} = state,
         {queue, effects},
         snapshot,
         completed_exec_id
       ) do
    state = %{state | phase: %{phase | turn: %{turn | tool_queue: queue}}}
    Enum.reduce(effects, state, &effect(&2, turn.id, &1, snapshot, completed_exec_id))
  end

  defp effect(state, turn_id, eff, snapshot, completed_exec_id \\ nil)

  defp effect(
         %State{phase: %{turn: %Turn{} = turn, provider: %Provider{status: status}}} = state,
         turn_id,
         {:run, call},
         snapshot,
         _completed_exec_id
       )
       when status != :dying do
    case Executions.fetch_active(state, call) do
      {:ok, execution, state} ->
        Runs.run_tool(state, turn_id, call, tool_context(state, turn), snapshot, execution)

      {:error, :too_many_unmapped} ->
        result(state, call.id, {:error, @too_many_unmapped})
    end
  end

  defp effect(%State{} = state, _turn_id, {:run, _call}, _snapshot, _completed_exec_id), do: state

  defp effect(
         %State{phase: %{provider: %Provider{status: :up, pid: pid}}} = state,
         turn_id,
         {:result, id, result},
         _snapshot,
         completed_exec_id
       ) do
    exec_id = completed_exec_id || elem(Executions.active_info(state, id), 0)
    send_result(state, pid, turn_id, id, exec_id, result)
  end

  defp effect(%State{} = state, _turn_id, {:result, _id, _result}, _snapshot, _completed_exec_id),
    do: state

  defp send_result(state, pid, turn_id, id, exec_id, result) do
    ask(state, pid, {:tool_result, turn_id, id, exec_id, result}, :reply)
    state
  end
end
