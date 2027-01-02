defmodule Helyx.Store.Codec do
  @moduledoc false

  require Logger

  alias Helyx.{Message, UIBlock}

  def encode(%Message{id: id} = message) when is_binary(id) do
    message |> Message.JSON.to_map() |> Map.put("type", "message")
  end

  # Required fields raise on bad values (rejecting the session); optional metadata degrades to nil.
  def decode(entry) do
    role = decode_role(entry["role"])

    %Message{
      role: role,
      id: entry["id"],
      origin: decode_origin(role, Map.fetch(entry, "origin")),
      content: decode_content(entry["content"], role),
      model: decode_model(entry["model"]),
      stop_reason: decode_stop_reason(entry["stop_reason"]),
      tool_call_id: optional_string(entry["tool_call_id"]),
      tool_name: optional_string(entry["tool_name"]),
      execution_id: decode_execution_id(entry["execution_id"]),
      is_error: decode_is_error(entry["is_error"]),
      usage: decode_usage(Map.fetch(entry, "usage")),
      ui_blocks: decode_ui_blocks(role, Map.fetch(entry, "ui_blocks"), entry["id"])
    }
  end

  # UI blocks are never sent to the model, so invalid or excess blocks are logged and dropped.
  @max_result_blocks UIBlock.max_result_blocks()

  defp decode_ui_blocks(_role, :error, _id), do: []

  defp decode_ui_blocks(:tool_result, {:ok, blocks}, id) when is_list(blocks) do
    if length(blocks) > @max_result_blocks,
      do: drop_log(id, "#{length(blocks) - @max_result_blocks} UI blocks past the count")

    blocks
    |> Enum.take(@max_result_blocks)
    |> Enum.flat_map(fn block ->
      case UIBlock.check(block) do
        {:ok, block} ->
          [block]

        :error ->
          drop_log(id, "a UI block that fails the check")
          []
      end
    end)
  end

  defp decode_ui_blocks(_role, {:ok, _value}, id) do
    drop_log(id, "a ui_blocks that is not a list of a tool result")
    []
  end

  defp drop_log(id, what),
    do:
      Logger.warning(
        "session store: message #{inspect(id, printable_limit: 64, limit: 8)}: dropped #{what}"
      )

  @max_message_blocks Helyx.Session.Turn.max_message_blocks()

  defp decode_content(content, _role) when length(content) > @max_message_blocks do
    raise ArgumentError,
          "a message has #{length(content)} content blocks, over the limit of #{@max_message_blocks}"
  end

  defp decode_content(content, role) do
    blocks = Enum.map(content, &(&1 |> decode_block() |> cut_text(role)))
    :ok = Message.Content.check_stored_aggregates!(blocks)
    blocks
  end

  defp cut_text(%Message.Text{text: text}, :tool_result),
    do: %Message.Text{text: Message.cut_result(text)}

  defp cut_text(block, _role), do: block

  defp decode_origin(:user, {:ok, %{"kind" => kind, "id" => id}}) do
    origin = %{kind: decode_origin_kind(kind), id: id}
    true = Message.origin?(origin)
    origin
  end

  defp decode_origin(role, :error) when role != :user, do: nil

  defp decode_origin_kind("user"), do: :user
  defp decode_origin_kind("background"), do: :background
  defp decode_origin_kind("product"), do: :product
  defp decode_origin_kind("hook"), do: :hook

  defp decode_role("user"), do: :user
  defp decode_role("assistant"), do: :assistant
  defp decode_role("tool_result"), do: :tool_result

  # Compile-time clauses intern atoms; unknown stop reasons decode as nil.
  for reason <- Message.stop_reasons() do
    defp decode_stop_reason(unquote(Atom.to_string(reason))), do: unquote(reason)
  end

  defp decode_stop_reason(_value), do: nil

  defp optional_string(nil), do: nil
  defp optional_string(value) when is_binary(value), do: value

  defp decode_execution_id(value) do
    if Message.execution_id?(value), do: value, else: nil
  end

  defp decode_is_error(nil), do: false
  defp decode_is_error(value) when is_boolean(value), do: value

  defp decode_model(value) when is_binary(value), do: value
  defp decode_model(_value), do: nil

  @usage_keys Map.keys(%Helyx.Usage{}) -- [:__struct__]

  defp decode_usage(:error), do: nil

  defp decode_usage({:ok, %{} = object}) do
    fields = for key <- @usage_keys, do: {key, object[Atom.to_string(key)]}

    with {:ok, kind} <- decode_kind(object["cost_kind"]),
         usage = struct!(Helyx.Usage, Keyword.put(fields, :cost_kind, kind)),
         true <- Helyx.Usage.valid?(usage) do
      usage
    else
      _ -> %Helyx.Usage{}
    end
  end

  defp decode_usage({:ok, _value}), do: %Helyx.Usage{}

  defp decode_kind(nil), do: {:ok, nil}
  defp decode_kind("list"), do: {:ok, :list}
  defp decode_kind("billed"), do: {:ok, :billed}
  defp decode_kind(_value), do: :error

  defp decode_block(%{"type" => "text", "text" => text}) when is_binary(text),
    do: %Message.Text{text: text}

  defp decode_block(%{"type" => "thinking", "thinking" => thinking}) when is_binary(thinking),
    do: %Message.Thinking{thinking: thinking}

  defp decode_block(%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args})
       when is_binary(id) and is_binary(name) and is_map(args) do
    %Message.ToolCall{id: id, name: name, arguments: args}
  end

  defp decode_block(%{"type" => type} = raw) when type in ["data", "image", "file_ref"] do
    case Message.Content.decode_user_block(raw) do
      {:ok, block} -> block
      {:error, reason} -> raise ArgumentError, "invalid stored #{type} block: #{inspect(reason)}"
    end
  end
end
