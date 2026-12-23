defmodule Helyx.Hook.Notify do
  @max_text_bytes 1_024
  @timeout_ms 5_000
  @events [:turn_end, :tool_error, :ask]
  @keys [:url, :push, :headers, :events, :req_options]
  @push_events [:ask, :turn_end]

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
  `:req_options`, more `Req` options (a test seam); and `:push`, the pid or
  name of a `Helyx.Push` server. A config needs `:url`, `:push`, or both.
  A product may also set `:notify_hook_push` to a default push server name or
  via-tuple used while that process is running whenever `:notify_hook` is
  unset or omits `:push`. With no config nothing goes; a config of another
  shape logs a warning and nothing goes. A product may also set `:notify_hook_push` to a registered
  push server name: while that process is running, it serves as the default
  `:push` when `:notify_hook` is unset or is a non-empty keyword list without
  a `:push` key, leaving caller overrides (including `nil`, `[]`, `false`, or
  explicit `:push`) untouched.

  With `:push`, an ask and a turn end also go as a push alert to the paired
  phones: an ask has the title "Needs you" and the question as its body; a
  turn end has the folder of the session and the stop reason as its title.
  The alert links to `helyx://thread/<session_id>`. A push server that is not
  running logs a warning.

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

  defp env do
    core = Helyx.PluginConfig.current_core()

    case Helyx.PluginConfig.fetch(core, :notify_hook) do
      :error -> if default_push = default_push(core), do: [push: default_push], else: nil
      {:ok, [_ | _] = opts} -> put_default_push(opts, core)
      {:ok, other} -> other
    end
  end

  defp put_default_push(opts, core) do
    if Keyword.keyword?(opts) and not Keyword.has_key?(opts, :push) do
      if default_push = default_push(core), do: Keyword.put(opts, :push, default_push), else: opts
    else
      opts
    end
  end

  defp default_push(core) do
    case Helyx.PluginConfig.get(core, :notify_hook_push) do
      name when is_atom(name) and name != nil -> if Process.whereis(name), do: name
      {:via, _, _} = via -> if via_running?(via), do: via
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid
      _ -> nil
    end
  end

  defp via_running?(via) do
    GenServer.whereis(via) != nil
  rescue
    ArgumentError -> false
  end

  defp question(%{"questions" => [%{"question" => text} | _]}) when is_binary(text),
    do: "the user is asked: " <> text

  defp question(_arguments), do: "the user is asked a question"

  @doc false
  @spec notify(atom(), map(), String.t(), term()) :: {:ok, pid()} | :pushed | :skip
  def notify(event, input, text, env) do
    case config(env) do
      {:ok, config} ->
        if event in config.events, do: send_all(config, event, input, text), else: :skip

      :none ->
        :skip

      {:error, key} ->
        Logger.warning("the config :notify_hook is invalid at #{inspect(key)}; no webhook goes")
        :skip
    end
  end

  defp send_all(config, event, input, text) do
    pushed = push(config[:push], event, input)

    cond do
      config[:url] -> {:ok, post(config, body(event, input, text))}
      pushed -> :pushed
      true -> :skip
    end
  end

  defp push(server, event, input) when server != nil and event in @push_events do
    Helyx.Push.notify(server, alert(event, input))
    true
  catch
    :exit, reason ->
      Logger.warning(
        "the push server #{inspect(server)} is not available: #{inspect(reason, limit: 5)}"
      )

      true
  end

  defp push(_server, _event, _input), do: false

  defp alert(:ask, input) do
    %{
      title: "Needs you",
      body: ask_body(input[:arguments]),
      session_id: input.session_id,
      kind: :ask,
      data: %{turn_id: input[:turn_id]}
    }
  end

  defp alert(:turn_end, input) do
    label = if is_binary(input[:cwd]), do: Path.basename(input.cwd), else: "Helyx"

    %{
      title: "#{label} · #{input[:stop_reason]}",
      body: turn_body(input[:stop_reason]),
      session_id: input.session_id,
      kind: :turn_end,
      data: %{turn_id: input[:turn_id]}
    }
  end

  defp ask_body(%{"questions" => [%{"question" => text} | _]}) when is_binary(text), do: text
  defp ask_body(_arguments), do: "A question waits for your answer."

  defp turn_body(:error), do: "The turn stopped with an error."
  defp turn_body(reason), do: "The turn ended: #{reason}."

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
      not target?(config[:url], config[:push]) ->
        {:error, :url}

      not push?(config[:push]) ->
        {:error, :push}

      not (is_list(config.headers) and Enum.all?(config.headers, &header?/1)) ->
        {:error, :headers}

      not (is_list(config.events) and config.events -- @events == []) ->
        {:error, :events}

      true ->
        {:ok, config}
    end
  end

  # A webhook URL, a push server, or both.
  defp target?(nil, push), do: push != nil
  defp target?(url, _push), do: url?(url)

  defp url?(url) when is_binary(url) do
    match?(
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and host not in [nil, ""],
      URI.parse(url)
    )
  end

  defp url?(_url), do: false

  defp push?(server),
    do: server == nil or is_pid(server) or is_atom(server) or match?({:via, _, _}, server)

  defp header?({name, value}), do: is_binary(name) and is_binary(value)
  defp header?(_header), do: false
end
