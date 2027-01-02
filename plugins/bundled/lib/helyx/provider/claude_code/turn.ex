defmodule Helyx.Provider.ClaudeCode.Turn do
  @moduledoc false
  defstruct [
    :id,
    :uuid,
    :interrupt,
    phase: :idle,
    steers: %{},
    compact: nil,
    ephemeral: [],
    helyx_mcp_ids: MapSet.new(),
    joined_mcp_ids: MapSet.new()
  ]

  alias Helyx.{Message, ProviderError}
  alias Helyx.Provider.ClaudeCode
  alias Helyx.Provider.ClaudeCode.Meter

  def new(:turn, id, uuid, %Helyx.Context{messages: messages, ephemeral: ephemeral}),
    do: %__MODULE__{
      id: id,
      uuid: uuid,
      phase: {:queued, messages, [], false},
      ephemeral: ephemeral
    }

  def new(:compact, id, uuid, text) do
    line = String.trim_trailing("/compact " <> text)

    %__MODULE__{
      id: id,
      uuid: uuid,
      phase: {:queued, [Message.user(line)], [], false},
      compact: :asked
    }
  end

  def start(%__MODULE__{phase: :program} = turn), do: turn
  def start(%__MODULE__{phase: :started} = turn), do: turn
  def start(%__MODULE__{phase: {:steer_wait, _ref}} = turn), do: turn
  def start(%__MODULE__{phase: {:queued, _, _, _}} = turn), do: %{turn | phase: :started}

  # While replay chunks are still buffered, append steers to the last chunk so they follow the prompt.
  def steer(%__MODULE__{phase: {:queued, _messages, [], _replay?}} = turn, _line),
    do: {true, turn}

  def steer(%__MODULE__{phase: {:queued, messages, chunks, replay?}} = turn, line),
    do:
      {false,
       %{turn | phase: {:queued, messages, List.update_at(chunks, -1, &[&1, line]), replay?}}}

  def steer(turn, _line), do: {true, turn}

  def steer_start(%__MODULE__{phase: :program} = turn, uuid),
    do: steer_start(turn, uuid, :program)

  def steer_start(%__MODULE__{} = turn, uuid), do: steer_start(turn, uuid, :started)

  defp steer_start(turn, uuid, phase) do
    {steer_id, steers} = Map.pop!(turn.steers, uuid)
    interrupt = interrupt_unseen(turn.interrupt, :result)

    {[{:user_message, steer_id}], %{turn | steers: steers, phase: phase, interrupt: interrupt}}
  end

  # In `:steer_wait`, the prior result already arrived, so pre-mark `:result` as seen.
  def interrupt(%__MODULE__{phase: {:steer_wait, _ref}} = turn, from),
    do: %{turn | interrupt: {:pending, from, MapSet.new([:result])}}

  def interrupt(turn, from), do: %{turn | interrupt: {:pending, from, MapSet.new()}}

  def interrupt_seen(%__MODULE__{interrupt: interrupt} = turn, key),
    do: %{turn | interrupt: seen(interrupt, key)}

  def interrupt_done?(%__MODULE__{interrupt: {:pending, _from, seen}}),
    do: MapSet.member?(seen, :result)

  def interrupt_done?(%__MODULE__{interrupt: {:sent, _from, _id, seen}}),
    do: MapSet.size(seen) == 2

  def interrupt_from(%__MODULE__{interrupt: {:pending, from, _seen}}), do: from
  def interrupt_from(%__MODULE__{interrupt: {:sent, from, _id, _seen}}), do: from

  defp seen({:pending, from, seen}, key), do: {:pending, from, MapSet.put(seen, key)}
  defp seen({:sent, from, id, seen}, key), do: {:sent, from, id, MapSet.put(seen, key)}

  defp interrupt_unseen(nil, _key), do: nil

  defp interrupt_unseen({:pending, from, seen}, key),
    do: {:pending, from, MapSet.delete(seen, key)}

  defp interrupt_unseen({:sent, from, id, seen}, key),
    do: {:sent, from, id, MapSet.delete(seen, key)}

  defguard started?(turn)
           when turn.phase == :started or turn.phase == :program or
                  elem(turn.phase, 0) == :steer_wait

  def compaction(turn, %{"subtype" => "compact_boundary", "compact_metadata" => %{} = meta}) do
    compact = if turn.compact, do: :compacted
    event = {:compaction, tokens(meta["pre_tokens"]), tokens(meta["post_tokens"])}
    {[event], %{turn | compact: compact}}
  end

  def compaction(%{compact: :asked} = turn, %{"subtype" => "status", "compact_error" => error})
      when is_binary(error),
      do: {[], %{turn | compact: ProviderError.cap(error)}}

  def compaction(turn, _line), do: {[], turn}

  defp tokens(n) when is_integer(n) and n >= 0 and n <= 1_000_000_000, do: n
  defp tokens(_n), do: nil

  def delta(%{"type" => "text_delta", "text" => text}) when is_binary(text) and text != "",
    do: [{:text_delta, text}]

  def delta(%{"type" => "thinking_delta", "thinking" => text})
      when is_binary(text) and text != "",
      do: [{:thinking_delta, text}]

  def delta(_delta), do: []

  def note_joined_mcp(%__MODULE__{joined_mcp_ids: joined} = turn, id) when is_binary(id),
    do: %{turn | joined_mcp_ids: MapSet.put(joined, id)}

  def note_joined_mcp(turn, _id), do: turn

  # Assistant text already arrived via deltas; extract only tool calls here.
  def assistant(blocks) do
    for %{"type" => "tool_use", "id" => id, "name" => name, "input" => %{} = input} <- blocks,
        do: {:tool_call, %Message.ToolCall{id: id, name: name, arguments: input}}
  end

  def assistant(blocks, %__MODULE__{helyx_mcp_ids: mcp_ids, joined_mcp_ids: joined} = turn) do
    {events, mcp_ids} =
      Enum.reduce(assistant(blocks), {[], mcp_ids}, fn
        {:tool_call, %Message.ToolCall{id: id, name: "mcp__helyx__" <> _}} = ev, {evs, acc} ->
          evs =
            if MapSet.member?(joined, id), do: [ev | evs], else: [{:mcp_call_open, id}, ev | evs]

          {evs, MapSet.put(acc, id)}

        ev, {evs, acc} ->
          {[ev | evs], acc}
      end)

    {Enum.reverse(events), %{turn | helyx_mcp_ids: mcp_ids}}
  end

  def results(blocks), do: results(blocks, nil)

  def results(blocks, turn) do
    for %{"type" => "tool_result", "tool_use_id" => id} = block <- blocks do
      status = if block["is_error"] == true, do: :error, else: :ok
      res = {status, Helyx.Text.truncate(result_text(block["content"]), :tail)}

      if unjoined_helyx_mcp?(turn, id),
        do: {:tool_result, id, :unjoined, res},
        else: {:tool_result, id, res}
    end
  end

  def consume_results(blocks, %__MODULE__{helyx_mcp_ids: mcp, joined_mcp_ids: joined} = turn) do
    events = results(blocks, turn)

    {mcp, joined} =
      Enum.reduce(blocks, {mcp, joined}, fn
        %{"type" => "tool_result", "tool_use_id" => id}, {m, j} ->
          {MapSet.delete(m, id), MapSet.delete(j, id)}

        _other, acc ->
          acc
      end)

    {events, %{turn | helyx_mcp_ids: mcp, joined_mcp_ids: joined}}
  end

  defp unjoined_helyx_mcp?(%__MODULE__{helyx_mcp_ids: mcp, joined_mcp_ids: joined}, id),
    do: MapSet.member?(mcp, id) and not MapSet.member?(joined, id)

  defp unjoined_helyx_mcp?(_turn, _id), do: false

  def errors(%{"errors" => errors}) when is_list(errors), do: Enum.filter(errors, &is_binary/1)
  def errors(_result), do: []

  # Preserve accumulated meter across compaction turns so compaction cost rolls into the next `:done`.
  def terminal(%{"is_error" => false, "subtype" => "success"}, %{compact: error}, meter)
      when is_binary(error) do
    empty = {:compaction_failed, ""}
    {{:error, ProviderError.reason(ClaudeCode.id(), :compaction_failed, error, empty)}, meter}
  end

  def terminal(%{"is_error" => false, "subtype" => "success"} = result, turn, meter) do
    {usage, meter} = if turn.compact, do: {nil, meter}, else: Meter.done(meter)
    {{:done, %{stop_reason: stop_reason(result["stop_reason"]), usage: usage}}, meter}
  end

  def terminal(result, _turn, meter) do
    text = Enum.join(errors(result), "; ")
    text = if text == "" and is_binary(result["result"]), do: result["result"], else: text
    subtype = ProviderError.cap(result["subtype"])

    error = ProviderError.reason(ClaudeCode.id(), subtype, text, {:claude_code, subtype, ""})
    {{:error, error}, meter}
  end

  defp stop_reason("max_tokens"), do: :max_tokens
  defp stop_reason("refusal"), do: :refused
  defp stop_reason(_stop), do: :end_turn

  defp result_text(text) when is_binary(text), do: text
  defp result_text(blocks) when is_list(blocks), do: Enum.map_join(blocks, "\n", &block_text/1)

  defp block_text(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp block_text(%{"type" => type}) when is_binary(type) and type != "text", do: "[#{type}]"
end
