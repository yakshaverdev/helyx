defmodule Helyx.Session.Server.Asks do
  @moduledoc false

  import Helyx.Session.Server.Events, only: [emit: 3]

  alias Helyx.Session.{Id, Runs, Suspension, Transcript, Turn}
  alias Helyx.Session.Server.{Flow, State, Suspended}

  defp caller?(
         %State{phase: %{turn: %Turn{} = turn}, runs: runs} = state,
         pid,
         {kind_name, call_id} = kind,
         nil
       ) do
    running? =
      is_map_key(turn.tool_queue.running, call_id) or
        (kind_name == :hook and is_map_key(turn.approval_chains.running, call_id))

    running? and
      Runs.asker?(runs, turn.id, pid, kind) and
      not Transcript.answered?(state.transcript, turn.partial, call_id)
  end

  defp caller?(
         %State{phase: %{turn: %Turn{} = turn}, runs: runs} = state,
         pid,
         {_kind_name, call_id} = kind,
         parent_call_id
       ) do
    is_map_key(turn.tool_queue.running, parent_call_id) and
      Runs.nested_running?(runs, parent_call_id, call_id) and
      Runs.asker?(runs, turn.id, pid, kind) and
      not Transcript.answered?(state.transcript, turn.partial, parent_call_id)
  end

  def ask(
        %State{phase: %{turn: %Turn{}}} = state,
        {pid, _tag} = from,
        {_kind_name, call_id} = kind,
        parent_call_id,
        tool,
        request
      ) do
    cond do
      not caller?(state, pid, kind, parent_call_id) ->
        reply(state, from, {:error, :not_running})

      Enum.any?(state.subscribers, fn {_pid, entry} -> elem(entry, 3) end) ->
        {execution_id, parent_execution_id} =
          Runs.execution_ids_for_task(state.runs, state.phase.turn.id, pid)

        ask =
          %{
            ask_id: Id.new(),
            call_id: parent_call_id || call_id,
            tool: tool,
            request: request
          }
          |> then(&if(execution_id, do: Map.put(&1, :execution_id, execution_id), else: &1))
          |> then(
            &if(parent_execution_id,
              do: Map.put(&1, :parent_execution_id, parent_execution_id),
              else: &1
            )
          )

        state |> put_asks(asks(state) ++ [{ask.ask_id, from, ask, pid}]) |> emit(:ask, ask)

      true ->
        reply(state, from, {:error, :no_client})
    end
  end

  def ask(state, from, _kind, _parent_call_id, _tool, _request),
    do: reply(state, from, {:error, :not_running})

  defp reply(state, from, reply) do
    GenServer.reply(from, reply)
    state
  end

  def ended(%State{phase: %{turn: %Turn{}}} = state, pid) when is_pid(pid) do
    {ended, rest} = Enum.split_with(asks(state), &(elem(&1, 3) == pid))
    if ended == [], do: state, else: state |> put_asks(rest) |> end_asks(ended)
  end

  def ended(state, _pid), do: state

  def answer(state, ask_id, answer) do
    case List.keytake(asks(state), ask_id, 0) do
      {{^ask_id, from, _ask, _pid}, rest} ->
        GenServer.reply(from, {:ok, answer})
        {:ok, state |> put_asks(rest) |> emit(:ask_end, %{ask_id: ask_id, outcome: :answered})}

      nil ->
        answer_suspended(state, ask_id, answer)
    end
  end

  defp answer_suspended(%State{phase: %Flow.Suspended{}} = state, ask_id, answer),
    do: Suspended.answer(state, ask_id, answer)

  defp answer_suspended(
         %State{phase: %Flow.Waiting{wait: %{suspended: %Flow.Suspended{}}}} = state,
         _ask_id,
         _answer
       ),
       do: {{:error, :stopping}, state}

  defp answer_suspended(%State{phase: %{turn: %Turn{parked: [_ | _]}}} = state, ask_id, answer),
    do: Suspended.answer(state, ask_id, answer)

  defp answer_suspended(state, _ask_id, _answer), do: {{:error, :not_waiting}, state}

  def call_end(state, call_id) do
    {ended, rest} =
      Enum.split_with(asks(state), fn {_id, _from, ask, _pid} -> ask.call_id == call_id end)

    state |> put_asks(rest) |> end_asks(ended)
  end

  # Reply :not_running to in-flight asks whose call result already joined (e.g. after abort).
  def result_joined(%State{phase: %{turn: %Turn{}}} = state, call_id) do
    for {_id, from, %{call_id: ^call_id}, _pid} <- asks(state),
        do: GenServer.reply(from, {:error, :not_running})

    call_end(state, call_id)
  end

  def finish(state) do
    open = asks(state)
    state |> put_asks([]) |> end_asks(open)
  end

  def snapshot(%State{phase: %Flow.Suspended{suspension: susp}} = state),
    do: Enum.map(asks(state), &elem(&1, 2)) ++ Suspension.asks(susp)

  def snapshot(%State{
        phase: %Flow.Waiting{wait: %{suspended: %Flow.Suspended{suspension: susp}}}
      }),
      do: Suspension.asks(susp)

  def snapshot(%State{phase: %{turn: %Turn{parked: parked}}} = state) when parked != [] do
    Enum.map(asks(state), &elem(&1, 2)) ++ Suspension.waiting_asks(parked)
  end

  def snapshot(state), do: Enum.map(asks(state), &elem(&1, 2))

  defp end_asks(state, entries) do
    Enum.reduce(entries, state, fn {ask_id, _from, _ask, _pid}, state ->
      emit(state, :ask_end, %{ask_id: ask_id, outcome: :ended})
    end)
  end

  defp asks(%State{phase: %{turn: %Turn{asks: asks}}}), do: asks
  defp asks(_state), do: []

  defp put_asks(state, asks), do: put_turn(state, asks: asks)

  defp put_turn(%State{phase: %{turn: %Turn{} = turn} = phase} = state, fields),
    do: %{state | phase: %{phase | turn: struct!(turn, fields)}}
end
