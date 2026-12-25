defmodule Helyx.Hub do
  @moduledoc """
  Session metadata, projects, live sidebar feed, paired peers, and automations
  (schedules and webhooks) beside a Core and its transport. A bundled module,
  not a plugin: a product starts it in its own tree, and Core never names it.

  Options of `start_link/1`: `:core` (required, the name of a running Core
  started with `:sessions_dir`), `:server_token` (a 0-arity closure returning
  the server token text), `:store` (default SQLite), and `:name`. Hub shares
  `<sessions_dir>/helyx.db` with Core and joins its `records` metadata directly
  against Core's `sessions` table. Invalid options or a `:core` that names no
  running Core with `:sessions_dir` return `{:error, {:invalid_option, key}}`;
  a group- or world-writable data folder returns `{:error, :unsafe_folder}`.
  """

  import Bitwise

  @call_ms 5_000
  # Grace window past the commit deadline so replies from late commits arrive within @call_ms.
  @commit_margin_ms 1_000
  @admission 1_024
  @max_peers 64
  @shutdown_ms 5_000

  @typedoc "A Hub: its pid or its registered name."
  @type hub :: GenServer.server()

  @doc false
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      shutdown: @shutdown_ms
    }
  end

  @doc "Starts a Hub. See the moduledoc for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    with {:ok, config} <- options(opts) do
      gen_opts = if opts[:name], do: [name: opts[:name]], else: []
      GenServer.start_link(Helyx.Hub.Server, config, gen_opts)
    end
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
    do: call(hub, {:put_peer, peer, max})

  @doc "The peer of a kind and a name, or `{:error, :not_found}`."
  @spec peer(hub(), String.t(), String.t()) ::
          {:ok, peer()} | {:error, :not_found | :busy | :timeout | :failed}
  def peer(hub, kind, name) when is_binary(kind) and is_binary(name),
    do: call(hub, {:peer, kind, name})

  @doc false
  # Deletes the row only; use `Helyx.Transport.WebSocket.Pairing.revoke/3` to also close active connections.
  @spec revoke_peer(hub(), String.t(), String.t()) ::
          :ok | {:error, :not_found | :busy | :timeout | :failed}
  def revoke_peer(hub, kind, name) when is_binary(kind) and is_binary(name),
    do: call(hub, {:revoke_peer, kind, name})

  @doc "Every peer, by kind and name."
  @spec peers(hub()) :: {:ok, [peer()]} | {:error, :busy | :timeout | :failed}
  def peers(hub), do: call(hub, :peers)

  @doc "Checks whether a persisted session record exists for `session_id`."
  @spec exists?(hub(), String.t()) ::
          {:ok, boolean()} | {:error, :busy | :timeout | :failed}
  def exists?(hub, session_id) when is_binary(session_id) do
    call(hub, {:session_exists, session_id})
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
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Access.Schedules.schedule(arg, params)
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
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.subscribe(arg, params)
  end

  @doc "Event subscriptions, of one session or all."
  @spec subscriptions(hub(), String.t() | nil) ::
          {:ok, [map()]} | {:error, :session_not_found | :busy | :timeout | :failed}
  def subscriptions(hub, session_id \\ nil)
      when is_binary(session_id) or is_nil(session_id) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.subscriptions(arg, session_id)
  end

  @doc "Deletes an event subscription."
  @spec unsubscribe(hub(), String.t()) ::
          :ok | {:error, :unknown_subscription | :busy | :timeout | :failed}
  def unsubscribe(hub, id) when is_binary(id) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.unsubscribe(arg, id)
  end

  @doc "Schedules, all when `session_id` is nil or only those of that session."
  @spec schedules(hub(), String.t() | nil) ::
          {:ok, [map()]} | {:error, :session_not_found | :busy | :timeout | :failed}
  def schedules(hub, session_id \\ nil)
      when is_nil(session_id) or is_binary(session_id) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.schedules(arg, session_id)
  end

  @doc "Deletes a schedule."
  @spec delete_schedule(hub(), String.t()) ::
          :ok | {:error, :unknown_schedule | :busy | :timeout | :failed}
  def delete_schedule(hub, schedule_id) when is_binary(schedule_id) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.delete_schedule(arg, schedule_id)
  end

  @doc """
  Starts a session through Core and links `:thread_of` on its Hub record when given.
  `:cwd` is optional (string or `nil`; any other value gives `{:error, :invalid_cwd}`).
  """
  @spec start_session(hub(), keyword()) :: {:ok, Helyx.Session.t()} | {:error, atom() | term()}
  def start_session(hub, opts) when is_list(opts) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.start_session(arg, opts)
  end

  @doc "Resumes `session_id` through Core."
  @spec resume(hub(), String.t(), keyword()) :: {:ok, Helyx.Session.t()} | {:error, term()}
  def resume(hub, session_id, opts \\ []) when is_binary(session_id) and is_list(opts) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.resume(arg, session_id, opts)
  end

  defp api_arg(hub) do
    case call(hub, :authority) do
      {:ok, config} -> {:ok, Map.put(config, :hub, hub)}
      error -> error
    end
  catch
    :exit, _reason -> {:error, :timeout}
  end

  @doc """
  Returns the `:authority` option value for `Helyx.Transport.WebSocket`. Calls
  the Hub, so the transport must start after it; give the Hub a registered
  name so the authority survives restarts.
  """
  @spec authority(hub()) :: {module(), map()}
  def authority(hub) do
    {:ok, config} = call(hub, :authority)
    {Helyx.Hub.Access, Map.put(config, :hub, hub)}
  end

  @doc "The longest wait of one Hub call, in milliseconds."
  @spec call_ms() :: pos_integer()
  def call_ms, do: @call_ms

  # Uses mailbox length for admission; `until` caps commit deadline to the caller's.
  @doc false
  @spec call(hub(), term(), integer() | :infinity) :: term()
  def call(hub, request, until \\ :infinity) do
    pid = GenServer.whereis(hub) || exit({:noproc, {__MODULE__, :call, [hub, request]}})
    now = System.monotonic_time(:millisecond)
    deadline = min(now + @call_ms - @commit_margin_ms, until)

    case Process.info(pid, :message_queue_len) do
      _ when deadline <= now ->
        {:error, :timeout}

      {:message_queue_len, n} when n >= @admission ->
        {:error, :busy}

      _ ->
        GenServer.call(pid, {:hub, deadline, request}, deadline - now + @commit_margin_ms)
    end
  end

  defp options(opts) do
    with :ok <- reject_option(opts, :path),
         {:ok, core} <- required(opts, :core, &is_atom/1),
         {:ok, sessions_dir} <- sessions_dir(core),
         {:ok, _} <- optional(opts, :name, nil, &name_option?/1),
         {:ok, server_token} <- optional(opts, :server_token, nil, &is_function(&1, 0)),
         {:ok, store} <- optional(opts, :store, Helyx.Hub.Store.SQLite, &store?/1),
         {:ok, path} <- safe_folder(Helyx.Store.db_path(sessions_dir)) do
      {:ok,
       %{
         core: core,
         sessions_dir: sessions_dir,
         server_token: server_token,
         store: store,
         path: path
       }}
    end
  end

  # Admission check reads a local pid's mailbox; reject global names.
  defp name_option?({:global, _}), do: false
  defp name_option?({:via, :global, _}), do: false

  defp name_option?({:via, mod, _}),
    do: loaded?(mod) and function_exported?(mod, :register_name, 2)

  defp name_option?(name), do: is_atom(name)

  defp store?(mod) do
    loaded?(mod) and
      function_exported?(mod, :open, 1) and
      function_exported?(mod, :close, 1) and
      function_exported?(mod, :peers, 1)
  end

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
