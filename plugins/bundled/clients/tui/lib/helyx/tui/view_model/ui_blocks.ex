defmodule Helyx.TUI.ViewModel.UIBlocks do
  @moduledoc false

  alias Helyx.TUI.{Question, ViewModel}

  @type shown :: Helyx.Session.Snapshot.ui_block()

  @typedoc """
  Where the blocks show: under the open tool cell at a cell position, under
  a tool call of the streaming message by its call id, and at the end of
  the turn.
  """
  @type placed :: %{
          cells: %{non_neg_integer() => [map()]},
          calls: %{String.t() => [map()]},
          turn: [map()]
        }

  @spec put([shown()], shown()) :: [shown()]
  def put(shown, %{call_id: id, key: key, block: _block} = data) do
    case Enum.find_index(shown, &(&1.call_id == id and &1.key == key)) do
      nil -> shown ++ [data]
      at -> List.replace_at(shown, at, data)
    end
  end

  @spec drop_call([shown()], String.t()) :: [shown()]
  def drop_call(shown, id), do: Enum.reject(shown, &(&1.call_id == id))

  @spec placed(ViewModel.t()) :: placed()
  def placed(%ViewModel{ui_blocks: shown, asks: asks, open: open, streaming: streaming}) do
    fallback = for ask <- asks, unknown?(ask), do: %{call_id: ask.call_id, block: ask.request}

    streamed =
      for {:tool, call, _line, _result} <- streaming || [], into: MapSet.new(), do: call.id

    empty = %{cells: %{}, calls: %{}, turn: []}

    # Reverse-reduce so prepending preserves original block order.
    (shown ++ fallback)
    |> Enum.reverse()
    |> Enum.reduce(empty, fn %{call_id: id, block: block}, placed ->
      cond do
        id == nil -> %{placed | turn: [block | placed.turn]}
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
