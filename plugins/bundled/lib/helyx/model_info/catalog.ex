defmodule Helyx.ModelInfo.Catalog do
  @moduledoc false
  # Loads and daily-refreshes the bundled/cached models.dev pricing and context-window catalog.

  import Helyx.Usage, only: [wire_window?: 1]

  @catalog_ids ~w(anthropic openai opencode-go openrouter)
  @defaults %{
    dir: "~/.helyx/cache",
    url: "https://models.dev/api.json",
    req_options: [],
    fetch_ms: 60_000
  }
  @max_bytes 16 * 1024 * 1024
  @chunk_ms 30_000
  @day_s 86_400
  @max_fetch_ms @day_s * 1000
  @max_id_bytes 256
  @max_name_bytes 256
  @price_keys %{
    "input" => :input,
    "output" => :output,
    "cache_read" => :cache_read,
    "cache_write" => :cache_write
  }

  @doc false
  @spec lookup(String.t() | nil, String.t(), Helyx.Core.name() | nil) ::
          {:ok, Helyx.ModelInfo.t()} | {:error, {:bad_config, [term()]}}
  def lookup(catalog_id, model, core \\ nil) do
    with {:ok, config} <- config(core) do
      {:ok, entry(catalog_id, model, config)}
    end
  end

  defp entry(nil, _model, _config), do: %Helyx.ModelInfo{}

  defp entry(id, model, config) do
    data = load(config.dir)
    refresh(config)
    get_in(data, [id, model]) || %Helyx.ModelInfo{}
  end

  @doc "The models of the catalog `catalog_id` with their entries, sorted by id."
  @spec entries(String.t() | nil, Helyx.Core.name() | nil) :: [{String.t(), Helyx.ModelInfo.t()}]
  def entries(catalog_id, core \\ nil)
  def entries(nil, _core), do: []

  def entries(catalog_id, core) do
    case config(core) do
      {:ok, config} ->
        data = load(config.dir)
        refresh(config)
        data |> Map.get(catalog_id, %{}) |> Enum.sort()

      {:error, _reason} ->
        []
    end
  end

  @doc false
  @spec ids() :: [String.t()]
  def ids, do: @catalog_ids

  defp config(core) do
    env = Helyx.PluginConfig.get(core, :model_catalog, [])

    with {:ok, keys} <- Helyx.ModelInfo.check(env, [:model_catalog], &config_key/2) do
      config = Map.merge(@defaults, Map.new(keys))
      {:ok, %{config | dir: Path.expand(config.dir)}}
    end
  end

  defp config_key(:dir, dir) when is_binary(dir) and dir != "", do: {:ok, dir}
  defp config_key(:url, nil), do: {:ok, nil}
  defp config_key(:url, url) when is_binary(url), do: if(http?(url), do: {:ok, url}, else: :error)
  defp config_key(:fetch_ms, ms) when ms in 1..@max_fetch_ms//1, do: {:ok, ms}

  defp config_key(:req_options, options),
    do: if(Keyword.keyword?(options), do: {:ok, options}, else: :error)

  defp config_key(_key, _value), do: :error

  # Check `String.valid?/1` before `URI.new/1`, which raises on non-UTF-8 binaries.
  defp http?(url) do
    String.valid?(url) and
      match?(
        {:ok, %URI{scheme: scheme, host: <<_, _::binary>>}} when scheme in ["http", "https"],
        URI.new(url)
      )
  end

  @doc false
  @spec slim(term()) :: %{String.t() => %{String.t() => Helyx.ModelInfo.t()}}
  def slim(api) when is_map(api) do
    for id <- @catalog_ids,
        %{"models" => models} when is_map(models) <- [api[id]],
        models = models(models),
        models != %{},
        into: %{},
        do: {id, models}
  end

  def slim(_api), do: %{}

  defp models(models) do
    for {model, entry} <- models,
        id?(model),
        entry = entry(entry),
        entry.context_window != nil or entry.prices != nil,
        into: %{} do
      {model, entry}
    end
  end

  defp id?(id), do: is_binary(id) and byte_size(id) in 1..@max_id_bytes

  defp entry(entry) when is_map(entry) do
    %Helyx.ModelInfo{
      context_window: window(entry["limit"]),
      prices: prices(entry["cost"]),
      name: name(entry["name"]),
      supports_images: supports_images(entry["modalities"])
    }
  end

  defp entry(_entry), do: %Helyx.ModelInfo{}

  defp supports_images(%{"input" => inputs}) when is_list(inputs), do: "image" in inputs
  defp supports_images(_modalities), do: nil

  # The display name of models.dev; a cache written before names were kept has none.
  defp name(name) when is_binary(name) and byte_size(name) <= @max_name_bytes do
    name = String.trim(name)
    if name != "" and String.printable?(name), do: name
  end

  defp name(_name), do: nil

  defp window(%{"context" => context}) when wire_window?(context), do: context
  defp window(_limit), do: nil

  defp prices(cost) do
    case Helyx.ModelInfo.check_prices(keywords(cost)) do
      {:ok, prices} -> prices
      {:error, _reason} -> nil
    end
  end

  defp keywords(cost) when is_map(cost) do
    prices = for {key, price} <- cost, atom = @price_keys[key], do: {atom, price}
    if Map.has_key?(cost, "tiers"), do: prices ++ [tiers: tiers(cost["tiers"])], else: prices
  end

  defp keywords(cost), do: cost

  defp tiers(tiers) when is_list(tiers), do: Enum.map(tiers, &tier/1)
  defp tiers(tiers), do: tiers

  defp tier(%{"tier" => %{"type" => "context", "size" => size}} = tier),
    do: {size, keywords(tier)}

  defp tier(_tier), do: :not_a_context_tier

  @doc false
  @spec json(map()) :: map()
  def json(data) do
    Map.new(data, fn {id, models} ->
      {id, %{"models" => Map.new(models, fn {model, entry} -> {model, json_entry(entry)} end)}}
    end)
  end

  defp json_entry(entry) do
    %{"limit" => entry.context_window && %{"context" => entry.context_window}}
    |> Map.put("cost", entry.prices && json_prices(entry.prices))
    |> Map.put("name", entry.name)
    |> Map.put("modalities", json_modalities(entry.supports_images))
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  defp json_modalities(nil), do: nil
  defp json_modalities(true), do: %{"input" => ["text", "image"]}
  defp json_modalities(false), do: %{"input" => ["text"]}

  defp json_prices(prices) do
    {tiers, set} = Map.pop(prices, :tiers)
    json = Map.new(set, fn {key, price} -> {Atom.to_string(key), price} end)

    if tiers,
      do: Map.put(json, "tiers", Enum.map(tiers, &json_tier/1)),
      else: json
  end

  defp json_tier({size, set}),
    do: Map.put(json_prices(set), "tier", %{"type" => "context", "size" => size})

  defp load(dir) do
    :persistent_term.get({__MODULE__, dir}, nil) ||
      put(dir, read(cache(dir)) || snapshot())
  end

  defp put(dir, data) do
    :persistent_term.put({__MODULE__, dir}, data)
    data
  end

  defp read(path) do
    with true <- File.regular?(path),
         {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= @max_bytes <-
           File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)),
         {:ok, json} <- Helyx.JSON.decode(bytes),
         data when data != %{} <- slim(json) do
      data
    else
      _bad -> nil
    end
  end

  defp snapshot do
    path = Application.app_dir(:helyx_plugins, "priv/models_dev.json")
    {:ok, json} = path |> File.read!() |> Helyx.JSON.decode()
    slim(json)
  end

  defp cache(dir), do: Path.join(dir, "models.dev.json")
  defp marker(dir), do: Path.join(dir, "models.dev.attempt")

  defp refresh(%{url: nil}), do: :ok

  defp refresh(config) do
    if stale?(config.dir), do: spawn(fn -> register() && run(config) end)
    :ok
  end

  defp stale?(dir) do
    case File.stat(marker(dir), time: :posix) do
      # `abs/1` treats future-dated markers (clock set back) as stale too.
      {:ok, %{mtime: mtime}} -> abs(System.os_time(:second) - mtime) > @day_s
      {:error, _reason} -> true
    end
  end

  defp register do
    Process.register(self(), __MODULE__)
  rescue
    ArgumentError -> false
  end

  # Re-check `stale?/1` under the registered name and touch the marker before fetching so failures rate-limit too.
  defp run(config) do
    with true <- stale?(config.dir),
         :ok <- File.mkdir_p(config.dir),
         :ok <- File.touch(marker(config.dir)),
         {:ok, body} <- fetch(config),
         {:ok, json} <- Helyx.JSON.decode(body),
         data when data != %{} <- slim(json) do
      write(config.dir, data)
    end
  end

  defp fetch(config) do
    task = Task.async(fn -> get(config) end)
    result = Task.yield(task, config.fetch_ms) || Task.shutdown(task, :brutal_kill)

    case result do
      {:ok, {:ok, %{status: 200, body: body}}} when is_list(body) ->
        {:ok, IO.iodata_to_binary(body)}

      _failed ->
        :error
    end
  end

  defp get(config) do
    # Put our options last so user `req_options` cannot override timeout, retry, or body cap.
    Req.get(
      config.url,
      config.req_options ++ [receive_timeout: @chunk_ms, retry: false, into: &collect/2]
    )
  end

  defp collect({:data, data}, {req, resp}) do
    resp = Req.Response.update_private(resp, :bytes, byte_size(data), &(&1 + byte_size(data)))

    if Req.Response.get_private(resp, :bytes) > @max_bytes,
      do: {:halt, {req, %{resp | body: :too_large}}},
      else: {:cont, {req, %{resp | body: [resp.body, data]}}}
  end

  defp write(dir, data) do
    tmp = "#{cache(dir)}.#{System.pid()}.#{System.unique_integer([:positive])}"
    encoded = JSON.encode!(json(data))

    with true <- byte_size(encoded) <= @max_bytes,
         :ok <- File.write(tmp, encoded),
         :ok <- File.rename(tmp, cache(dir)) do
      put(dir, data)
    else
      _error -> File.rm(tmp)
    end
  end
end
