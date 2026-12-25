defmodule CodingAgent.SessionList do
  @moduledoc false
  # Formats saved session summaries and cleans terminal output lines.

  alias Helyx.Sessions.Summary

  @prompt_width 60
  # 9999-12-31 23:59:59 UTC; `:calendar` raises far past year 9999.
  @last_second 253_402_300_799
  @model_width 40
  @folder_width 80

  @doc """
  Formats one saved session line: id, last activity timestamp, optional folder
  when `all?` is true, model, and first prompt. Every field is cleaned before
  reaching the terminal and truncated by code points.
  """
  @spec line(Summary.t(), boolean()) :: String.t()
  def line(summary, all?) do
    folder = if all?, do: [folder(summary.cwd)], else: []
    model = summary.model |> one_line() |> take(@model_width)
    prompt = summary.prompt |> one_line() |> take(@prompt_width)
    id = one_line(summary.id)
    Enum.join([id, time(summary.mtime)] ++ folder ++ [model, prompt], "  ")
  end

  @doc "Cleans a folder path and keeps its last #{@folder_width} code points."
  @spec folder(String.t() | nil) :: String.t()
  def folder(nil), do: ""
  def folder(cwd), do: cwd |> one_line() |> take(-@folder_width)

  @doc """
  Cleans text for one terminal line: collapses whitespace runs, trims ends,
  and replaces invalid UTF-8 bytes and Unicode control/format characters with `?`.
  """
  @spec one_line(String.t()) :: String.t()
  def one_line(text) do
    text
    |> String.replace_invalid("?")
    |> String.split()
    |> Enum.join(" ")
    |> String.replace(~r/\p{C}/u, "?")
  end

  # Count code points (not graphemes) so combining-mark runs cannot blow width.
  defp take(text, count), do: text |> String.to_charlist() |> Enum.take(count) |> List.to_string()

  defp time(mtime) when mtime > @last_second, do: ">9999-12-31"

  defp time(mtime) do
    mtime
    |> :calendar.system_time_to_local_time(:second)
    |> NaiveDateTime.from_erl!()
    |> NaiveDateTime.to_string()
  end
end
