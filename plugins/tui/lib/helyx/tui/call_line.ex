defmodule Helyx.TUI.CallLine do
  @moduledoc """
  The one line of a tool call in a tool cell of `Helyx.TUI.ViewModel`,
  made once with the cell.
  """

  alias Helyx.Message

  @render_max_bytes 8_192

  @doc """
  The line of a tool call: its name, then each argument as `key=value`,
  with the key raw and the value through `inspect/1`, cut at
  #{@render_max_bytes} bytes. Built once with the tool cell rather than per
  frame. Agent calls with a string `description` format as
  `⚙ agent <child id>: <description>` (omitting child id when `session_id` is
  nil), and skill calls with a string `name` format as `⚙ skill: <name>`.
  """
  @spec line(Message.ToolCall.t(), String.t() | nil) :: String.t()
  def line(call, session_id \\ nil)

  def line(%Message.ToolCall{name: "agent", arguments: %{"description" => text}} = call, id)
      when is_binary(text),
      do: one_line("⚙ agent#{child(id, call.id)}: " <> text)

  def line(%Message.ToolCall{name: "skill", arguments: %{"name" => name}}, _session_id)
      when is_binary(name),
      do: one_line("⚙ skill: " <> name)

  def line(%Message.ToolCall{name: name, arguments: arguments}, _session_id) do
    ("⚙ " <> cut_line(name))
    |> join_arguments(arguments |> :maps.iterator() |> :maps.next())
    |> one_line()
  end

  defp child(nil, _call_id), do: ""
  defp child(session_id, call_id), do: " " <> Helyx.Sessions.child_id(session_id, call_id)

  defp one_line(line), do: line |> cut_line() |> String.replace("\n", "␤") |> cut_line()

  # Walk lazily via `:maps.next/1` so large argument maps stop at `@render_max_bytes`.
  defp join_arguments(line, :none), do: line
  defp join_arguments(line, _next) when byte_size(line) > @render_max_bytes, do: line

  defp join_arguments(line, {key, value, iterator}),
    do: join_arguments("#{line} #{cut_line("#{key}")}=#{inspect(value)}", :maps.next(iterator))

  defp cut_line(text), do: Helyx.Text.cap(text, @render_max_bytes, :head)
end
