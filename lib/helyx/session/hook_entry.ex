defmodule Helyx.Session.HookEntry do
  @moduledoc false

  @max_bytes 4_096

  defp answer({:answer, :allow}), do: {"allow", nil}
  defp answer({:answer, {:allow, reason}}), do: {"allow", cut_text(reason)}
  defp answer({:answer, {:deny, reason}}), do: {"deny", cut_text(reason)}
  defp answer({:answer, {:replace, _result}}), do: {"replace", nil}
  defp answer({:answer, {:continue, _text}}), do: {"continue", nil}
  defp answer({:failed, how}), do: {"failed", cut_text(how)}

  defp cut_text(text), do: text |> cut() |> elem(0)

  def cut(text) when byte_size(text) <= @max_bytes, do: {text, false}
  def cut(text), do: {text |> binary_part(0, @max_bytes) |> String.replace_invalid(""), true}

  def entry(turn_id, record) do
    {answer, reason} = answer(record.outcome)

    entry = %{
      "type" => "hook",
      "point" => Atom.to_string(record.point),
      "turn_id" => turn_id,
      "call_id" => record.call_id,
      "hook" => inspect(record.hook),
      "answer" => answer,
      "reason" => reason
    }

    entry =
      case Map.get(record, :parent_call_id) do
        nil -> entry
        parent_id -> Map.put(entry, "parent_call_id", parent_id)
      end

    case record.call do
      nil ->
        entry

      call ->
        Map.merge(entry, %{
          "tool" => call.tool,
          "arguments" => call.arguments,
          "arguments_cut" => call.arguments_cut
        })
    end
  end
end
