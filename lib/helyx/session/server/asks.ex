defmodule Helyx.Session.Server.Asks do
  @moduledoc false

  import Helyx.Session.Server.Events, only: [emit: 3]

  alias Helyx.Session.{Id, Transcript, Turn}
  alias Helyx.Session.Server.State

  # Send :helyx_go only after registering the Task so asks cannot race ahead of registration.
  def asker(
        %State{phase: %{turn: %Turn{id: turn_id} = turn}} = state,
        turn_id,
        pid,
        {_, call_id} = kind
      ) do
    if Transcript.answered?(state.transcript, turn.partial, call_id) do
      go(state, pid)
    else
      askers = Map.put(turn.askers, pid, {Process.monitor(pid), kind})
      go(put_turn(state, askers: askers), pid)
    end
  end

  def asker(state, _turn_id, pid, _kind), do: go(state, pid)

  defp go(state, pid) do
    send(pid, :helyx_go)
    state
  end

  # Drop asker before sending :helyx_go so a backgrounded Task cannot ask after started/1 returns.
  def started(%State{phase: %{turn: %Turn{}}} = state, call_id, pid),
    do: go(drop_askers(state, fn {_pid, {_ref, kind}} -> kind == {:tool, call_id} end), pid)

  def started(state, _call_id, pid), do: go(state, pid)

  defp caller?(%Turn{} = turn, pid, {kind_name, call_id} = kind) do
    running? =
      is_map_key(turn.tool_queue.running, call_id) or
        (kind_name == :hook and is_map_key(turn.approval_chains.running, call_id))

    running? and match?(%{^pid => {_ref, ^kind}}, turn.askers)
  end

  def ask(
        %State{phase: %{turn: %Turn{} = turn}} = state,
        {pid, _tag} = from,
        {_kind_name, call_id} = kind,
        tool,
        request
      ) do
    cond do
      not caller?(turn, pid, kind) ->
        reply(state, from, {:error, :not_running})

      Enum.any?(state.subscribers, fn {_pid, entry} -> elem(entry, 3) end) ->
        ask = %{ask_id: Id.new(), call_id: call_id, tool: tool, request: request}
        state |> put_asks(asks(state) ++ [{ask.ask_id, from, ask, pid}]) |> emit(:ask, ask)

      true ->
        reply(state, from, {:error, :no_client})
    end
  end

  def ask(state, from, _kind, _tool, _request), do: reply(state, from, {:error, :not_running})

  defp reply(state, from, reply) do
    GenServer.reply(from, reply)
    state
  end

  def down(%State{phase: %{turn: %Turn{askers: askers}}} = state, monitor, pid) do
    case askers do
      %{^pid => {^monitor, _kind}} -> {:ok, ended(state, pid)}
      _other -> :error
    end
  end

  def down(_state, _monitor, _pid), do: :error

  def ended(%State{phase: %{turn: %Turn{askers: askers}}} = state, pid)
      when is_map_key(askers, pid) do
    {{monitor, _kind}, askers} = Map.pop!(askers, pid)
    Process.demonitor(monitor, [:flush])
    state = put_turn(state, askers: askers)
    {ended, rest} = Enum.split_with(asks(state), &(elem(&1, 3) == pid))
    state |> put_asks(rest) |> end_asks(ended)
  end

  def ended(state, _pid), do: state

  def answer(state, ask_id, answer, actor) do
    case List.keytake(asks(state), ask_id, 0) do
      {{^ask_id, from, _ask, _pid}, rest} ->
        GenServer.reply(from, {:ok, answer})
        data = with_actor(%{ask_id: ask_id, outcome: :answered}, actor)
        {:ok, state |> put_asks(rest) |> emit(:ask_end, data)}

      nil ->
        {{:error, :not_waiting}, state}
    end
  end

  defp with_actor(data, nil), do: data
  defp with_actor(data, actor), do: Map.put(data, :actor, actor)

  def call_end(state, call_id) do
    {ended, rest} =
      Enum.split_with(asks(state), fn {_id, _from, ask, _pid} -> ask.call_id == call_id end)

    state |> put_asks(rest) |> end_asks(ended)
  end

  # Reply :not_running to in-flight asks whose call result already joined (e.g. after abort).
  def result_joined(%State{phase: %{turn: %Turn{}}} = state, call_id) do
    for {_id, from, %{call_id: ^call_id}, _pid} <- asks(state),
        do: GenServer.reply(from, {:error, :not_running})

    state |> drop_askers(&of_call?(&1, call_id)) |> call_end(call_id)
  end

  defp of_call?({_pid, {_ref, {_kind, id}}}, call_id), do: id == call_id

  defp drop_askers(%State{phase: %{turn: %Turn{askers: askers}}} = state, drop?) do
    {gone, kept} = Map.split_with(askers, drop?)
    Enum.each(gone, fn {_pid, {monitor, _kind}} -> Process.demonitor(monitor, [:flush]) end)
    put_turn(state, askers: kept)
  end

  def finish(state) do
    open = asks(state)

    Enum.each(askers(state), fn {_pid, {monitor, _kind}} ->
      Process.demonitor(monitor, [:flush])
    end)

    state |> put_asks([]) |> end_asks(open)
  end

  def snapshot(state), do: Enum.map(asks(state), &elem(&1, 2))

  defp end_asks(state, entries) do
    Enum.reduce(entries, state, fn {ask_id, _from, _ask, _pid}, state ->
      emit(state, :ask_end, %{ask_id: ask_id, outcome: :ended})
    end)
  end

  defp asks(%State{phase: %{turn: %Turn{asks: asks}}}), do: asks
  defp asks(_state), do: []

  defp askers(%State{phase: %{turn: %Turn{askers: askers}}}), do: askers
  defp askers(_state), do: %{}

  defp put_asks(state, asks), do: put_turn(state, asks: asks)

  defp put_turn(%State{phase: %{turn: %Turn{} = turn} = phase} = state, fields),
    do: %{state | phase: %{phase | turn: struct!(turn, fields)}}
end
