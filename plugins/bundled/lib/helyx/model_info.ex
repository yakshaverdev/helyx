defmodule Helyx.ModelInfo do
  @moduledoc false
  # Resolves model context window and USD-per-1M-token pricing from config, falling back to `Catalog`.

  import Helyx.Usage, only: [wire_cost?: 1, wire_window?: 1]

  @counts [:input, :output, :cache_read, :cache_write]
  @max_tiers 8

  @type prices :: %{
          required(:input) => number(),
          required(:output) => number(),
          optional(:cache_read) => number(),
          optional(:cache_write) => number(),
          optional(:tiers) => [{pos_integer(), prices()}]
        }
  @type t :: %__MODULE__{context_window: pos_integer() | nil, prices: prices() | nil}
  defstruct context_window: nil, prices: nil

  @doc false
  @spec lookup(String.t(), String.t() | nil, String.t(), term()) ::
          {:ok, t()} | {:error, {:bad_config, [term()]}}
  def lookup(
        provider_id,
        catalog_id,
        model,
        config \\ Application.get_env(:helyx_plugins, :models, %{})
      ) do
    ref = provider_id <> "/" <> model

    with {:ok, entry} <- entry(config, ref),
         {:ok, catalog} <- Helyx.ModelInfo.Catalog.lookup(catalog_id, model) do
      {:ok,
       %__MODULE__{
         context_window: entry[:context_window] || catalog.context_window,
         prices: entry[:prices] || catalog.prices
       }}
    end
  end

  @typedoc "The billing of a model: a plan of the user (a harness login) or metered API calls."
  @type billing :: :subscription | :api

  @typedoc "The effort levels of a model and the one it uses by default; `nil` for none."
  @type effort :: {[String.t()], String.t()} | nil

  @doc "The `providers.list` entries of `models`, each with `billing` and `effort`."
  @spec listing([{String.t(), t()}], billing(), effort()) :: [map()]
  def listing(models, billing, effort \\ nil) do
    {levels, default} = effort || {[], nil}

    for {id, info} <- models do
      %{
        id: id,
        display_name: id,
        billing: billing,
        context_window: info.context_window,
        effort_levels: levels,
        default_effort: default
      }
    end
  end

  @doc false
  @spec price(Helyx.Usage.t(), t()) :: Helyx.Usage.t()
  def price(usage, info) do
    {cost, kind} = cost(usage, info.prices) || {nil, nil}

    %{
      usage
      | cost: cost,
        cost_kind: kind,
        context_window: usage.context_window || info.context_window
    }
  end

  @doc false
  @spec cost(Helyx.Usage.t(), prices() | nil) :: {float(), :list} | nil
  def cost(_counts, nil), do: nil

  def cost(counts, prices) do
    prompt = counts.input + counts.cache_read + counts.cache_write
    over = for {size, _set} = tier <- prices[:tiers] || [], prompt > size, do: tier
    {_size, prices} = Enum.max(over, fn -> {0, prices} end)

    sum =
      Enum.reduce_while(@counts, 0.0, fn field, sum ->
        case {Map.fetch!(counts, field), prices[field]} do
          {0, _price} -> {:cont, sum}
          {_n, nil} -> {:halt, nil}
          {n, price} -> {:cont, sum + n * price / 1_000_000}
        end
      end)

    sum && {sum, :list}
  end

  defp entry(config, ref) when is_map(config) do
    case Map.fetch(config, ref) do
      :error -> {:ok, []}
      {:ok, entry} -> check(entry, [:models, ref], &entry_key/2)
    end
  end

  defp entry(_config, _ref), do: {:error, {:bad_config, [:models]}}

  defp entry_key(:context_window, window) when wire_window?(window), do: {:ok, window}
  defp entry_key(:prices, prices), do: check_prices(prices)
  defp entry_key(_key, _value), do: :error

  @doc false
  @spec check_prices(term()) :: {:ok, prices()} | {:error, term()}
  def check_prices(prices), do: price_set(prices, true)

  defp price_set(prices, tiers?) do
    with {:ok, keys} <- check(prices, [], &price_key(&1, &2, tiers?)),
         :ok <- need(keys, :input),
         :ok <- need(keys, :output) do
      {:ok, Map.new(keys)}
    end
  end

  defp need(keys, key), do: if(Keyword.has_key?(keys, key), do: :ok, else: bad([key]))

  defp price_key(key, price, _tiers?) when key in @counts and wire_cost?(price), do: {:ok, price}
  defp price_key(:tiers, tiers, true), do: tiers(tiers)
  defp price_key(_key, _value, _tiers?), do: :error

  defp tiers(tiers) when is_list(tiers) and length(tiers) <= @max_tiers do
    sets =
      for {size, prices} <- tiers,
          wire_window?(size),
          {:ok, set} <- [price_set(prices, false)],
          do: {size, set}

    if length(sets) == length(tiers), do: {:ok, sets}, else: :error
  end

  defp tiers(_tiers), do: :error

  @doc false
  @spec check(term(), [term()], (atom(), term() -> {:ok, term()} | :error | {:error, term()})) ::
          {:ok, keyword()} | {:error, {:bad_config, [term()]}}
  def check(list, path, fun) do
    if Keyword.keyword?(list),
      do: Enum.reduce_while(list, {:ok, []}, &check_key(&1, &2, path, fun)),
      else: bad(path)
  end

  defp check_key({key, value}, {:ok, acc}, path, fun) do
    case fun.(key, value) do
      {:ok, value} -> {:cont, {:ok, [{key, value} | acc]}}
      {:error, {:bad_config, rest}} -> {:halt, bad(path ++ [key | rest])}
      :error -> {:halt, bad(path ++ [key])}
    end
  end

  defp bad(path), do: {:error, {:bad_config, path}}
end
