defmodule Helyx.TUI.ViewModel.Cut do
  @moduledoc false
  # Caps rendered message blocks to `@max_blocks` once per cell to bound per-frame work.

  alias Helyx.Message

  @max_blocks Helyx.Session.Turn.max_message_blocks()

  @enforce_keys [:more]
  defstruct [:more]

  @type t :: %__MODULE__{more: pos_integer()}

  @spec message(Message.t()) :: Message.t()
  def message(%Message{content: content} = message) do
    case Enum.drop(content, @max_blocks) do
      [] -> message
      rest -> %{message | content: Enum.take(content, @max_blocks) ++ cut(rest)}
    end
  end

  defp cut(rest) do
    case Enum.count(rest, &(not is_struct(&1, Message.ToolCall))) do
      0 -> []
      more -> [%__MODULE__{more: more}]
    end
  end

  @spec text(t()) :: String.t()
  def text(%__MODULE__{more: more}), do: "[+#{more} more blocks]"
end
