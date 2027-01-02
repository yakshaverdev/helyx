defmodule Helyx.Provider.Codex.Items do
  @moduledoc false
  defstruct open: %{},
            joined_mcp: MapSet.new(),
            streamed: MapSet.new(),
            usage: nil,
            lost?: false,
            info: %Helyx.ModelInfo{}

  import Helyx.Usage, only: [wire_tokens?: 1, wire_window?: 1]

  alias Helyx.{Message, ModelInfo, ProviderError}
  alias Helyx.Provider.Codex

  @tool_item_types ~w(commandExecution fileChange mcpToolCall collabAgentToolCall
            webSearch imageView imageGeneration)

  @counts ~w(inputTokens cachedInputTokens cacheWriteInputTokens outputTokens)
  @cache_counts %{"cachedInputTokens" => 0, "cacheWriteInputTokens" => 0}

  def tool_item?(type), do: type in @tool_item_types

  def notification("item/agentMessage/delta", %{"delta" => text, "itemId" => id}, items)
      when is_binary(text) and text != "" do
    {[{:text_delta, text}], %{items | streamed: MapSet.put(items.streamed, id)}}
  end

  def notification(method, %{"delta" => text}, items)
      when method in ["item/reasoning/summaryTextDelta", "item/reasoning/textDelta"] and
             is_binary(text) and text != "",
      do: {[{:thinking_delta, text}], items}

  def notification("item/started", %{"item" => %{"type" => type, "id" => id} = item}, items)
      when type in @tool_item_types do
    case item do
      %{"type" => "mcpToolCall", "server" => "helyx", "tool" => tool} when is_binary(tool) ->
        entry = {:helyx_mcp, tool, item["arguments"]}

        events =
          if MapSet.member?(items.joined_mcp, id),
            do: [tool_call(item)],
            else: [tool_call(item), {:mcp_call_open, id}]

        {events, %{items | open: Map.put(items.open, id, entry)}}

      _other ->
        {[tool_call(item)], %{items | open: Map.put(items.open, id, type)}}
    end
  end

  # Emit full text on completion only if no deltas were streamed for this item.
  def notification(
        "item/completed",
        %{"item" => %{"type" => "agentMessage", "id" => id, "text" => text}},
        items
      )
      when is_binary(text) and text != "" do
    if MapSet.member?(items.streamed, id),
      do: {[], items},
      else: {[{:text_delta, text}], items}
  end

  def notification("item/completed", %{"item" => %{"type" => type, "id" => id} = item}, items)
      when type in @tool_item_types do
    {entry, open} = Map.pop(items.open, id)
    unjoined? = match?({:helyx_mcp, _, _}, entry) and not MapSet.member?(items.joined_mcp, id)
    joined_mcp = MapSet.delete(items.joined_mcp, id)
    res = tool_result(item)
    event = if unjoined?, do: {:tool_result, id, :unjoined, res}, else: {:tool_result, id, res}
    {[event], %{items | open: open, joined_mcp: joined_mcp}}
  end

  def notification("item/completed", %{"item" => %{"type" => "contextCompaction"}}, items),
    do: {[{:compaction, nil, nil}], items}

  def notification(_method, _params, items), do: {[], items}

  @doc false
  def mark_joined_mcp(%__MODULE__{joined_mcp: joined} = items, id) when is_binary(id),
    do: %{items | joined_mcp: MapSet.put(joined, id)}

  @doc false
  def claim_helyx_mcp(items, tool_name, args \\ nil)

  def claim_helyx_mcp(%__MODULE__{open: open, joined_mcp: joined} = items, tool_name, args)
      when is_binary(tool_name) do
    candidates =
      for {id, {:helyx_mcp, ^tool_name, item_args}} <- open,
          not MapSet.member?(joined, id),
          args_match?(item_args, args),
          do: id

    case candidates do
      [single_id] -> {single_id, %{items | joined_mcp: MapSet.put(joined, single_id)}}
      _other -> {nil, items}
    end
  end

  defp args_match?(item_args, req_args) when is_map(item_args) and is_map(req_args),
    do: item_args == req_args

  defp args_match?(_item_args, _req_args), do: true

  # Ignore child-thread usage; drop pricing if `cacheWriteInputTokens > 0` since `inputTokens` inclusion is unverified.
  def usage(
        %{"params" => %{"threadId" => other, "tokenUsage" => %{"last" => %{}}}},
        thread,
        _,
        items
      )
      when is_binary(other) and other not in ["", thread],
      do: items

  def usage(line, thread, turn, items) do
    with %{"params" => %{"threadId" => ^thread, "turnId" => ^turn} = params} <- line,
         true <- is_binary(turn),
         %{"tokenUsage" => %{"last" => %{} = last} = usage} <- params,
         last = Map.merge(@cache_counts, last),
         [input, cached, write, output] = counts = for(key <- @counts, do: last[key]),
         {total, window} = {last["totalTokens"], usage["modelContextWindow"]},
         true <- Enum.all?(counts, &wire_tokens?/1) and cached <= input,
         true <- total == nil or wire_tokens?(total),
         true <- window == nil or wire_window?(window) do
      call = %Helyx.Usage{
        input: input - cached,
        output: output,
        cache_read: cached,
        cache_write: write,
        context_tokens: total,
        context_window: window
      }

      call = ModelInfo.price(call, items.info)
      call = if write > 0, do: Helyx.Usage.unpriced(call), else: call
      %{items | usage: if(items.usage, do: Helyx.Usage.add(items.usage, call), else: call)}
    else
      _ -> %{items | lost?: true}
    end
  end

  def terminal(%{"status" => "completed"}, _items, true),
    do: {:done, %{stop_reason: :end_turn, usage: nil}}

  def terminal(%{"status" => "completed"}, items, false),
    do: {:done, %{stop_reason: :end_turn, usage: usage(items)}}

  def terminal(%{"status" => status} = result, _items, _compact?),
    do:
      {:error,
       ProviderError.reason(Codex.id(), status, error_message(result), {:codex, status, ""})}

  # Preserve accumulated usage across compaction/failed turns so it rolls into the next `:done`.
  def next({:done, _}, items, false), do: %__MODULE__{info: items.info}

  def next({:done, _}, items, true),
    do: %__MODULE__{usage: items.usage, lost?: items.lost?, info: items.info}

  def next(_terminal, items, _compact?),
    do: %__MODULE__{usage: items.usage, lost?: true, info: items.info}

  # Child-thread usage is omitted from parent totals, so mark cost incomplete.
  def sub_agent(items), do: %{items | lost?: true}

  defp usage(%{usage: nil}), do: %Helyx.Usage{}
  defp usage(%{usage: usage, lost?: true}), do: Helyx.Usage.unpriced(usage)
  defp usage(%{usage: usage}), do: usage

  def error_message(%{"error" => %{"message" => message}}) when is_binary(message), do: message
  def error_message(_map), do: nil

  defp tool_call(%{"type" => type, "id" => id} = item),
    do: {:tool_call, %Message.ToolCall{id: id, name: type, arguments: arguments(item)}}

  defp arguments(%{"type" => "commandExecution"} = item), do: Map.take(item, ["command", "cwd"])

  defp arguments(item),
    do:
      item
      |> Map.drop(["id", "type", "status"])
      |> Map.reject(fn {_key, value} -> value == nil end)

  defp tool_result(item) do
    text =
      case item do
        %{"type" => "commandExecution", "aggregatedOutput" => out} when is_binary(out) ->
          out

        %{"type" => "commandExecution"} ->
          ""

        _ ->
          JSON.encode!(Map.drop(item, ["id", "type"]))
      end

    {if(failed?(item), do: :error, else: :ok), Helyx.Text.truncate(text, :tail)}
  end

  defp failed?(item),
    do:
      item["status"] in ["failed", "declined"] or item["error"] != nil or
        item["success"] == false or (is_integer(item["exitCode"]) and item["exitCode"] != 0)
end
