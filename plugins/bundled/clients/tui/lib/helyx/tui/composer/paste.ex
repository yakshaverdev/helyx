defmodule Helyx.TUI.Composer.Paste do
  @moduledoc false

  alias Helyx.TUI.Wrap

  @paste_lines 5
  # Control sentinel stripped from all pastes/keystrokes so only composer-generated markers expand.
  @marker_end "\u0001"

  @doc "The cleaned paste, and its marker with the id `id`, or nil for a short paste."
  @spec marker(String.t(), pos_integer()) :: {String.t() | nil, String.t()}
  def marker(content, id) do
    text = clean(content)

    case line_count(text) do
      lines when lines > @paste_lines ->
        {"[Pasted text ##{id}, #{lines} lines]" <> @marker_end, text}

      _lines ->
        {nil, text}
    end
  end

  @doc "The text of a paste: LF for each new line, and no control characters but tab and LF."
  @spec clean(String.t()) :: String.t()
  def clean(text), do: text |> String.replace(["\r\n", "\r"], "\n") |> Wrap.drop_controls()

  # Single pass so markers inside expanded pastes are not re-expanded.
  @doc "`value` with each live marker of `pastes` replaced by its paste."
  @spec expand(String.t(), %{String.t() => String.t()}) :: String.t()
  def expand(value, pastes) when map_size(pastes) == 0, do: value

  def expand(value, pastes),
    do: String.replace(value, Map.keys(pastes), &Map.fetch!(pastes, &1))

  defp line_count(text) do
    newlines = length(:binary.matches(text, "\n"))
    if String.ends_with?(text, "\n"), do: newlines, else: newlines + 1
  end
end
