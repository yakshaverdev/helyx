defmodule Helyx.Provider.OpenAI do
  @moduledoc """
  A model provider that speaks the OpenAI chat completions wire format with
  server-sent event streaming. It names no vendor: each endpoint is data, a
  `Helyx.Provider.OpenAI.Endpoint`, and its id is the prefix of the model
  ref.

  Registered as a plugin, this module serves every endpoint of
  `:openai_endpoints` (from Core's `plugin_config:`, falling back to the
  `:helyx_plugins` application env), a list of keyword lists, read once by Core
  at start:

      config :helyx_plugins, :openai_endpoints, [
        [
          id: "openai",
          base_url: "https://api.openai.com/v1",
          key_env: "OPENAI_API_KEY",
          prompt_cache: :auto
        ],
        [id: "ollama", base_url: "http://localhost:11434/v1"]
      ]

  With no such env it serves `openai/<model>` and `openrouter/<model>` with
  `prompt_cache: :auto`. `:prompt_cache` accepts `:auto` (sends
  `prompt_cache_key` on OpenAI and OpenRouter `openai/*`, and Anthropic
  `cache_control` breakpoints on OpenRouter `anthropic/*`), `:openai`,
  `:anthropic`, or `:none` (default for custom endpoints). A module can also
  serve one endpoint fixed at compile time:

      defmodule Acme.Provider.Local do
        use Helyx.Provider.OpenAI, id: "local", base_url: "http://localhost:11434/v1"
      end

  Invalid endpoints raise `ArgumentError`, and every request sends
  `User-Agent: helyx/<version>`.
  """

  use Helyx.Provider.Loop

  alias Helyx.Provider.OpenAI.{Endpoint, ErrorText, Events, Messages}
  alias Helyx.ProviderError

  @default_endpoints [
    [
      id: "openai",
      base_url: "https://api.openai.com/v1",
      key_env: "OPENAI_API_KEY",
      catalog: "openai",
      prompt_cache: :auto
    ],
    [
      id: "openrouter",
      base_url: "https://openrouter.ai/api/v1",
      key_env: "OPENROUTER_API_KEY",
      catalog: "openrouter",
      prompt_cache: :auto
    ]
  ]

  defmacro __using__(opts) do
    quote do
      use Helyx.Provider.Loop

      @helyx_endpoint Helyx.Provider.OpenAI.Endpoint.new!(unquote(opts))

      @impl Helyx.Provider
      def id, do: @helyx_endpoint.id

      @impl Helyx.Provider
      def max_output_tokens?, do: true

      @impl Helyx.Provider.Loop
      def stream(model, context, opts),
        do: Helyx.Provider.OpenAI.stream(@helyx_endpoint, model, context, opts)

      @doc false
      def status(opts \\ []),
        do: Helyx.Provider.OpenAI.endpoint_status(@helyx_endpoint, Keyword.get(opts, :core))
    end
  end

  @doc "The configured endpoints, checked; a bad entry raises `ArgumentError`."
  @spec endpoints(Helyx.Core.name() | nil) :: [Endpoint.t()]
  def endpoints(core \\ nil) when is_atom(core) do
    core
    |> Helyx.PluginConfig.get(:openai_endpoints, @default_endpoints)
    |> check_endpoints()
  end

  defp check_endpoints(entries) do
    unless is_list(entries),
      do: raise(ArgumentError, "bad :openai_endpoints: #{inspect(entries)}")

    endpoints = Enum.map(entries, &Endpoint.new!/1)
    ids = Enum.map(endpoints, & &1.id)

    if ids != Enum.uniq(ids),
      do:
        raise(ArgumentError, "duplicate :openai_endpoints id: #{inspect(ids -- Enum.uniq(ids))}")

    endpoints
  end

  @impl Helyx.Provider
  def ids, do: Enum.map(endpoints(), & &1.id)

  @impl Helyx.Provider
  def ids(config) when is_map(config) do
    config
    |> Helyx.PluginConfig.from_map(:openai_endpoints, @default_endpoints)
    |> check_endpoints()
    |> Enum.map(& &1.id)
  end

  @impl Helyx.Provider
  def max_output_tokens?, do: true

  @impl Helyx.Provider.Loop
  def stream(model, context, opts) do
    id = Keyword.fetch!(opts, :provider_id)
    core = Keyword.get(opts, :core)

    case Enum.find(endpoints(core), &(&1.id == id)) do
      nil -> {:error, {:unknown_provider, id}}
      endpoint -> stream(endpoint, model, context, opts)
    end
  end

  @doc false
  @spec status(String.t(), Helyx.Core.name() | nil) :: %{
          optional(:reason) => :unavailable,
          kind: :api,
          available: boolean(),
          models: [String.t()],
          model_info: [map()]
        }
  def status(id, core \\ nil) do
    case Enum.find(endpoints(core), &(&1.id == id)) do
      nil -> %{kind: :api, available: false, models: [], model_info: [], reason: :unavailable}
      endpoint -> endpoint_status(endpoint, core)
    end
  end

  @chunk_idle_ms 120_000
  @max_key_bytes 4_096

  @doc false
  @spec stream(Endpoint.t(), String.t(), Helyx.Context.t(), keyword()) ::
          {:ok, Enumerable.t()} | {:error, term()}
  def stream(endpoint, model, context, opts) do
    core = Keyword.get(opts, :core)

    with {:ok, info} <- Helyx.ModelInfo.lookup_for(core, endpoint.id, endpoint.catalog, model),
         {:ok, req_options} <- req_options(core),
         {:ok, key} <- key(endpoint.key_env) do
      request = request(endpoint, model, context, opts, key, req_options)
      mask = mask(key)
      meta = %{provider: endpoint.id, model: model}
      events = request |> chunks(meta) |> Events.events(info)
      {:ok, Stream.map(events, &text_error(&1, endpoint.id, key, mask))}
    end
  end

  # The chat completions request sends no reasoning effort, so no model has effort levels.
  @doc false
  @spec endpoint_status(Endpoint.t(), Helyx.Core.name() | nil) :: %{
          kind: :api,
          available: boolean(),
          models: [String.t()],
          model_info: [map()]
        }
  def endpoint_status(endpoint, core \\ nil) do
    models = Helyx.ModelInfo.Catalog.entries(endpoint.catalog, core)

    %{
      kind: :api,
      available: match?({:ok, _key}, key(endpoint.key_env)),
      models: Enum.map(models, &elem(&1, 0)),
      model_info: Helyx.ModelInfo.listing(models, :api)
    }
  end

  # Never pass raw HTTP bodies/messages/payloads into errors (gateways can echo API keys); redact other events.
  defp text_error({:error, {:http_status, status, body}}, id, key, _mask) do
    {:error,
     ProviderError.reason(
       id,
       status,
       ErrorText.http(status, body, key),
       {:http_status, status, ""}
     )}
  end

  defp text_error({:error, {:api_error, error}}, id, key, _mask),
    do:
      {:error, ProviderError.reason(id, :api_error, ErrorText.api(error, key), {:api_error, ""})}

  defp text_error({:error, {:bad_chunk, _payload}}, _id, _key, _mask),
    do: {:error, {:bad_chunk, ""}}

  defp text_error(event, _id, _key, mask), do: redact(event, mask)

  defp key(nil), do: {:ok, nil}

  defp key(name) do
    case System.fetch_env(name) do
      {:ok, ""} -> {:error, {:missing_env, name}}
      :error -> {:error, {:missing_env, name}}
      {:ok, key} -> if key?(key), do: {:ok, key}, else: {:error, {:bad_env, name}}
    end
  end

  defp key?(key),
    do: byte_size(key) <= @max_key_bytes and key =~ ~r/\A[A-Za-z0-9\-._~+\/]+=*\z/

  defp req_options(core) do
    options = Helyx.PluginConfig.get(core, :openai_req_options, [])

    if Keyword.keyword?(options),
      do: {:ok, options},
      else: {:error, {:bad_config, [:openai_req_options]}}
  end

  defp request(endpoint, model, context, opts, key, req_options) do
    encoded_body = Messages.canonical_json!(body(endpoint, model, context, opts))
    custom_headers = headers(endpoint.headers, opts)
    present = MapSet.new(custom_headers, fn {name, _} -> String.downcase(name) end)

    default_headers =
      for {name, _} = pair <- [
            {"accept", "application/json"},
            {"content-type", "application/json"}
          ],
          not MapSet.member?(present, name),
          do: pair

    req_headers = default_headers ++ custom_headers

    Req.new(
      [
        base_url: endpoint.base_url,
        url: "/chat/completions",
        headers: req_headers,
        user_agent: "helyx/#{Application.spec(:helyx, :vsn)}",
        body: encoded_body,
        into: :self,
        receive_timeout: @chunk_idle_ms,
        # Override Req defaults; `post/3` owns retries, redirects, and error responses.
        retry: false,
        redirect: false,
        http_errors: :return
      ] ++ auth(key) ++ req_options
    )
  end

  defp auth(nil), do: [auth: nil]
  defp auth(key), do: [auth: {:bearer, key}]

  defp headers(headers, opts), do: for({name, value} <- headers, do: {name, value(value, opts)})

  defp value(:session_id, opts), do: Keyword.fetch!(opts, :session_id)
  defp value(value, _opts), do: value

  defp body(endpoint, model, context, opts) do
    core = Keyword.get(opts, :core)
    resolver = content_resolver(core, opts)
    cache_mode = resolve_prompt_cache(endpoint, model, Keyword.get(opts, :prompt_cache))

    msg_opts = [
      supports_images?: resolve_supports_images(endpoint, model, core, opts),
      content_resolver: resolver,
      resolver_ctx: %{core: core, session_id: opts[:session_id], cwd: opts[:cwd]},
      cache_control?: cache_mode == :anthropic
    ]

    %{
      model: model,
      stream: true,
      stream_options: %{include_usage: true},
      messages: Messages.encode(context, msg_opts)
    }
    |> put_tools(context.tools, cache_mode == :anthropic)
    |> put_prompt_cache_key(cache_mode, opts[:session_id])
    |> put_limit(endpoint.max_tokens_field, opts[:max_output_tokens])
  end

  defp resolve_prompt_cache(_endpoint, _model, mode) when mode in [:openai, :anthropic, :none],
    do: mode

  defp resolve_prompt_cache(%Endpoint{prompt_cache: :auto} = endpoint, model, _override) do
    host = endpoint_host(endpoint.base_url)

    cond do
      endpoint.id == "openai" or host == "api.openai.com" ->
        :openai

      endpoint.id == "openrouter" or host == "openrouter.ai" ->
        cond do
          String.starts_with?(model, "anthropic/") -> :anthropic
          String.starts_with?(model, "openai/") -> :openai
          true -> :none
        end

      true ->
        :none
    end
  end

  defp resolve_prompt_cache(%Endpoint{prompt_cache: mode}, _model, _override), do: mode

  defp endpoint_host(url) do
    case URI.new(url) do
      {:ok, %URI{host: host}} when is_binary(host) -> String.downcase(host)
      _ -> nil
    end
  end

  # OpenAI enforces a 64-character maximum on `prompt_cache_key`.
  @max_prompt_cache_key_chars 64

  defp put_prompt_cache_key(body, :openai, session_id)
       when is_binary(session_id) and session_id != "" do
    Map.put(body, :prompt_cache_key, String.slice(session_id, 0, @max_prompt_cache_key_chars))
  end

  defp put_prompt_cache_key(body, _mode, _session_id), do: body

  defp resolve_supports_images(endpoint, model, core, opts) do
    case Keyword.get(opts, :supports_images) do
      bool when is_boolean(bool) -> bool
      _ -> configured_or_endpoint_supports_images(endpoint, model, core)
    end
  end

  defp configured_or_endpoint_supports_images(endpoint, model, core) do
    case explicit_model_supports_images(core, endpoint.id <> "/" <> model) do
      bool when is_boolean(bool) ->
        bool

      nil ->
        endpoint.supports_images and catalog_supports_images?(endpoint.catalog, model, core)
    end
  end

  defp explicit_model_supports_images(core, ref) do
    case Helyx.PluginConfig.get(core, :models, %{}) do
      %{^ref => entry} when is_list(entry) ->
        case Keyword.get(entry, :supports_images) do
          bool when is_boolean(bool) -> bool
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp catalog_supports_images?(catalog, model, core) do
    case Helyx.ModelInfo.Catalog.lookup(catalog, model, core) do
      {:ok, %Helyx.ModelInfo{supports_images: false}} -> false
      _ -> true
    end
  end

  defp content_resolver(core, opts) do
    case Keyword.get(opts, :content_resolver) || Helyx.PluginConfig.get(core, :content_resolver) do
      fun when is_function(fun, 2) -> fun
      _other -> nil
    end
  end

  defp put_tools(body, [], _cache_control?), do: body

  defp put_tools(body, tools, cache_control?) do
    encoded = Enum.map(tools, &tool/1)

    encoded =
      if cache_control? do
        List.update_at(encoded, -1, &Map.put(&1, :cache_control, %{type: "ephemeral"}))
      else
        encoded
      end

    Map.put(body, :tools, encoded)
  end

  defp put_limit(body, _field, nil), do: body
  defp put_limit(body, field, limit), do: Map.put(body, field, limit)

  defp tool(spec) do
    %{
      type: "function",
      function: %{name: spec.name, description: spec.description, parameters: spec.parameters}
    }
  end

  # Defer `Req.post/1` until stream consumption so `into: :self` delivers chunks to the turn Task.
  defp chunks(req, meta), do: Stream.flat_map([req], &post(&1, 0, meta))

  @max_retries 3
  @max_server_delay_ms 60_000

  defp post(req, retries, meta) do
    started = System.monotonic_time()
    result = Req.post(req)
    duration = System.monotonic_time() - started

    case result do
      {:ok, %Req.Response{status: 200, body: body}} ->
        emit(meta, retries, result, duration, :ok, nil)
        body

      result ->
        delay = delay(result, retries)
        {decision, wait_ms} = decision(delay, retries)
        emit(meta, retries, result, duration, decision, wait_ms)
        fail_or_retry(req, result, retries, delay, meta)
    end
  end

  defp fail_or_retry(req, result, retries, delay, meta) do
    case delay do
      {:wait, ms} when retries < @max_retries ->
        cancel(result)
        Process.sleep(ms)
        post(req, retries + 1, meta)

      {:too_long, status, ms} ->
        cancel(result)
        [{:error, {:retry_after_over_limit, status, ms}}]

      {:wait, _} ->
        [{:error, reason(result)}]

      :none ->
        [{:error, reason(result)}]
    end
  end

  defp decision({:wait, ms}, retries) when retries < @max_retries, do: {:wait, ms}
  defp decision({:wait, _ms}, _retries), do: {:give_up, nil}
  defp decision({:too_long, _status, ms}, _retries), do: {:too_long, ms}
  defp decision(:none, _retries), do: {:fail, nil}

  defp emit(meta, attempt, result, duration, decision, wait_ms) do
    :telemetry.execute(
      [:helyx, :provider, :attempt],
      %{duration: duration},
      Map.merge(meta, %{
        attempt: attempt,
        status: http_status(result),
        error: error(result),
        decision: decision,
        wait_ms: wait_ms
      })
    )
  end

  defp http_status({:ok, %Req.Response{status: status}}), do: status
  defp http_status(_result), do: nil

  defp error({:error, %Req.TransportError{reason: reason}}) when is_atom(reason), do: reason
  defp error({:error, _reason}), do: :other
  defp error(_result), do: nil

  defp cancel({:ok, resp}), do: Req.cancel_async_response(resp)
  defp cancel({:error, _}), do: :ok

  defp reason({:ok, resp}), do: {:http_status, resp.status, drain(resp)}
  defp reason({:error, reason}), do: reason

  defp delay({:ok, %Req.Response{status: status} = resp}, retries)
       when status in [408, 409, 429] or status in 500..599 do
    case server_delay(resp) do
      nil -> {:wait, backoff(retries)}
      ms when ms > @max_server_delay_ms -> {:too_long, status, ms}
      ms -> {:wait, ms}
    end
  end

  defp delay({:error, %Req.TransportError{}}, retries), do: {:wait, backoff(retries)}
  defp delay(_result, _retries), do: :none

  defp backoff(retries),
    do: round(min(500 * 2 ** retries, 8_000) * (1 - 0.25 * :rand.uniform()))

  @max_delay_bytes 12

  defp server_delay(resp) do
    Enum.find_value(Req.Response.get_header(resp, "retry-after-ms"), &integer_ms(&1, 1)) ||
      Enum.find_value(
        Req.Response.get_header(resp, "retry-after"),
        &(integer_ms(&1, 1_000) || date_ms(&1))
      )
  end

  defp integer_ms(value, _unit_ms) when byte_size(value) > @max_delay_bytes, do: nil

  defp integer_ms(value, unit_ms) do
    case Integer.parse(value) do
      {number, ""} when number >= 0 -> number * unit_ms
      _ -> nil
    end
  end

  defp date_ms(value) do
    with {:ok, date} <- Req.Utils.parse_http_date(value),
         ms when ms >= 0 <- DateTime.diff(date, DateTime.utc_now(), :millisecond) do
      ms
    else
      _ -> nil
    end
  end

  # Bound error body reads so an endless server response cannot stall; halting cancels the stream.
  defp drain(resp) do
    resp.body
    |> Enum.reduce_while("", fn chunk, body ->
      body = body <> chunk

      if byte_size(body) > ProviderError.max_text_bytes(),
        do: {:halt, body},
        else: {:cont, body}
    end)
    |> String.replace_invalid()
  end

  # Match both raw key and JSON-escaped `\/` form.
  defp mask(nil), do: nil
  defp mask(key), do: :binary.compile_pattern(Enum.uniq([key, String.replace(key, "/", "\\/")]))

  defp redact(term, nil), do: term

  defp redact(binary, mask) when is_binary(binary),
    do: :binary.replace(binary, mask, &String.duplicate("*", byte_size(&1)), [:global])

  defp redact(list, mask) when is_list(list), do: Enum.map(list, &redact(&1, mask))

  defp redact(map, mask) when is_map(map),
    do: map |> Map.to_list() |> redact(mask) |> Map.new()

  defp redact(tuple, mask) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> redact(mask) |> List.to_tuple()

  defp redact(term, _mask), do: term
end
