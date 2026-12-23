defmodule Helyx.Session.Server.ToolRuns do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4, tool_context: 2]

  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Session.{ApprovalChains, Hands, ToolQueue, Turn}
  alias Helyx.Session.Server.{Approvals, Asks, State, UIBlocks}
  alias Helyx.Session.Server.Flow.Up

  # Reject call_id already owned by approval or provider UI blocks so one call never runs two chains.
  def request(
        %State{phase: %{turn: %Turn{} = turn}} = state,
        %ToolCall{} = call,
        bytes,
        rejection
      ) do
    concurrent? = match?({_tool, true}, state.registry.tools[call.name])
    rejection = rejection || tool_rejection(turn.work_limits, call.name)

    with false <- ApprovalChains.pending_call?(turn.approval_chains, call.id),
         false <- turn.owners[call.id] == :approval,
         {:ok, state} <- UIBlocks.request(state, call.id),
         {:ok, step} <- ToolQueue.request(turn.tool_queue, call, bytes, rejection, concurrent?) do
      {:ok, state |> Approvals.own(call.id, :tool) |> apply_step(step)}
    else
      stop when stop in [true, :shown, :open] ->
        {:stop, {:bad_action, {:event, turn.id, {:tool_request, call}}}}
    end
  end

  defp tool_rejection(%Helyx.Session.Limits{tools: allowed}, name) when is_list(allowed) do
    if name in allowed, do: nil, else: "tool not allowed in this turn: #{name}"
  end

  defp tool_rejection(_limits, _name), do: nil

  def late(state, pid, turn_id, id),
    do: send_result(state, pid, turn_id, id, Session.aborted_result())

  def end_turn(%State{phase: %{provider: %Up{}}} = state, %Turn{} = turn),
    do: Enum.reduce(ToolQueue.end_turn(turn.tool_queue), state, &effect(&2, turn.id, &1))

  def end_turn(state, _turn), do: state

  # Hold tool UI blocks until the provider echoes the result; provider receives text only.
  def result(%State{phase: %{turn: %Turn{tool_queue: queue}}} = state, id, result) do
    {result, blocks} = text_and_blocks(result)

    state
    |> UIBlocks.result(id, blocks)
    |> Asks.call_end(id)
    |> Approvals.own(id, :tool)
    |> apply_step(ToolQueue.result(queue, id, result))
  end

  defp text_and_blocks({status, text, blocks}), do: {{status, text}, blocks}
  defp text_and_blocks(result), do: {result, []}

  defp apply_step(%State{phase: %{turn: turn} = phase} = state, {queue, effects}) do
    state = %{state | phase: %{phase | turn: %{turn | tool_queue: queue}}}
    Enum.reduce(effects, state, &effect(&2, turn.id, &1))
  end

  defp effect(%State{phase: %{turn: %Turn{} = turn}} = state, turn_id, {:run, call}) do
    :ok = Hands.run(state.hands, turn_id, call, tool_context(state, turn))
    state
  end

  defp effect(%State{phase: %{provider: %{pid: pid}}} = state, turn_id, {:result, id, result}),
    do: send_result(state, pid, turn_id, id, result)

  defp send_result(state, pid, turn_id, id, result) do
    ask(state, pid, {:tool_result, turn_id, id, result}, :reply)
    state
  end
end
