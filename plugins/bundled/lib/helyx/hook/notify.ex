defmodule Helyx.Hook.Notify do
  @max_text_bytes 1_024
  @timeout_ms 5_000
  @events [:turn_end, :tool_error, :ask]
  @keys [:url, :headers, :events, :req_options]

  @moduledoc """
  A webhook of the events that a user waits for: a hook plugin that posts a
  small JSON object to a URL of the user's (an ntfy topic, a Pushover or
  Slack relay) when a turn ends (`before_settle`), a tool call fails
  (`after_tool` with an error), or the `question` tool asks the user
  (`before_tool`). It never changes a call or a turn: it allows, keeps, and
  settles.

  The config is the env key `:notify_hook` of `helyx_plugins`: `:url`, an
  `http` or `https` URL; `:headers`, a list of `{name, value}` strings;
  `:events`, the events to post, of `#{inspect(@events)}` (default all); and
  `:req_options`, more `Req` options (a test seam). With no config nothing
  goes; a config of another shape logs a warning and nothing goes.

  The body is `%{"event", "session_id", "turn_id", "tool", "text"}`, with
  `text` cut at #{@max_text_bytes} bytes. The post runs in a Task of its own
  with a #{@timeout_ms} ms timeout and no retry, so a slow or failed webhook
  holds no session.
  """

  @behaviour Helyx.Hook

  require Logger

  @impl true
  def limit(_point), do: 1_000

  @impl true
  def before_tool(%{tool: "question"} = call) do
    notify(:ask, call, question(call.arguments), env())
    :allow
  end

  def before_tool(_call), do: :allow

  @impl true
  def after_tool(%{result: {:error, text}} = input) do
    notify(:tool_error, input, "#{input[:tool]} failed: #{text}", env())
    :keep
  end

  def after_tool(_input), do: :keep

  @impl true
  def before_settle(settle) do
    notify(:turn_end, settle, "the turn ended: #{settle.stop_reason}", env())
    :settle
  end

  defp env, do: Application.get_env(:helyx_plugins, :notify_hook)

  defp question(%{"questions" => [%{"question" => text} | _]}) when is_binary(text),
    do: "the user is asked: " <> text

  defp question(_arguments), do: "the user is asked a question"

  @doc false
  @spec notify(atom(), map(), String.t(), term()) :: {:ok, pid()} | :skip
  def notify(event, input, text, env) do
    case config(env) do
      {:ok, config} ->
        if event in config.events, do: {:ok, post(config, body(event, input, text))}, else: :skip

      :none ->
        :skip

      {:error, key} ->
        Logger.warning("the config :notify_hook is invalid at #{inspect(key)}; no webhook goes")
        :skip
    end
  end

  defp body(event, input, text) do
    %{
      "event" => Atom.to_string(event),
      "session_id" => input[:session_id],
      "turn_id" => input[:turn_id],
      "tool" => input[:tool],
      "text" => Helyx.Text.cap(text, @max_text_bytes, :head)
    }
  end

  defp post(config, body) do
    {:ok, pid} =
      Task.start(fn ->
        [
          url: config.url,
          json: body,
          headers: config.headers,
          receive_timeout: @timeout_ms,
          connect_options: [timeout: @timeout_ms],
          retry: false,
          redirect: false
        ]
        |> Keyword.merge(config.req_options)
        |> Req.post()
        |> posted()
      end)

    pid
  end

  defp posted({:ok, %Req.Response{status: status}}) when status in 200..299, do: :ok

  defp posted({:ok, %Req.Response{status: status}}),
    do: Logger.warning("the notify webhook answered #{status}")

  defp posted({:error, error}),
    do: Logger.warning("the notify webhook failed: #{Exception.message(error)}")

  defp config(nil), do: :none

  # `--` removes each allowed key once, catching both unknown and duplicate keys.
  defp config(env) do
    if Keyword.keyword?(env) and Keyword.keys(env) -- @keys == [],
      do: check(Map.merge(%{headers: [], events: @events, req_options: []}, Map.new(env))),
      else: {:error, :notify_hook}
  end

  defp check(config) do
    cond do
      not url?(config[:url]) ->
        {:error, :url}

      not (is_list(config.headers) and Enum.all?(config.headers, &header?/1)) ->
        {:error, :headers}

      not (is_list(config.events) and config.events -- @events == []) ->
        {:error, :events}

      true ->
        {:ok, config}
    end
  end

  defp url?(url) when is_binary(url) do
    match?(
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and host not in [nil, ""],
      URI.parse(url)
    )
  end

  defp url?(_url), do: false

  defp header?({name, value}), do: is_binary(name) and is_binary(value)
  defp header?(_header), do: false
end
