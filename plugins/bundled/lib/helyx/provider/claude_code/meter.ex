defmodule Helyx.Provider.ClaudeCode.Meter do
  @moduledoc false
  # Tracks per-turn usage deltas from `claude`'s cumulative `total_cost_usd`.

  import Helyx.Usage, only: [wire_tokens?: 1, wire_cost?: 1, wire_window?: 1]

  @counts ~w(input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens)

  defstruct sum: %Helyx.Usage{},
            known?: true,
            mark: 0,
            total: nil,
            window: nil,
            config_window: nil,
            context: nil,
            model: nil

  def start(nil, window), do: %__MODULE__{config_window: window}
  def start(%Helyx.Usage{cost: cost}, window), do: %__MODULE__{mark: cost, config_window: window}

  def assistant(meter, message) do
    context =
      case counts(message["usage"]) do
        {:ok, counts} -> Enum.sum(counts)
        :error -> meter.context
      end

    # Copy so the stored model string does not retain the full decoded JSON line binary.
    model = if is_binary(message["model"]), do: :binary.copy(message["model"]), else: meter.model
    %{meter | context: context, model: model}
  end

  def line(meter, %{"type" => "assistant", "message" => %{"content" => blocks} = message})
      when is_list(blocks),
      do: assistant(meter, message)

  def line(meter, _object), do: meter

  # Calls aborted mid-stream are omitted from `total_cost_usd`, so mark cost unknown.
  def result(meter, result) do
    cut? = result["terminal_reason"] == "aborted_streaming"

    with {:ok, [input, output, read, write]} <- counts(result["usage"]),
         total when wire_cost?(total) <- result["total_cost_usd"],
         {:ok, window, list?} <- model_usage(result["modelUsage"], meter.model) do
      usage = %Helyx.Usage{input: input, output: output, cache_read: read, cache_write: write}
      sum = Helyx.Usage.add(meter.sum, usage)
      known? = meter.known? and list? and not cut?
      %{meter | sum: sum, known?: known?, total: total, window: window}
    else
      _ -> %{meter | known?: false, total: nil, window: nil}
    end
  end

  def done(meter) do
    %{sum: sum, mark: mark, total: total} = meter
    cost = if meter.known? && mark && total && total >= mark, do: total - mark

    usage = %{
      sum
      | cost: cost,
        cost_kind: cost && :list,
        context_tokens: meter.context,
        context_window: meter.window || meter.config_window
    }

    {usage, %{meter | sum: %Helyx.Usage{}, known?: true, mark: total}}
  end

  defp counts(%{} = usage) do
    counts = for key <- @counts, do: Map.get(usage, key, 0)
    if Enum.all?(counts, &wire_tokens?/1), do: {:ok, counts}, else: :error
  end

  defp counts(_usage), do: :error

  defp model_usage(%{} = entries, model) do
    values = Map.values(entries)
    entry = if map_size(entries) == 1, do: hd(values), else: entries[model]
    list? = Enum.all?(values, &match?(%{"costBasis" => "list"}, &1))

    case entry do
      %{"contextWindow" => window} when wire_window?(window) -> {:ok, window, list?}
      %{"contextWindow" => window} when window != nil -> :error
      _ -> {:ok, nil, list?}
    end
  end

  defp model_usage(nil, _model), do: {:ok, nil, false}
  defp model_usage(_entries, _model), do: :error
end
