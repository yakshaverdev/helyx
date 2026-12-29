defmodule Helyx.Hub do
  @moduledoc """
  Session metadata, projects, live sidebar feed, paired peers, and automations
  (schedules and webhooks) beside a Core and its transport. A bundled module,
  not a plugin: a product starts it in its own tree, and Core never names it.

  Options of `start_link/1`: `:core` (required, the name of a running Core
  started with `:sessions_dir`), `:server_token` (a 0-arity closure returning
  the server token text), and `:name`. Hub supervises `Helyx.Hub.RecordFeed`
  and `Helyx.Hub.Wake`, shares Core's single `Helyx.Store` writer over
  `<sessions_dir>/helyx.db` via `Helyx.DB`, and runs pure reads, simple writes,
  and webhook verification directly in caller processes. Pass
  `Helyx.Hub.authority(hub)` to `Helyx.Transport.WebSocket` and
  `coordinator_hubs: %{core => hub}` in Core's `plugin_config` for schedule and
  coordinator tools. Invalid options or a
  `:core` that names no running Core with `:sessions_dir` return
  `{:error, {:invalid_option, key}}`; a group- or world-writable data folder
  returns `{:error, :unsafe_folder}`.
  """

  use Supervisor

  import Bitwise

  alias Helyx.Hub.{Access, Api, RecordFeed, Wake}
  alias Helyx.Hub.Store.SQLite

  @call_ms 5_000
  # Grace window past the commit deadline so replies from late commits arrive within @call_ms.
  @commit_margin_ms 1_000
  @max_peers 64

  @typedoc "A Hub: its supervisor pid or its registered name."
  @type hub :: Supervisor.supervisor()

  @doc false
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc "Starts a Hub supervisor. See the moduledoc for the options."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    with {:ok, config} <- options(opts),
         :ok <- SQLite.init(config.db) do
      sup_opts = if opts[:name], do: [name: opts[:name]], else: []
      Supervisor.start_link(__MODULE__, config, sup_opts)
    end
  end

  @impl true
  def init(config) do
    Process.set_label({__MODULE__, config.core})

    config =
      Map.merge(config, %{
        hub: self(),
        feed_dirty: :atomics.new(1, signed: false)
      })

    Process.put(:helyx_hub_config, config)

    children = [
      {RecordFeed, config},
      {Wake, config}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc "The most peers that a Hub stores."
  @spec max_peers() :: pos_integer()
  def max_peers, do: @max_peers

  @typedoc "A paired peer of the public listener."
  @type peer :: %{
          name: String.t(),
          kind: String.t(),
          public_key: binary(),
          created_at: integer()
        }

  @doc """
  Stores a peer, or replaces the key of the row of its kind and name. At the
  cap of `max_peers/0`, a new name answers `{:error, :too_many_peers}`.
  """
  @spec put_peer(hub(), peer(), pos_integer()) ::
          :ok | {:error, :too_many_peers | :busy | :timeout | :failed}
  def put_peer(hub, peer, max) when is_map(peer) and is_integer(max),
    do: SQLite.put_peer(config!(hub).db, peer, max, deadline())

  @doc "The peer of a kind and a name, or `{:error, :not_found}`."
  @spec peer(hub(), String.t(), String.t()) ::
          {:ok, peer()} | {:error, :not_found | :busy | :timeout | :failed}
  def peer(hub, kind, name) when is_binary(kind) and is_binary(name),
    do: SQLite.peer(config!(hub).db, kind, name)

  @doc false
  # Deletes the row only; use `Helyx.Transport.WebSocket.Pairing.revoke/3` to also close active connections.
  @spec revoke_peer(hub(), String.t(), String.t()) ::
          :ok | {:error, :not_found | :busy | :timeout | :failed}
  def revoke_peer(hub, kind, name) when is_binary(kind) and is_binary(name),
    do: SQLite.delete_peer(config!(hub).db, kind, name, deadline())

  @doc "Every peer, by kind and name."
  @spec peers(hub()) :: {:ok, [peer()]} | {:error, :busy | :timeout | :failed}
  def peers(hub), do: SQLite.peers(config!(hub).db)

  @doc "Checks whether a persisted session record exists for `session_id`."
  @spec exists?(hub(), String.t()) ::
          {:ok, boolean()} | {:error, :busy | :timeout | :failed}
  def exists?(hub, session_id) when is_binary(session_id) do
    SQLite.exists?(config!(hub).db, session_id)
  catch
    :exit, _reason -> {:error, :timeout}
  end

  @doc """
  Saves a prompt that Hub sends to a session at a scheduled time, using the wire
  params map of `hub.schedules.create`.
  """
  @spec schedule(hub(), map()) ::
          {:ok, map()}
          | {:error,
             :bad_params
             | :text_too_large
             | :session_not_found
             | :too_many_schedules
             | :busy
             | :timeout
             | :failed}
  def schedule(hub, params) when is_map(params) do
    with {:ok, config} <- fetch_config(hub), do: Access.Schedules.schedule(config, params)
  end

  @doc "Creates an event subscription; the reply holds its secret once."
  @spec subscribe(hub(), map()) ::
          {:ok, map()}
          | {:error,
             :bad_params
             | :text_too_large
             | :session_not_found
             | :too_many_event_subscriptions
             | :busy
             | :timeout
             | :failed}
  def subscribe(hub, params) when is_map(params) do
    with {:ok, config} <- fetch_config(hub), do: Api.subscribe(config, params)
  end

  @doc "Event subscriptions, of one session or all."
  @spec subscriptions(hub(), String.t() | nil) ::
          {:ok, [map()]} | {:error, :session_not_found | :busy | :timeout | :failed}
  def subscriptions(hub, session_id \\ nil)
      when is_binary(session_id) or is_nil(session_id) do
    with {:ok, config} <- fetch_config(hub), do: Api.subscriptions(config, session_id)
  end

  @doc "Deletes an event subscription."
  @spec unsubscribe(hub(), String.t()) ::
          :ok | {:error, :unknown_subscription | :busy | :timeout | :failed}
  def unsubscribe(hub, id) when is_binary(id) do
    with {:ok, config} <- fetch_config(hub), do: Api.unsubscribe(config, id)
  end

  @doc "Schedules, all when `session_id` is nil or only those of that session."
  @spec schedules(hub(), String.t() | nil) ::
          {:ok, [map()]} | {:error, :session_not_found | :busy | :timeout | :failed}
  def schedules(hub, session_id \\ nil)
      when is_nil(session_id) or is_binary(session_id) do
    with {:ok, config} <- fetch_config(hub), do: Api.schedules(config, session_id)
  end

  @doc "Deletes a schedule."
  @spec delete_schedule(hub(), String.t()) ::
          :ok | {:error, :unknown_schedule | :busy | :timeout | :failed}
  def delete_schedule(hub, schedule_id) when is_binary(schedule_id) do
    with {:ok, config} <- fetch_config(hub), do: Api.delete_schedule(config, schedule_id)
  end

  @doc """
  Starts a session through Core and links `:thread_of` on its Hub record when given.
  `:cwd` is optional (string or `nil`; any other value gives `{:error, :invalid_cwd}`).
  """
  @spec start_session(hub(), keyword()) :: {:ok, Helyx.Session.t()} | {:error, atom() | term()}
  def start_session(hub, opts) when is_list(opts) do
    with {:ok, config} <- fetch_config(hub), do: Api.start_session(config, opts)
  end

  @doc "Resumes `session_id` through Core."
  @spec resume(hub(), String.t(), keyword()) :: {:ok, Helyx.Session.t()} | {:error, term()}
  def resume(hub, session_id, opts \\ []) when is_binary(session_id) and is_list(opts) do
    with {:ok, config} <- fetch_config(hub), do: Api.resume(config, session_id, opts)
  end

  @doc """
  Returns the `:authority` option value for `Helyx.Transport.WebSocket`. Calls
  the Hub, so the transport must start after it; give the Hub a registered
  name so the authority survives restarts.
  """
  @spec authority(hub()) :: {module(), map()}
  def authority(hub) do
    config = config!(hub)

    {Access,
     %{
       hub: hub,
       core: config.core,
       dir: config.sessions_dir,
       server_token: config.server_token
     }}
  end

  @doc "The longest wait of one Hub call, in milliseconds."
  @spec call_ms() :: pos_integer()
  def call_ms, do: @call_ms

  @doc false
  def deadline(until \\ :infinity) do
    min(System.monotonic_time(:millisecond) + @call_ms - @commit_margin_ms, until)
  end

  @doc false
  def call_timeout(deadline) do
    max(deadline - System.monotonic_time(:millisecond) + @commit_margin_ms, @commit_margin_ms)
  end

  @doc false
  def config!(hub) do
    with pid when is_pid(pid) and node(pid) == node() <- GenServer.whereis(hub),
         {{:dictionary, :helyx_hub_config}, config} <-
           :erlang.process_info(pid, {:dictionary, :helyx_hub_config}) do
      config
    else
      _ -> exit({:noproc, {__MODULE__, :config!, [hub]}})
    end
  end

  @doc false
  def record_feed(hub), do: child_pid!(hub, RecordFeed)

  @doc false
  def wake(hub), do: child_pid!(hub, Wake)

  defp child_pid!(hub, id) do
    Enum.find_value(Supervisor.which_children(hub), fn
      {^id, pid, _type, _mods} when is_pid(pid) -> pid
      _ -> nil
    end) || exit({:noproc, {__MODULE__, :child_pid!, [hub, id]}})
  end

  defp fetch_config(hub) do
    {:ok, config!(hub)}
  catch
    :exit, _reason -> {:error, :timeout}
  end

  defp options(opts) do
    with :ok <- reject_option(opts, :path),
         :ok <- reject_option(opts, :store),
         {:ok, core} <- required(opts, :core, &is_atom/1),
         {:ok, sessions_dir} <- sessions_dir(core),
         {:ok, _} <- optional(opts, :name, nil, &name_option?/1),
         {:ok, server_token} <- optional(opts, :server_token, nil, &is_function(&1, 0)),
         {:ok, _path} <- safe_folder(Helyx.Store.db_path(sessions_dir)) do
      {:ok,
       %{
         core: core,
         sessions_dir: sessions_dir,
         server_token: server_token,
         db: Helyx.Core.store(core)
       }}
    end
  end

  defp name_option?({:global, _}), do: false
  defp name_option?({:via, :global, _}), do: false

  defp name_option?({:via, mod, _}),
    do: loaded?(mod) and function_exported?(mod, :register_name, 2)

  defp name_option?(name), do: is_atom(name)

  defp loaded?(mod), do: is_atom(mod) and Code.ensure_loaded?(mod)

  defp reject_option(opts, key) do
    if Keyword.has_key?(opts, key), do: {:error, {:invalid_option, key}}, else: :ok
  end

  defp required(opts, key, valid?) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> checked(key, value, valid?)
      :error -> {:error, {:invalid_option, key}}
    end
  end

  defp optional(opts, key, default, valid?) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> checked(key, value, valid?)
      :error -> {:ok, default}
    end
  end

  defp checked(key, value, valid?) do
    if valid?.(value), do: {:ok, value}, else: {:error, {:invalid_option, key}}
  end

  defp sessions_dir(core) do
    case Helyx.Core.config(core, :sessions_dir) do
      dir when is_binary(dir) and dir != "" -> {:ok, dir}
      _nil_or_empty -> {:error, {:invalid_option, :core}}
    end
  rescue
    ArgumentError -> {:error, {:invalid_option, :core}}
  end

  # Reject group/world-writable directories that could allow swapping the DB file.
  defp safe_folder(path) do
    case File.stat(Path.dirname(path)) do
      {:ok, %File.Stat{type: :directory, mode: mode}} when (mode &&& 0o022) == 0 -> {:ok, path}
      {:ok, _} -> {:error, :unsafe_folder}
      {:error, _} -> {:error, {:invalid_option, :path}}
    end
  end
end
