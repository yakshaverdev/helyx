defmodule Helyx.TUI.ViewModel.UIBlocks do
  @moduledoc false

  alias Helyx.TUI.{Question, ViewModel}

  @typedoc """
  Where unknown-ask fallback blocks show: under the open tool cell at a cell
  position, under a tool call of the streaming message by its call id, and at
  the end of the turn.
  """
  @type placed :: %{
          cells: %{non_neg_integer() => [map()]},
          calls: %{String.t() => [map()]},
          turn: [map()]
        }

  @spec placed(ViewModel.t()) :: placed()
  def placed(%ViewModel{asks: asks, open: open, streaming: streaming}) do
    fallback = for ask <- asks, unknown?(ask), do: %{call_id: ask.call_id, block: ask.request}

    streamed =
      for {:tool, call, _line, _result} <- streaming || [], into: MapSet.new(), do: call.id

    empty = %{cells: %{}, calls: %{}, turn: []}

    # Reverse-reduce so prepending preserves original block order.
    fallback
    |> Enum.reverse()
    |> Enum.reduce(empty, fn %{call_id: id, block: block}, placed ->
      cond do
        Map.has_key?(open, id) -> add(placed, :cells, oldest(open, id), block)
        MapSet.member?(streamed, id) -> add(placed, :calls, id, block)
        true -> %{placed | turn: [block | placed.turn]}
      end
    end)
  end

  defp unknown?(%{request: %{"kind" => _}} = ask), do: not Question.picker?(ask)
  defp unknown?(_ask), do: false

  defp oldest(open, id) do
    {:value, at} = :queue.peek(Map.fetch!(open, id))
    at
  end

  defp add(placed, field, at, block),
    do:
      Map.update!(placed, field, &Map.update(&1, at, [block], fn blocks -> [block | blocks] end))
end
