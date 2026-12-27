defmodule Helyx.Hook.Notify do
  @max_text_bytes 1_024
  @timeout_ms 5_000
  @events [:turn_end, :tool_error, :ask]
  @keys [:url, :push, :headers, :events, :req_options]
  @push_events [:ask, :turn_end]

  @moduledoc """
  A webhook and push notifier of the events that a user waits for: a hook
  plugin that posts a small JSON object to a URL of the user's (an ntfy topic,
  a Pushover or Slack relay) when a turn ends (`before_settle` for normal turns
  and a `Helyx.Sessions.watch/2` child watcher for failed turns), a tool call
  fails (`after_tool` with an error), or the `question` tool asks the user
  (`before_tool`). It never decides or alters a call or a turn: it returns
  `:pass`, `:keep`, and `:settle`. Because it exports `child_spec/1`, register
  it in Core's static `plugins:` list (not dynamic `ProductSupervisor` plugins).

  The config is `:notify_hook` (from Core's `plugin_config:`, falling back to
  the `:helyx_plugins` application env): `:url`, an `http` or `https` URL;
  `:headers`, a list of `{name, value}` strings; `:events`, the events to post,
  of `#{inspect(@events)}` (default all); `:req_options`, more `Req` options (a
  test seam); and `:push`, the pid or name of a `Helyx.Push` server. A config
  needs `:url`, `:push`, or both. A product may also set `:notify_hook_push` to
  a default push server name, pid, or via-tuple: while that process is running,
  it serves as the default `:push` when `:notify_hook` is unset or is a
  non-empty keyword list without a `:push` key, leaving caller overrides
  (including `nil`, `[]`, `false`, or explicit `:push`) untouched. With no
  config nothing goes; a config of another shape logs a warning and nothing
  goes.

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

  @doc "Starts the failed-turn watcher under Core. Core calls this with `core: name`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    core = Keyword.fetch!(opts, :core)

    %{
      id: {__MODULE__, core},
      start: {__MODULE__.Watcher, :start_link, [core]}
    }
  end

  @impl true
  def limit(_point), do: 1_000

  @impl true
  def before_tool(%{tool: "question"} = call) do
    notify(:ask, call, question(call.arguments), env())
    :pass
  end

  def before_tool(_call), do: :pass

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

  defp env, do: env_for(Helyx.PluginConfig.current_core())

  @doc false
  def env_for(core) do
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
  rescue
    error in ArgumentError ->
      Logger.warning(
        "the push server #{inspect(server)} is not available: #{Exception.message(error)}"
      )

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

  defmodule Watcher do
    @moduledoc false
    use GenServer

    alias Helyx.Hook.Notify

    @rewatch_ms 50
    @feed_keys [:live, :turn_end]

    def start_link(core), do: GenServer.start_link(__MODULE__, core)

    @impl true
    def init(core) do
      Process.flag(:trap_exit, true)

      state = %{
        core: core,
        dropped: nil,
        last_dropped: 0,
        feed_ref: nil,
        feed_timer: nil,
        sessions: %{},
        monitors: %{}
      }

      {:ok, watch_feed(state)}
    end

    @impl true
    def handle_info({:helyx_feed, pid, %Helyx.Sessions.Live{} = live}, state) do
      {:noreply, state |> maybe_resync() |> track_session(pid, live)}
    end

    def handle_info(
          {:helyx_feed, pid, %Helyx.Sessions.Sync{live: %Helyx.Sessions.Live{} = live}},
          state
        ) do
      {:noreply, track_session(state, pid, live)}
    end

    def handle_info(
          {:helyx_feed, _pid,
           %Helyx.Event{
             type: :turn_end,
             session_id: sid,
             turn_id: tid,
             data: %{outcome: :error} = data
           }},
          state
        ) do
      state = maybe_resync(state)
      cwd = get_in(state.sessions, [sid, :cwd])
      input = %{session_id: sid, turn_id: tid, cwd: cwd, stop_reason: :error}

      text =
        case Map.get(data, :error) do
          err when is_binary(err) and err != "" -> "the turn failed: #{err}"
          _ -> "the turn ended: error"
        end

      Notify.notify(:turn_end, input, text, Notify.env_for(state.core))
      {:noreply, state}
    end

    def handle_info(:rewatch_feed, %{feed_ref: nil} = state) do
      {:noreply, watch_feed(%{state | feed_timer: nil})}
    end

    def handle_info(:rewatch_feed, state), do: {:noreply, state}

    def handle_info({:DOWN, ref, :process, _pid, _reason}, %{feed_ref: ref} = state) do
      {:noreply, watch_feed(%{state | feed_ref: nil, dropped: nil})}
    end

    def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
      {sid, monitors} = Map.pop(state.monitors, ref)

      sessions =
        case Map.get(state.sessions, sid) do
          %{pid: ^pid} -> Map.delete(state.sessions, sid)
          _ -> state.sessions
        end

      {:noreply, %{state | sessions: sessions, monitors: monitors}}
    end

    # Registry.register links this process to the partition worker; re-watch if that partition died.
    def handle_info({:EXIT, _pid, _reason}, state) do
      if state.feed_ref != nil and not watching_feed?(state.core) do
        {:noreply, watch_feed(state)}
      else
        {:noreply, state}
      end
    end

    def handle_info(_other, state), do: {:noreply, state}

    defp watch_feed(state) do
      if state.feed_timer, do: Process.cancel_timer(state.feed_timer)
      if state.feed_ref, do: Process.demonitor(state.feed_ref, [:flush])

      case Process.whereis(Helyx.Core.feed_registry(state.core)) do
        pid when is_pid(pid) ->
          ref = Process.monitor(pid)

          case register_feed(state.core) do
            {:ok, dropped} ->
              %{state | dropped: dropped, last_dropped: 0, feed_ref: ref, feed_timer: nil}

            :error ->
              Process.demonitor(ref, [:flush])
              schedule_rewatch(state)
          end

        nil ->
          schedule_rewatch(state)
      end
    end

    defp register_feed(core) do
      with {:ok, dropped} <- Helyx.Sessions.watch(core, [:turn_end]),
           :ok <- Helyx.Sessions.sync(core),
           true <- watching_feed?(core) do
        {:ok, dropped}
      else
        _ -> :error
      end
    rescue
      ArgumentError -> :error
    end

    defp watching_feed?(core) do
      keys = Registry.keys(Helyx.Core.feed_registry(core), self())
      Enum.all?(@feed_keys, &(&1 in keys))
    rescue
      ArgumentError -> false
    end

    defp schedule_rewatch(state) do
      timer = Process.send_after(self(), :rewatch_feed, @rewatch_ms)
      %{state | dropped: nil, last_dropped: 0, feed_ref: nil, feed_timer: timer}
    end

    defp track_session(state, pid, %Helyx.Sessions.Live{id: sid, cwd: cwd}) do
      case Map.get(state.sessions, sid) do
        %{pid: ^pid} = existing ->
          %{state | sessions: Map.put(state.sessions, sid, %{existing | cwd: cwd})}

        %{ref: old_ref} ->
          Process.demonitor(old_ref, [:flush])
          ref = Process.monitor(pid)
          monitors = state.monitors |> Map.delete(old_ref) |> Map.put(ref, sid)
          sessions = Map.put(state.sessions, sid, %{cwd: cwd, pid: pid, ref: ref})
          %{state | sessions: sessions, monitors: monitors}

        nil ->
          ref = Process.monitor(pid)
          monitors = Map.put(state.monitors, ref, sid)
          sessions = Map.put(state.sessions, sid, %{cwd: cwd, pid: pid, ref: ref})
          %{state | sessions: sessions, monitors: monitors}
      end
    end

    defp maybe_resync(%{dropped: nil} = state), do: state

    defp maybe_resync(state) do
      count = Helyx.Sessions.dropped(state.dropped)

      if count > state.last_dropped do
        state = %{state | last_dropped: count}

        if sync_feed(state.core) == :ok, do: state, else: watch_feed(state)
      else
        state
      end
    end

    defp sync_feed(core) do
      if watching_feed?(core) and Helyx.Sessions.sync(core) == :ok, do: :ok, else: :error
    rescue
      ArgumentError -> :error
    end
  end
end
