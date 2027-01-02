defmodule Helyx.Message.JSON do
  @moduledoc false
  # Shared JSON shape for Store entries and wire messages.

  alias Helyx.{Message, Usage}

  @doc false
  @spec to_map(Message.t()) :: map()
  def to_map(%Message{role: role, stop_reason: stop_reason} = message) do
    check_stop_reason(stop_reason)

    encoded =
      %{
        "id" => message.id,
        "role" => Atom.to_string(role),
        "origin" => message.origin && origin_to_map(message.origin),
        "content" => Enum.map(message.content, &block_to_map/1),
        "model" => message.model,
        "stop_reason" => stop_reason && Atom.to_string(stop_reason),
        "tool_call_id" => message.tool_call_id,
        "tool_name" => message.tool_name,
        "execution_id" => message.execution_id,
        "usage" => message.usage && usage_to_map(message.usage)
      }
      |> Map.reject(fn {_key, value} -> value in [nil, false] end)

    if role == :tool_result, do: result_to_map(encoded, message), else: encoded
  end

  defp result_to_map(encoded, %Message{ui_blocks: []} = message),
    do: Map.put(encoded, "is_error", message.is_error)

  defp result_to_map(encoded, message),
    do: Map.merge(encoded, %{"is_error" => message.is_error, "ui_blocks" => message.ui_blocks})

  @doc false
  @spec usage_to_map(Usage.t()) :: map()
  def usage_to_map(%Usage{} = usage) do
    for {key, value} <- Map.from_struct(usage), value != nil, into: %{} do
      value = if key == :cost_kind and is_atom(value), do: Atom.to_string(value), else: value
      {Atom.to_string(key), value}
    end
  end

  defp origin_to_map(%{kind: kind, id: id}),
    do: %{"kind" => Atom.to_string(kind), "id" => id}

  @doc false
  @spec block_to_map(Message.block()) :: map()
  def block_to_map(%Message.Text{text: text}), do: %{"type" => "text", "text" => text}

  def block_to_map(%Message.Thinking{thinking: thinking}),
    do: %{"type" => "thinking", "thinking" => thinking}

  def block_to_map(%Message.ToolCall{id: id, name: name, arguments: arguments}),
    do: %{"type" => "tool_call", "id" => id, "name" => name, "arguments" => arguments}

  def block_to_map(%Message.Data{data: data, content_type: ct, id: id, revision: rev}) do
    %{
      "type" => "data",
      "content_type" => ct,
      "data" => data,
      "id" => id,
      "revision" => rev
    }
    |> Map.reject(fn {k, v} -> k in ["id", "revision"] and is_nil(v) end)
  end

  def block_to_map(%Message.Image{
        content_type: ct,
        data: data,
        size: size,
        id: id,
        revision: rev,
        alt: alt
      }) do
    %{
      "type" => "image",
      "content_type" => ct,
      "data" => data,
      "size" => size,
      "id" => id,
      "revision" => rev,
      "alt" => alt
    }
    |> Map.reject(fn {k, v} -> k in ["size", "id", "revision", "alt"] and is_nil(v) end)
  end

  def block_to_map(%Message.FileRef{
        id: id,
        content_type: ct,
        size: size,
        revision: rev,
        name: name
      }) do
    %{
      "type" => "file_ref",
      "id" => id,
      "content_type" => ct,
      "size" => size,
      "revision" => rev,
      "name" => name
    }
    |> Map.reject(fn {k, v} -> k in ["size", "revision", "name"] and is_nil(v) end)
  end

  # Compile-time clauses intern stop_reason atoms; raise on unknown reasons rather than silently dropping them.
  defp check_stop_reason(nil), do: :ok
  for reason <- Message.stop_reasons(), do: defp(check_stop_reason(unquote(reason)), do: :ok)

  defp check_stop_reason(other) do
    raise ArgumentError, "a stop reason outside the set: #{inspect(other)}"
  end
end
