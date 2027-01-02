defmodule Helyx.Session.Transcript do
  @moduledoc false

  alias Helyx.{Message, ModelRef}

  @interrupted "The session stopped while this tool call ran, and its result was lost. " <>
                 "The call may have run in full, in part, or not at all. " <>
                 "Check its effects before you repeat it."

  @doc false
  @spec interrupted_text() :: String.t()
  def interrupted_text, do: @interrupted

  @doc false
  @spec execution_id(String.t(), non_neg_integer()) :: String.t()
  def execution_id(message_id, place)
      when is_binary(message_id) and is_integer(place) and place >= 0,
      do: message_id <> ":" <> Integer.to_string(place)

  @spec open_calls([Message.t()]) :: [Message.ToolCall.t()]
  def open_calls(transcript) do
    case open_call_entries(transcript) do
      {_message_id, open} -> Enum.map(open, &elem(&1, 0))
      nil -> []
    end
  end

  @spec open_call_entries([Message.t()]) ::
          {String.t() | nil, [{Message.ToolCall.t(), non_neg_integer()}]} | nil
  def open_call_entries(transcript) do
    {results, rest} =
      transcript |> Enum.reverse() |> Enum.split_while(&match?(%Message{role: :tool_result}, &1))

    case rest do
      [%Message{role: :assistant} = message | _] ->
        {open, _kept} = pair(message, Enum.reverse(results))
        {message.id, open}

      _other ->
        nil
    end
  end

  @doc false
  @spec resolve_call(
          [Message.t()],
          [Message.block()] | nil,
          String.t() | nil,
          String.t(),
          MapSet.t({String.t(), non_neg_integer()})
        ) ::
          {:persisted | :partial, String.t(), String.t(), non_neg_integer()} | :unmapped
  def resolve_call(transcript, partial, partial_message_id, call_id, claimed \\ MapSet.new())
      when is_binary(call_id) do
    with nil <- find_partial_call(partial, partial_message_id, call_id, claimed),
         nil <- find_persisted_call(transcript, call_id, claimed) do
      :unmapped
    end
  end

  defp find_persisted_call(transcript, call_id, claimed) do
    with {msg_id, open} when is_binary(msg_id) <- open_call_entries(transcript),
         {_call, place} <-
           Enum.find(open, fn {call, place} ->
             call.id == call_id and not MapSet.member?(claimed, {msg_id, place})
           end) do
      {:persisted, execution_id(msg_id, place), msg_id, place}
    else
      _other -> nil
    end
  end

  defp find_partial_call(partial, msg_id, call_id, claimed)
       when is_list(partial) and is_binary(msg_id) do
    partial
    |> Enum.reverse()
    |> Enum.filter(&match?(%Message.ToolCall{}, &1))
    |> Enum.with_index()
    |> Enum.find(fn {call, place} ->
      call.id == call_id and not MapSet.member?(claimed, {msg_id, place})
    end)
    |> case do
      {_call, place} -> {:partial, execution_id(msg_id, place), msg_id, place}
      nil -> nil
    end
  end

  defp find_partial_call(_partial, _msg_id, _call_id, _claimed), do: nil

  @spec open_call?([Message.t()], [Message.block()] | nil, String.t()) :: boolean()
  def open_call?(transcript, partial, call_id) do
    Enum.any?(partial || [], &match?(%Message.ToolCall{id: ^call_id}, &1)) or
      Enum.any?(open_calls(transcript), &(&1.id == call_id))
  end

  @spec answered?([Message.t()], [Message.block()] | nil, String.t()) :: boolean()
  def answered?(transcript, partial, call_id) do
    Enum.any?(transcript, &match?(%Message{role: :tool_result, tool_call_id: ^call_id}, &1)) and
      not open_call?(transcript, partial, call_id)
  end

  defp pair(
         %Message{id: msg_id, content: content},
         results,
         bindings \\ %{},
         unjoined_slots \\ MapSet.new()
       ) do
    calls = Enum.with_index(for %Message.ToolCall{} = call <- content, do: call)

    {open, kept} =
      Enum.reduce(results, {calls, []}, fn %Message{tool_call_id: id} = result, {open, kept} ->
        case Enum.find(open, &match?({%Message.ToolCall{id: ^id}, _place}, &1)) do
          nil ->
            {open, kept}

          {_call, place} = matched ->
            result = backfill_execution_id(result, msg_id, place, bindings, unjoined_slots)
            {List.delete(open, matched), [result | kept]}
        end
      end)

    {open, Enum.reverse(kept)}
  end

  defp backfill_execution_id(
         %Message{execution_id: nil} = result,
         msg_id,
         place,
         bindings,
         unjoined_slots
       )
       when is_binary(msg_id) do
    cond do
      MapSet.member?(unjoined_slots, {msg_id, place}) ->
        result

      is_map_key(bindings, {msg_id, place}) ->
        %{result | execution_id: Map.fetch!(bindings, {msg_id, place})}

      true ->
        %{result | execution_id: execution_id(msg_id, place)}
    end
  end

  defp backfill_execution_id(result, _msg_id, _place, _bindings, _unjoined_slots),
    do: result

  # Read-time repair only (resume writes nothing): pair each call with its result
  # or synthesize an interrupted result (skipping intentionally suspended slots),
  # and drop orphan tool_results.
  @spec repair(
          [Message.t()],
          [Helyx.Store.Resumed.tool_execution()],
          MapSet.t({String.t(), non_neg_integer()})
        ) :: [Message.t()]
  def repair(transcript, tool_executions \\ [], suspended_slots \\ MapSet.new()) do
    # Only top-level executions (parent_execution_id == nil) bind to transcript message slots;
    # nested child calls share the parent's message_id/position for provenance only.
    bindings =
      for %{
            execution_id: id,
            message_id: msg_id,
            position: place,
            parent_execution_id: nil
          } <- tool_executions,
          is_binary(id) and is_binary(msg_id) and is_integer(place) and place >= 0,
          into: %{},
          do: {{msg_id, place}, id}

    unjoined_slots =
      for %{status: :unjoined, message_id: msg_id, position: place} <- tool_executions,
          is_binary(msg_id) and is_integer(place) and place >= 0,
          into: MapSet.new(),
          do: {msg_id, place}

    walk(transcript, [], bindings, unjoined_slots, suspended_slots)
  end

  defp walk(
         [%Message{role: :assistant} = message | rest],
         out,
         bindings,
         unjoined_slots,
         suspended_slots
       ) do
    {results, rest} = Enum.split_while(rest, &match?(%Message{role: :tool_result}, &1))
    {open, kept} = pair(message, results, bindings, unjoined_slots)

    results =
      open
      |> Enum.reject(fn {_call, place} ->
        is_binary(message.id) and MapSet.member?(suspended_slots, {message.id, place})
      end)
      |> Enum.map(&interrupted(message, &1, bindings, unjoined_slots))

    walk(
      rest,
      Enum.reverse(results, Enum.reverse(kept, [message | out])),
      bindings,
      unjoined_slots,
      suspended_slots
    )
  end

  defp walk(
         [%Message{role: :tool_result} | rest],
         out,
         bindings,
         unjoined_slots,
         suspended_slots
       ),
       do: walk(rest, out, bindings, unjoined_slots, suspended_slots)

  defp walk([message | rest], out, bindings, unjoined_slots, suspended_slots),
    do: walk(rest, [message | out], bindings, unjoined_slots, suspended_slots)

  defp walk([], out, _bindings, _unjoined_slots, _suspended_slots), do: Enum.reverse(out)

  # Deterministic id across resumes; ":" is outside Session.Id's alphabet so it cannot collide.
  defp interrupted(%Message{id: id}, {call, place}, bindings, unjoined_slots)
       when is_binary(id) do
    derived = execution_id(id, place)

    exec_id =
      cond do
        MapSet.member?(unjoined_slots, {id, place}) -> nil
        is_map_key(bindings, {id, place}) -> Map.fetch!(bindings, {id, place})
        true -> derived
      end

    %{Message.tool_result(call, interrupted_result()) | id: derived, execution_id: exec_id}
  end

  defp interrupted(%Message{id: nil}, {call, _place}, _bindings, _unjoined),
    do: Message.tool_result(call, interrupted_result())

  @spec interrupted_result() :: {:error, String.t()}
  def interrupted_result, do: {:error, @interrupted}

  @spec assistant_count([Message.t()]) :: non_neg_integer()
  def assistant_count(transcript),
    do: Enum.count(transcript, &match?(%Message{role: :assistant}, &1))

  @type label :: {String.t(), non_neg_integer(), non_neg_integer() | nil}

  # Resumable only if provider owns the last assistant message, wasn't cut or
  # interrupted after the id was recorded, or compacted after the last message.
  @spec resumable([Message.t()], %{String.t() => label()}, String.t()) :: label() | nil
  def resumable(transcript, resume_ids, provider) do
    with {:ok, {_id, before, at} = label} <- Map.fetch(resume_ids, provider),
         {count, %Message{model: model, stop_reason: stop}, interrupted?} when is_binary(model) <-
           count_and_last_assistant(transcript),
         {:ok, %ModelRef{provider: ^provider}} <- ModelRef.parse(model),
         true <- at == count or (count > before and stop not in [:aborted, :error]),
         false <- interrupted? and count > before do
      label
    else
      _other -> nil
    end
  end

  # If the last non-tool message lacks usage, the previous turn ended without done so cost is unknown.
  @spec resume([Message.t()], %{String.t() => label()}, String.t()) ::
          {String.t() | nil, Helyx.Usage.t() | nil}
  def resume(transcript, resume_ids, provider) do
    case resumable(transcript, resume_ids, provider) do
      nil ->
        {nil, nil}

      {id, before, _at} ->
        usages = for %Message{role: :assistant, usage: usage} <- transcript, do: usage
        sum = usages |> Enum.drop(before) |> Enum.reduce(nil, &add/2)
        {id, if(done_last?(transcript), do: sum, else: unknown(sum))}
    end
  end

  defp unknown(sum), do: %{(sum || %Helyx.Usage{}) | cost: nil, cost_kind: nil}

  defp done_last?(transcript) do
    last =
      Enum.reduce(transcript, nil, fn
        %Message{role: :tool_result}, last -> last
        message, _last -> message
      end)

    match?(%Message{role: :assistant, usage: %Helyx.Usage{}}, last)
  end

  defp add(nil, sum), do: sum
  defp add(usage, nil), do: usage
  defp add(usage, sum), do: Helyx.Usage.add(sum, usage)

  @spec compacted(%{String.t() => label()}, String.t(), non_neg_integer()) ::
          %{String.t() => label()}
  def compacted(resume_ids, provider, count) do
    case resume_ids do
      %{^provider => label} -> Map.put(resume_ids, provider, put_elem(label, 2, count))
      _no_label -> resume_ids
    end
  end

  defp count_and_last_assistant(transcript) do
    Enum.reduce(transcript, {0, nil, false}, fn
      %Message{role: :assistant} = message, {count, _last, _interrupted} ->
        {count + 1, message, false}

      %Message{role: :tool_result, is_error: true} = result, {count, last, interrupted} ->
        {count, last, interrupted or Message.text(result) == @interrupted}

      _message, acc ->
        acc
    end)
  end
end
