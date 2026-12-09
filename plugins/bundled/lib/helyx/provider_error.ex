defmodule Helyx.ProviderError do
  @moduledoc false
  # Exception carrying bounded provider error text; `kind` stays structured and out of `message/1`.
  defexception [:provider, :kind, :text]

  @impl true
  def message(%__MODULE__{provider: provider, text: text}), do: provider <> ": " <> text

  def max_text_bytes, do: Helyx.Watchdog.reason_max_bytes()

  def cap(text) when not is_binary(text), do: ""
  def cap(text), do: Helyx.Text.cap(text, max_text_bytes(), :head)

  def reason(provider, kind, text, empty) do
    case cap(text) do
      "" -> empty
      text -> %__MODULE__{provider: provider, kind: kind, text: text}
    end
  end
end
