defmodule Helyx.Session.History do
  @moduledoc false

  alias Helyx.Message

  @max_count 1_000
  @default_count 200
  @max_bytes 16 * 1024 * 1024

  @type history_page :: %{
          messages: [Message.t()],
          older: non_neg_integer(),
          next: String.t() | nil
        }

  def subscribe(opts) when is_list(opts) and length(opts) <= 4 do
    {after_opts, opts} = Enum.split_with(opts, &match?({:after, _}, &1))
    {answers_opts, opts} = Enum.split_with(opts, &match?({:answers, _}, &1))
    {attends_opts, tail_opts} = Enum.split_with(opts, &match?({:attends, _}, &1))

    with {:ok, tail} <- count(tail_opts, :tail, nil),
         {:ok, after_} <- after_seq(after_opts),
         {:ok, answers?} <- answers(answers_opts),
         {:ok, attends?} <- attends(attends_opts),
         do: {:ok, {tail, after_, answers?, attends?}}
  end

  def subscribe(_opts), do: {:error, :invalid_limit}

  defp after_seq([]), do: {:ok, nil}

  defp after_seq([{:after, {id, seq}}]) when is_binary(id) and is_integer(seq) and seq >= 0,
    do: {:ok, {id, seq}}

  defp after_seq(_opts), do: {:error, :invalid_after}

  defp answers([]), do: {:ok, false}
  defp answers([{:answers, answers?}]) when is_boolean(answers?), do: {:ok, answers?}
  defp answers(_opts), do: {:error, :invalid_limit}

  defp attends([]), do: {:ok, true}
  defp attends([{:attends, attends?}]) when is_boolean(attends?), do: {:ok, attends?}
  defp attends(_opts), do: {:error, :invalid_limit}

  def limit(opts), do: count(opts, :limit, @default_count)

  defp count([], _key, default), do: {:ok, default}
  defp count([{key, n}], key, _default) when n in 1..@max_count//1, do: {:ok, n}
  defp count(_opts, _key, _default), do: {:error, :invalid_limit}

  def cut(transcript, count), do: cut_newest(Enum.reverse(transcript), count)

  def page(transcript, before, count) do
    case newest_before(transcript, before, []) do
      {:ok, newest} -> {:ok, with_next(cut_newest(newest, count))}
      :error -> {:error, :unknown_message}
    end
  end

  defp newest_before([%Message{id: before} | _], before, newest), do: {:ok, newest}

  defp newest_before([message | rest], before, newest),
    do: newest_before(rest, before, [message | newest])

  defp newest_before([], _before, _newest), do: :error

  defp with_next(%{messages: [first | _], older: older} = page) when older > 0,
    do: Map.put(page, :next, first.id)

  defp with_next(page), do: Map.put(page, :next, nil)

  # Never split a tool_result from its preceding user/assistant message; fall back to the newest group.
  defp cut_newest(newest, count) do
    {run, _older} = take(newest, count, @max_bytes, [])

    case Enum.split_while(run, &(&1.role == :tool_result)) do
      {_dropped, []} ->
        group(newest)

      {_dropped, messages} ->
        %{messages: messages, older: length(newest) - length(messages)}
    end
  end

  defp take([message | older] = newest, count, bytes, run) when count > 0 do
    size = :erlang.external_size(message)

    if size <= bytes,
      do: take(older, count - 1, bytes - size, [message | run]),
      else: {run, newest}
  end

  defp take(newest, _count, _bytes, run), do: {run, newest}

  defp group([]), do: %{messages: [], older: 0}

  defp group(newest) do
    {results, [head | older]} = Enum.split_while(newest, &(&1.role == :tool_result))
    %{messages: [head | Enum.reverse(results)], older: length(older)}
  end
end
