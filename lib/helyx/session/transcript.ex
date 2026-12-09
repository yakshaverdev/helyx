defmodule Helyx.Session.Transcript do
  @moduledoc false

  alias Helyx.{Message, ModelRef}

  @interrupted "The session stopped while this tool call ran, and its result was lost. " <>
                 "The call may have run in full, in part, or not at all. " <>
                 "Check its effects before you repeat it."

  @spec open_calls([Message.t()]) :: [Message.ToolCall.t()]
  def open_calls(transcript) do
    {results, rest} =
      transcript |> Enum.reverse() |> Enum.split_while(&match?(%Message{role: :tool_result}, &1))

    case rest do
      [%Message{role: :assistant} = message | _] ->
        {open, _kept} = pair(message, Enum.reverse(results))
        Enum.map(open, &elem(&1, 0))

      _other ->
        []
    end
  end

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

  defp pair(%Message{content: content}, results) do
    calls = Enum.with_index(for %Message.ToolCall{} = call <- content, do: call)

    {open, kept} =
      Enum.reduce(results, {calls, []}, fn %Message{tool_call_id: id} = result, {open, kept} ->
        case Enum.find(open, &match?({%Message.ToolCall{id: ^id}, _place}, &1)) do
          nil -> {open, kept}
          call -> {List.delete(open, call), [result | kept]}
        end
      end)

    {open, Enum.reverse(kept)}
  end

  # Read-time repair only (resume writes nothing): pair each call with its result
  # or synthesize an interrupted result, and drop orphan tool_results.
  @spec repair([Message.t()]) :: [Message.t()]
  def repair(transcript), do: walk(transcript, [])

  defp walk([%Message{role: :assistant} = message | rest], out) do
    {results, rest} = Enum.split_while(rest, &match?(%Message{role: :tool_result}, &1))
    {open, kept} = pair(message, results)
    results = Enum.map(open, &interrupted(message, &1))
    walk(rest, Enum.reverse(results, Enum.reverse(kept, [message | out])))
  end

  defp walk([%Message{role: :tool_result} | rest], out), do: walk(rest, out)
  defp walk([message | rest], out), do: walk(rest, [message | out])
  defp walk([], out), do: Enum.reverse(out)

  # Deterministic id across resumes; ":" is outside Session.Id's alphabet so it cannot collide.
  defp interrupted(%Message{id: id}, {call, place}),
    do: %{Message.tool_result(call, interrupted_result()) | id: id <> ":" <> to_string(place)}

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
