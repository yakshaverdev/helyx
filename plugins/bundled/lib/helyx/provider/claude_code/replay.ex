defmodule Helyx.Provider.ClaudeCode.Replay do
  @moduledoc false

  alias Helyx.HarnessIO
  alias Helyx.Message

  # Cut only before an assistant message or a tool_result-free user message so call/result pairs stay intact.
  def chunks(history, last, provider) do
    entries =
      history
      |> Enum.chunk_by(&(&1.role == :assistant))
      |> Enum.flat_map(fn
        [%Message{role: :assistant} | _] = messages ->
          for message <- messages, do: {{:assistant, message}, 1, true}

        messages ->
          start? = not Enum.any?(messages, &(&1.role == :tool_result))
          [{{:user, messages}, length(messages), start?}]
      end)

    case HarnessIO.cap_replay(entries, length(history), &entry_line/1) do
      {:ok, kept, cut} -> {:ok, chunks(kept, last), cut, kept != []}
      {:error, reason} -> {:error, HarnessIO.replay_error(provider, reason)}
    end
  end

  defp chunks(kept, last) do
    Enum.chunk_while(
      kept,
      [],
      fn
        {{:user, _}, line}, acc -> {:cont, Enum.reverse(acc, [line]), []}
        {{:assistant, _}, line}, acc -> {:cont, [line | acc]}
      end,
      &{:cont, Enum.reverse(&1, [last]), []}
    )
  end

  defp entry_line({:assistant, %Message{content: blocks}}) do
    content =
      for block <- blocks, json = assistant_block(block), do: json

    content != [] && line(%{type: "assistant", message: %{role: "assistant", content: content}})
  end

  defp entry_line({:user, messages}) do
    content = Enum.flat_map(messages, &user_content/1)

    content != [] &&
      line(%{type: "user", shouldQuery: false, message: %{role: "user", content: content}})
  end

  # Omit thinking blocks because Anthropic requires signatures that Helyx does not retain.
  defp assistant_block(%Message.Text{text: text}) when text != "", do: %{type: "text", text: text}

  defp assistant_block(%Message.ToolCall{} = call),
    do: %{
      type: "tool_use",
      id: HarnessIO.wire_id(call.id),
      name: call.name,
      input: call.arguments
    }

  defp assistant_block(_block), do: nil

  def user_content(%Message{role: :tool_result} = message) do
    [
      %{
        type: "tool_result",
        tool_use_id: HarnessIO.wire_id(message.tool_call_id),
        content: Message.render_text(message),
        is_error: message.is_error
      }
    ]
  end

  def user_content(%Message{content: blocks}) do
    for block <- blocks,
        text = Message.Content.render_block(block),
        text != "",
        do: %{type: "text", text: text}
  end

  def line(map), do: [JSON.encode!(map), "\n"]

  def user_line(uuid, content),
    do: line(%{type: "user", uuid: uuid, message: %{role: "user", content: content}})
end
