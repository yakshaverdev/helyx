defmodule Helyx.Push do
  @endpoint "https://exp.host/--/api/v2/push/send"
  @file_name "push_devices.json"
  @timeout_ms 5_000
  @max_tasks 8
  @max_title_bytes 120
  @max_body_bytes 512
  @platforms ["ios", "android", "web"]
  @kinds [:ask, :turn_end]

  @moduledoc """
  The push alerts of paired phones: a GenServer that keeps the push tokens
  of the devices that registered, and sends each device an alert when a
  session needs the user (an open ask, or a turn that ended).

  A token is an Expo push token (`ExponentPushToken[...]` or
  `ExpoPushToken[...]`), sent through the Expo Push API at `:endpoint`. With
  `webhooks: true`, a token can also be an `https` URL: the alert then goes
  as one JSON message to that URL.

  The devices persist as JSON in `#{@file_name}` of `:dir`, with mode
  `0600`; at most `:max_tokens` devices (default 64) register, one token for
  each `device_id`. `list/1` and `inspect/1` show only a masked token.

  `notify/2` keeps a cooldown of `:cooldown_ms` (default 3000) for each
  session and kind, so a burst sends one alert. The HTTP posts run in Tasks
  of a bounded `Task.Supervisor`, with a #{@timeout_ms} ms timeout and no
  retry, so a slow network holds no session. When Expo answers
  `DeviceNotRegistered` for a token, the device is removed.

  The alert is `%{to, title, body, sound: "default", categoryId, data}`,
  with `categoryId` `"ask"` or `"turn"` and `data` holding `session_id`,
  `kind`, and `url`, the deep link `helyx://thread/<session_id>` of the
  mobile client.
  """

  use GenServer

  require Logger

  defmodule Device do
    @moduledoc false
    @derive {Inspect, except: [:token]}
    @enforce_keys [:device_id, :token, :platform, :registered_at]
    defstruct [:device_id, :token, :platform, :registered_at]

    @type t :: %__MODULE__{
            device_id: String.t(),
            token: String.t(),
            platform: String.t() | nil,
            registered_at: String.t()
          }
  end

  @type kind :: :ask | :turn_end
  @type alert :: %{
          required(:title) => String.t(),
          required(:body) => String.t(),
          required(:session_id) => String.t(),
          required(:kind) => kind(),
          optional(:data) => map()
        }
  @type summary :: %{
          device_id: String.t(),
          platform: String.t() | nil,
          token: String.t(),
          registered_at: String.t()
        }

  @doc """
  Starts the server. Options: `:dir` (required), `:endpoint`,
  `:req_options` (more `Req` options, a test seam), `:cooldown_ms`,
  `:max_tokens`, `:webhooks`, and `:name`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc """
  Registers the token of a device, in place of its old one. The option
  `:platform` is `"ios"`, `"android"`, or `"web"`.
  """
  @spec register(GenServer.server(), String.t(), String.t(), keyword()) ::
          :ok | {:error, :device_id | :token | :platform | :full | File.posix()}
  def register(server, device_id, token, opts \\ []) do
    GenServer.call(server, {:register, device_id, token, Keyword.get(opts, :platform)})
  end

  @doc "Removes a device. A device that is not registered is `:ok` too."
  @spec unregister(GenServer.server(), String.t()) :: :ok | {:error, File.posix()}
  def unregister(server, device_id), do: GenServer.call(server, {:unregister, device_id})

  @doc "The registered devices, each with a masked token."
  @spec list(GenServer.server()) :: [summary()]
  def list(server), do: GenServer.call(server, :list)

  @doc """
  Sends an alert to each device, unless the same session and kind sent one
  less than `:cooldown_ms` ago. It returns when the send has started.
  """
  @spec notify(GenServer.server(), alert()) ::
          {:ok, non_neg_integer()} | {:skip, :cooldown | :no_devices | :busy}
  def notify(server, %{title: title, body: body, session_id: session_id, kind: kind} = alert)
      when is_binary(title) and is_binary(body) and is_binary(session_id) and kind in @kinds do
    GenServer.call(server, {:notify, alert})
  end

  @doc "The deep link of a session in the mobile client."
  @spec thread_url(String.t()) :: String.t()
  def thread_url(session_id),
    do: "helyx://thread/" <> URI.encode(session_id, &URI.char_unreserved?/1)

  @doc "A token with all but its first characters hidden."
  @spec mask(String.t()) :: String.t()
  def mask(token) do
    case Regex.run(~r/^(Expo(?:nent)?PushToken\[)(.*)\]$/, token) do
      [_, prefix, inner] -> prefix <> String.slice(inner, 0, 4) <> "…]"
      nil -> mask_url(URI.parse(token))
    end
  end

  defp mask_url(%URI{scheme: "https", host: host}) when is_binary(host), do: "https://#{host}/…"
  defp mask_url(_uri), do: "…"

  # Server

  @impl true
  def init(opts) do
    dir = Keyword.fetch!(opts, :dir)
    {:ok, tasks} = Task.Supervisor.start_link()

    state = %{
      path: Path.join(dir, @file_name),
      endpoint: Keyword.get(opts, :endpoint, @endpoint),
      req_options: Keyword.get(opts, :req_options, []),
      cooldown_ms: Keyword.get(opts, :cooldown_ms, 3_000),
      max_tokens: Keyword.get(opts, :max_tokens, 64),
      webhooks: Keyword.get(opts, :webhooks, false),
      tasks: tasks,
      sends: %{},
      sent: %{},
      devices: %{}
    }

    {:ok, %{state | devices: load(state.path, state.webhooks)}}
  end

  @impl true
  def handle_call({:register, device_id, token, platform}, _from, state) do
    with :ok <- check(:device_id, device_id?(device_id)),
         :ok <- check(:token, token_kind(token, state.webhooks) != nil),
         :ok <- check(:platform, platform == nil or platform in @platforms),
         :ok <-
           check(
             :full,
             Map.has_key?(state.devices, device_id) or map_size(state.devices) < state.max_tokens
           ) do
      device = %Device{
        device_id: device_id,
        token: token,
        platform: platform,
        registered_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      }

      save_reply(state, Map.put(state.devices, device_id, device))
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:unregister, device_id}, _from, state) do
    if Map.has_key?(state.devices, device_id),
      do: save_reply(state, Map.delete(state.devices, device_id)),
      else: {:reply, :ok, state}
  end

  def handle_call(:list, _from, state) do
    summaries =
      state.devices
      |> Map.values()
      |> Enum.sort_by(& &1.device_id)
      |> Enum.map(
        &%{
          device_id: &1.device_id,
          platform: &1.platform,
          token: mask(&1.token),
          registered_at: &1.registered_at
        }
      )

    {:reply, summaries, state}
  end

  def handle_call({:notify, alert}, _from, state) do
    now = System.monotonic_time(:millisecond)
    key = {alert.session_id, alert.kind}
    sent = Map.reject(state.sent, fn {_key, at} -> now - at >= state.cooldown_ms end)
    state = %{state | sent: sent}

    cond do
      Map.has_key?(sent, key) -> {:reply, {:skip, :cooldown}, state}
      state.devices == %{} -> {:reply, {:skip, :no_devices}, state}
      true -> start_send(state, alert, key, now)
    end
  end

  @impl true
  def handle_info({ref, gone}, state) when is_map_key(state.sends, ref) do
    Process.demonitor(ref, [:flush])
    state = %{state | sends: Map.delete(state.sends, ref)}

    case Enum.filter(gone, &Map.has_key?(state.devices, &1)) do
      [] ->
        {:noreply, state}

      ids ->
        Logger.info("removed #{length(ids)} push device(s) that are no longer registered")
        {:noreply, save(state, Map.drop(state.devices, ids))}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.sends, ref) do
    Logger.warning("a push send failed: #{inspect(reason)}")
    {:noreply, %{state | sends: Map.delete(state.sends, ref)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp start_send(state, alert, key, now) do
    devices = Map.values(state.devices)
    config = Map.take(state, [:endpoint, :req_options])

    if map_size(state.sends) >= @max_tasks do
      {:reply, {:skip, :busy}, state}
    else
      task = Task.Supervisor.async_nolink(state.tasks, fn -> deliver(config, devices, alert) end)

      {:reply, {:ok, length(devices)},
       %{state | sent: Map.put(state.sent, key, now), sends: Map.put(state.sends, task.ref, true)}}
    end
  end

  # Delivery, in a Task: it answers the device ids to remove.

  defp deliver(config, devices, alert) do
    {expo, hooks} = Enum.split_with(devices, &(token_kind(&1.token, false) == :expo))
    Enum.each(hooks, &post_webhook(config, &1, alert))
    post_expo(config, expo, alert)
  end

  defp post_expo(_config, [], _alert), do: []

  defp post_expo(config, devices, alert) do
    messages = Enum.map(devices, &message(&1.token, alert))

    case post(config, config.endpoint, messages) do
      {:ok, %Req.Response{status: status, body: %{"data" => tickets}}}
      when status in 200..299 and is_list(tickets) ->
        devices
        |> Enum.zip(tickets)
        |> Enum.filter(fn {_device, ticket} -> unregistered?(ticket) end)
        |> Enum.map(fn {device, _ticket} -> device.device_id end)

      answer ->
        warn("the Expo push API", answer)
        []
    end
  end

  defp post_webhook(config, device, alert) do
    case post(config, device.token, message(nil, alert)) do
      {:ok, %Req.Response{status: status}} when status in 200..299 -> :ok
      answer -> warn("a push webhook at #{mask(device.token)}", answer)
    end
  end

  defp post(config, url, json) do
    [
      url: url,
      json: json,
      headers: [{"accept", "application/json"}],
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms],
      retry: false,
      redirect: false
    ]
    |> Keyword.merge(config.req_options)
    |> Req.post()
  end

  defp warn(what, {:ok, %Req.Response{status: status}}),
    do: Logger.warning("#{what} answered #{status}")

  defp warn(what, {:error, error}),
    do: Logger.warning("#{what} failed: #{Exception.message(error)}")

  defp unregistered?(%{"status" => "error", "details" => %{"error" => "DeviceNotRegistered"}}),
    do: true

  defp unregistered?(_ticket), do: false

  @doc false
  @spec message(String.t() | nil, alert()) :: map()
  def message(to, alert) do
    data =
      Map.merge(Map.get(alert, :data, %{}), %{
        session_id: alert.session_id,
        kind: Atom.to_string(alert.kind),
        url: thread_url(alert.session_id)
      })

    message = %{
      title: Helyx.Text.cap(alert.title, @max_title_bytes, :head),
      body: Helyx.Text.cap(alert.body, @max_body_bytes, :head),
      sound: "default",
      categoryId: if(alert.kind == :ask, do: "ask", else: "turn"),
      data: data
    }

    if to, do: Map.put(message, :to, to), else: message
  end

  # Tokens and persistence.

  defp check(_reason, true), do: :ok
  defp check(reason, false), do: {:error, reason}

  defp device_id?(id), do: is_binary(id) and byte_size(id) in 1..128 and String.printable?(id)

  defp token_kind(token, webhooks) when is_binary(token) and byte_size(token) <= 512 do
    cond do
      Regex.match?(~r/^Expo(nent)?PushToken\[[A-Za-z0-9_\-]{1,256}\]$/, token) -> :expo
      webhooks and https?(token) -> :webhook
      true -> nil
    end
  end

  defp token_kind(_token, _webhooks), do: nil

  defp https?(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, port: port}}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        true

      _ ->
        false
    end
  end

  defp save_reply(state, devices) do
    case write(state.path, devices) do
      :ok -> {:reply, :ok, %{state | devices: devices}}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp save(state, devices) do
    case write(state.path, devices) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("the push devices were not saved: #{inspect(reason)}")
    end

    %{state | devices: devices}
  end

  defp write(path, devices) do
    entries =
      devices
      |> Map.values()
      |> Enum.sort_by(& &1.device_id)
      |> Enum.map(&Map.from_struct/1)

    tmp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, JSON.encode!(%{version: 1, devices: entries})) do
      File.rename(tmp, path)
    end
  end

  defp load(path, webhooks) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"devices" => entries}} when is_list(entries) <- JSON.decode(text) do
      entries
      |> Enum.map(&device(&1, webhooks))
      |> Enum.reject(&is_nil/1)
      |> Map.new(&{&1.device_id, &1})
    else
      {:error, :enoent} ->
        %{}

      _other ->
        Logger.warning("the push devices file #{path} is invalid; it starts empty")
        %{}
    end
  end

  defp device(
         %{"device_id" => id, "token" => token, "platform" => platform, "registered_at" => at},
         webhooks
       )
       when is_binary(at) do
    if device_id?(id) and token_kind(token, webhooks) != nil and
         (platform == nil or platform in @platforms),
       do: %Device{device_id: id, token: token, platform: platform, registered_at: at}
  end

  defp device(_entry, _webhooks), do: nil
end
