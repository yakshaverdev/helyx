defmodule Helyx.Client.Wire.UIBlocks do
  @moduledoc false

  alias Helyx.UIBlock

  @max_result_blocks UIBlock.max_result_blocks()

  def message!(:tool_result, blocks)
      when is_list(blocks) and length(blocks) <= @max_result_blocks,
      do: Enum.map(blocks, &block!/1)

  def message!(_role, nil), do: []

  def shown!(%{"call_id" => call_id, "key" => key, "block" => block})
      when is_binary(call_id) or is_nil(call_id) do
    true = UIBlock.key?(key)
    %{call_id: call_id, key: key, block: block!(block)}
  end

  def request!(%{"kind" => _kind} = request) do
    true = UIBlock.envelope?(request)
    request
  end

  def request!(request), do: request

  # Pin `^block` so oversized blocks that Core would have truncated fail validation.
  defp block!(block) do
    {:ok, ^block} = UIBlock.check(block)
    block
  end
end
