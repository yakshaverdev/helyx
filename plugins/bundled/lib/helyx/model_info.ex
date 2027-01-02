defmodule Helyx.ModelInfo do
  @moduledoc false
  # Resolves model context window and USD-per-1M-token pricing from config, falling back to `Catalog`,
  # and gives the human names and the legacy flags of the `providers.list` model listing.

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
  @type t :: %__MODULE__{
          context_window: pos_integer() | nil,
          prices: prices() | nil,
          name: String.t() | nil,
          supports_images: boolean() | nil
        }
  defstruct context_window: nil, prices: nil, name: nil, supports_images: nil

  # A provider with this many models or fewer shows them all.
  @max_short_list 4
  # Words that follow a GPT version as a variant ("GPT-4.1 Mini"), not as part of its name ("GPT-6.2-Sol").
  @gpt_variants ~w(mini nano pro turbo chat latest max plus lite flash preview instruct audio
                   search realtime transcribe tts image vision thinking high low medium large
                   small free exp)
  @brands %{
    "gpt" => "GPT",
    "deepseek" => "DeepSeek",
    "glm" => "GLM",
    "minimax" => "MiniMax",
    "longcat" => "LongCat",
    "mimo" => "MiMo",
    "oss" => "OSS",
    "ai" => "AI",
    "tts" => "TTS",
    "vl" => "VL"
  }
  @versioned ~r/^([a-z]*)(\d+(?:\.\d+)*)([a-z]*)$/
  @size ~r/^\d+(?:\.\d+)?[bkmt]$/

  @doc false
  @spec lookup(String.t(), String.t() | nil, String.t()) ::
          {:ok, t()} | {:error, {:bad_config, [term()]}}
  def lookup(provider_id, catalog_id, model),
    do: lookup_for(nil, provider_id, catalog_id, model)

  @doc false
  @spec lookup(String.t(), String.t() | nil, String.t(), term()) ::
          {:ok, t()} | {:error, {:bad_config, [term()]}}
  def lookup(provider_id, catalog_id, model, config),
    do: do_lookup(provider_id, catalog_id, model, config, nil)

  @doc false
  @spec lookup_for(Helyx.Core.name() | nil, String.t(), String.t() | nil, String.t()) ::
          {:ok, t()} | {:error, {:bad_config, [term()]}}
  def lookup_for(core, provider_id, catalog_id, model) do
    config = Helyx.PluginConfig.get(core, :models, %{})
    do_lookup(provider_id, catalog_id, model, config, core)
  end

  defp do_lookup(provider_id, catalog_id, model, config, core) do
    ref = provider_id <> "/" <> model

    with {:ok, entry} <- entry(config, ref),
         {:ok, catalog} <- Helyx.ModelInfo.Catalog.lookup(catalog_id, model, core) do
      {:ok,
       %__MODULE__{
         context_window: entry[:context_window] || catalog.context_window,
         prices: entry[:prices] || catalog.prices,
         name: catalog.name,
         supports_images:
           if(Keyword.has_key?(entry, :supports_images),
             do: entry[:supports_images],
             else: catalog.supports_images
           )
       }}
    end
  end

  @typedoc """
  The billing of a model: `:subscription` when confirmed to bill a user's plan,
  `:api` for metered API calls billed directly by key, or `:unknown` when a CLI
  or external provider controls charges.
  """
  @type billing :: :subscription | :api | :unknown

  @typedoc "The effort levels of a model and the one it uses by default; `nil` for none."
  @type effort :: {[String.t()], String.t()} | nil

  @doc """
  The `providers.list` entries of `models`, each with `billing`, `effort`, a human
  `display_name`, and `legacy` (see `classify_legacy/1`).
  """
  @spec listing([{String.t(), t()}], billing(), effort()) :: [map()]
  def listing(models, billing, effort \\ nil) do
    {levels, default} = effort || {[], nil}
    legacy = models |> Enum.map(&elem(&1, 0)) |> classify_legacy()

    for {id, info} <- models do
      %{
        id: id,
        display_name: display_name(id, info.name),
        billing: billing,
        context_window: info.context_window,
        effort_levels: levels,
        default_effort: default,
        legacy: MapSet.member?(legacy, id)
      }
    end
  end

  @doc """
  The human name of model `id`: the catalog `name` when it is set and is not the raw id, else
  a name formatted from the id (`"claude-opus-5-5"` gives `"Claude Opus 5.5"`). A provider
  prefix (`"openai/"`) is dropped, and a date snapshot goes in parentheses
  (`"Claude Haiku 4.5 (2025-10-01)"`).
  """
  @spec display_name(String.t(), String.t() | nil) :: String.t()
  def display_name(id, name \\ nil)

  def display_name(id, name) when is_binary(name) do
    name = String.trim(name)
    if name in ["", id, model_part(id)], do: format(id), else: name
  end

  def display_name(id, _name), do: format(id)

  defp format(id) do
    {base, date} = id |> model_part() |> split_date()

    case {base |> tokens() |> label(), date} do
      {"", _date} -> id
      {label, nil} -> label
      {label, date} -> "#{label} (#{date})"
    end
  end

  defp label(["claude" | rest]), do: Enum.join(["Claude" | rest |> merge_minor() |> words()], " ")

  defp label([<<"o", digit, _::binary>> | _] = tokens) when digit in ?0..?9,
    do: Enum.join(tokens, "-")

  defp label(["gpt", <<digit, _::binary>> = version | rest]) when digit in ?0..?9,
    do: "GPT-" <> version <> gpt_rest(rest)

  defp label(tokens), do: tokens |> words() |> Enum.join(" ")

  defp gpt_rest([name | rest]) when name not in @gpt_variants,
    do: "-" <> word(name) <> gpt_rest(rest)

  defp gpt_rest(rest), do: Enum.map_join(rest, &(" " <> word(&1)))

  defp words(tokens), do: Enum.map(tokens, &word/1)

  defp word(token) do
    lower = String.downcase(token)

    cond do
      brand = @brands[lower] -> brand
      Regex.match?(@size, lower) -> String.upcase(token)
      true -> upcase_first(token)
    end
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(""), do: ""

  @doc """
  The ids among `ids` (the models of one provider) that are older than the provider's current
  generation, so a model picker can put them behind "Show more". With 4 models or fewer none is
  legacy. A model is legacy when:

    * it is a date snapshot (`-YYYYMMDD` or `-YYYY-MM-DD`) and the list has its undated alias
      or a later snapshot of it;
    * its family (`claude`, `gpt`, `gemini`, `o`, ...) has a newer major version
      (`gpt-4o` next to `gpt-6-sol`);
    * its family has a version at least half a major version newer in the same major
      (`gemini-2.0-flash` next to `gemini-2.5-pro`, `claude-opus-4` next to `claude-sonnet-4-5`);
    * its line (the family and the other words of the id) has a newer version
      (`claude-opus-5` next to `claude-opus-5-5`, `gpt-5-mini` next to `gpt-5.4-mini`).

  The newest version of a family, or the latest snapshot of an id, is never legacy, so at least
  one model of a non-empty list stays current.
  """
  @spec classify_legacy([String.t()]) :: MapSet.t(String.t())
  def classify_legacy(ids) when length(ids) <= @max_short_list, do: MapSet.new()

  def classify_legacy(ids) do
    all = Enum.map(ids, &{&1, generation(&1)})

    latest =
      Enum.reduce(all, %{}, fn {_id, gen}, acc ->
        date = gen.date || "9"
        Map.update(acc, gen.base, date, &max(&1, date))
      end)

    versions =
      Enum.reduce(all, %{}, fn
        {_id, %{version: nil}}, acc ->
          acc

        {_id, %{version: {family, words, v}}}, acc ->
          acc
          |> Map.update(family, v, &max(&1, v))
          |> Map.update({family, words}, v, &max(&1, v))
      end)

    for {id, gen} <- all,
        (gen.date != nil and latest[gen.base] > gen.date) or older?(gen.version, versions),
        into: MapSet.new(),
        do: id
  end

  defp older?(nil, _versions), do: false

  defp older?({family, words, [major | _] = version}, versions) do
    [newest_major | _] = newest = versions[family]

    major < newest_major or
      (major == newest_major and minor(newest) - minor(version) >= 5) or
      versions[{family, words}] > version
  end

  defp minor([_major, minor | _rest]), do: minor
  defp minor([_major]), do: 0

  # The base (the id without its date, with its provider prefix), the date, and
  # `{family, words, version}` from the first version token, or nil for an id with none.
  defp generation(id) do
    {base, date} = id |> String.downcase() |> split_date()
    %{base: base, date: date, version: base |> model_part() |> tokens() |> version()}
  end

  defp version(tokens) do
    case Enum.split_while(tokens, &(not version_token?(&1))) do
      {_before, []} -> nil
      {before, [token | rest]} -> version(before, tl(Regex.run(@versioned, token)), rest)
    end
  end

  # Claude tiers come before the version since Claude 4 (`claude-opus-4-5`) and after it
  # before (`claude-3-7-sonnet`); all are one family.
  defp version(["claude" | tiers], ["", number, suffix], rest) do
    [number | rest] = merge_minor([number | rest])
    {"claude", tiers ++ ([suffix | rest] -- [""]), numbers(number)}
  end

  defp version(before, [prefix, number, suffix], rest),
    do: {Enum.join(before ++ ([prefix] -- [""]), "-"), [suffix | rest] -- [""], numbers(number)}

  defp numbers(number), do: number |> String.split(".") |> Enum.map(&String.to_integer/1)

  defp version_token?(token),
    do: Regex.match?(@versioned, token) and not Regex.match?(@size, token)

  # Claude ids write a version as two tokens: `claude-3-7-sonnet`, `claude-opus-4-5`.
  defp merge_minor([major, minor | rest]) do
    if Regex.match?(~r/^\d{1,2}$/, major) and Regex.match?(~r/^\d{1,2}$/, minor),
      do: [major <> "." <> minor | rest],
      else: [major | merge_minor([minor | rest])]
  end

  defp merge_minor(tokens), do: tokens

  defp model_part(id), do: id |> String.split("/") |> List.last()

  defp tokens(id), do: String.split(id, ~r/[-_:\s]+/, trim: true)

  defp split_date(id) do
    case Regex.run(~r/^(.+)-(20\d\d)-?(\d\d)-?(\d\d)$/, id) do
      [_id, base, year, month, day] -> {base, "#{year}-#{month}-#{day}"}
      nil -> {id, nil}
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
  defp entry_key(:supports_images, value) when is_boolean(value), do: {:ok, value}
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
