defmodule Helyx.Transport.WebSocket.Wire do
  @moduledoc false

  alias Helyx.Message

  def event(%Helyx.Event{} = event) do
    %{
      "type" => Atom.to_string(event.type),
      "session_id" => event.session_id,
      "instance_id" => event.instance_id,
      "turn_id" => event.turn_id,
      "seq" => event.seq,
      "data" => data(event.type, event.data)
    }
  end

  defp data(:message_end, %{error: :aborted} = data),
    do: value(%{data | error: %{kind: :aborted}})

  defp data(:message_end, %{error: text} = data) when is_binary(text),
    do: value(%{data | error: %{kind: :failed, text: text}})

  defp data(:ui_block, data), do: ui_block(data)
  defp data(_type, data), do: value(data)

  def snapshot(%Helyx.Session.Snapshot{ui_blocks: blocks} = snapshot) do
    snapshot
    |> Map.from_struct()
    |> Map.delete(:ui_blocks)
    |> Map.reject(fn {key, value} ->
      key in [:permission_mode, :interaction_mode] and is_nil(value)
    end)
    |> value()
    |> Map.put("ui_blocks", Enum.map(blocks, &ui_block/1))
  end

  defp ui_block(%{call_id: call_id, key: key, block: block}),
    do: %{"call_id" => call_id, "key" => key, "block" => block}

  # `message_update` events carry bare blocks, so keep block clauses alongside `Message`.
  def value(%Message{} = message), do: Message.JSON.to_map(message)

  def value(%Message.Text{} = block), do: Message.JSON.block_to_map(block)
  def value(%Message.Thinking{} = block), do: Message.JSON.block_to_map(block)
  def value(%Message.ToolCall{} = block), do: Message.JSON.block_to_map(block)

  def value(%Helyx.Usage{} = usage), do: Message.JSON.usage_to_map(usage)

  def value(%_{} = struct), do: value(Map.from_struct(struct))
  def value(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value(value)} end)
  def value(list) when is_list(list), do: Enum.map(list, &value/1)
  def value(atom) when atom in [nil, true, false], do: atom
  def value(atom) when is_atom(atom), do: Atom.to_string(atom)
  def value(other), do: other
end
