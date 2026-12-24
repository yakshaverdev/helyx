defmodule Helyx.Hub do
  @moduledoc """
  Users, credentials, and session records beside a Core and its transport.
  A bundled module, not a plugin: a product starts it in its own tree, and
  Core never names it.

  Options of `start_link/1`: `:core` (required, the name of the Core),
  `:default_owner` (required, a user name; made at start when missing),
  `:server_token` (a 0-arity closure returning the server token text),
  `:path` (store file, default `<sessions_dir>/helyx.db`, or in-memory when Core
  has no data folder), `:store` (default SQLite), `:max_live_sessions` (1 to
  64, default 64), and `:name`. Invalid options, a `:core` that names no
  running Core, or an invalid `:path` return `{:error, {:invalid_option, key}}`;
  a group- or world-writable parent folder returns `{:error, :unsafe_folder}`.
  Every user and token call returns `{:error, :busy}` immediately when the Hub
  mailbox is full, and a timed-out caller causes no late state change.
  """

  import Bitwise

  @call_ms 5_000
  # Grace window past the commit deadline so replies from late commits arrive within @call_ms.
  @commit_margin_ms 1_000
  @admission 1_024
  @max_name_bytes 64
  @max_live 64
  @max_peers 64
  @shutdown_ms 5_000

  @typedoc "A Hub: its pid or its registered name."
  @type hub :: GenServer.server()

  @typedoc "A user as the API shows it."
  @type user :: %{id: String.t(), name: String.t()}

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

  @doc """
  Makes a user. `name` is 1 to 64 bytes of UTF-8 with no control
  character, unique in the Hub; a Hub holds at most 64 users.
  """
  @spec add_user(hub(), String.t()) ::
          {:ok, user()} | {:error, :invalid_name | :too_many_users | :busy | :timeout | :failed}
  def add_user(hub, name) do
    if name?(name), do: call(hub, {:add_user, name}), else: {:error, :invalid_name}
  end

  @doc "Removes a user with its tokens and records. The default owner stays."
  @spec remove_user(hub(), String.t()) ::
          :ok | {:error, :unknown_user | :default_owner | :busy | :timeout | :failed}
  def remove_user(hub, user_id) when is_binary(user_id) do
    case call(hub, {:remove_user, user_id}) do
      {:ok, ref} -> await_revoke(ref)
      other -> other
    end
  end

  @doc "Every user of the Hub, by name."
  @spec users(hub()) :: {:ok, [user()]} | {:error, :busy | :failed}
  def users(hub), do: call(hub, :users)

  @doc """
  Makes a token for a user and returns its text, `<token id>.<secret>`. This
  is the only return of the text: the store keeps `SHA-256(text)`. A user
  holds at most 16 tokens; `name` is 1 to 64 bytes of UTF-8 with no control
  character.
  """
  @spec create_token(hub(), String.t(), String.t()) ::
          {:ok, String.t()}
          | {:error,
             :invalid_name | :unknown_user | :too_many_tokens | :busy | :timeout | :failed}
  def create_token(hub, user_id, name) when is_binary(user_id) do
    if name?(name),
      do: call(hub, {:create_token, user_id, name}),
      else: {:error, :invalid_name}
  end

  @doc "Revokes a token of any user."
  @spec revoke_token(hub(), String.t()) ::
          :ok | {:error, :unknown_token | :busy | :timeout | :failed}
  def revoke_token(hub, token_id) when is_binary(token_id) do
    case call(hub, {:revoke_token, token_id}) do
      {:ok, ref} -> await_revoke(ref)
      other -> other
    end
  end

  @doc false
  @spec await_revoke(reference() | nil) :: :ok | {:error, :timeout}
  def await_revoke(nil), do: :ok

  def await_revoke(ref) when is_reference(ref) do
    receive do
      {^ref, result} -> result
    after
      @call_ms -> {:error, :timeout}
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

  @doc """
  Saves a prompt that Hub sends to a session of `user_id` at a scheduled time,
  using the wire params map of `hub.schedules.create`.
  """
  @spec schedule(hub(), String.t(), map(), keyword()) ::
          {:ok, map()}
          | {:error,
             :bad_params
             | :text_too_large
             | :session_not_found
             | :forbidden
             | :too_many_schedules
             | :unknown_user
             | :busy
             | :timeout
             | :failed}
  def schedule(hub, user_id, params, opts \\ [])
      when is_binary(user_id) and is_map(params) and is_list(opts) do
    with {:ok, config} <- call(hub, :authority),
         do:
           Helyx.Hub.Access.Schedules.schedule(
             Map.put(config, :hub, hub),
             user_id,
             params,
             Keyword.get(opts, :token)
           )
  end

  @doc "Creates an event subscription; the reply holds its secret once."
  @spec subscribe(hub(), String.t(), map()) ::
          {:ok, map()}
          | {:error,
             :bad_params
             | :text_too_large
             | :session_not_found
             | :forbidden
             | :too_many_event_subscriptions
             | :unknown_user
             | :busy
             | :timeout
             | :failed}
  def subscribe(hub, user_id, params) when is_binary(user_id) and is_map(params) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.subscribe(arg, user_id, params)
  end

  @doc "The event subscriptions of a user, of one session or all."
  @spec subscriptions(hub(), String.t(), String.t() | nil) ::
          {:ok, [map()]}
          | {:error, :session_not_found | :unknown_user | :busy | :timeout | :failed}
  def subscriptions(hub, user_id, session_id)
      when is_binary(user_id) and (is_binary(session_id) or is_nil(session_id)) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.subscriptions(arg, user_id, session_id)
  end

  @doc "Deletes an event subscription of a user."
  @spec unsubscribe(hub(), String.t(), String.t()) ::
          :ok | {:error, :unknown_subscription | :unknown_user | :busy | :timeout | :failed}
  def unsubscribe(hub, user_id, id) when is_binary(user_id) and is_binary(id) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.unsubscribe(arg, user_id, id)
  end

  @doc """
  The schedules of `user_id`, all of them when `session_id` is nil or only
  those of that session. A session the user may not read returns
  `:session_not_found`, as for a missing one.
  """
  @spec schedules(hub(), String.t(), String.t() | nil) ::
          {:ok, [map()]}
          | {:error, :session_not_found | :unknown_user | :busy | :timeout | :failed}
  def schedules(hub, user_id, session_id)
      when is_binary(user_id) and (is_nil(session_id) or is_binary(session_id)) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.schedules(arg, user_id, session_id)
  end

  @doc """
  Deletes a schedule of `user_id`. A schedule of another user returns
  `:unknown_schedule`, as for a missing one.
  """
  @spec delete_schedule(hub(), String.t(), String.t()) ::
          :ok | {:error, :unknown_schedule | :unknown_user | :busy | :timeout | :failed}
  def delete_schedule(hub, user_id, schedule_id)
      when is_binary(user_id) and is_binary(schedule_id) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.delete_schedule(arg, user_id, schedule_id)
  end

  @doc """
  Starts a session for `user_id` enforcing user caps (`too_many_sessions`,
  `too_many_records`) and recording ownership. `:cwd` is optional (string or
  `nil`; any other value gives `{:error, :invalid_cwd}`); `:thread_of` links
  the record as a
  thread of the calling session. Core errors pass through; if recording fails,
  the session is stopped. Returns `{:error, :unknown_user}` if the user no
  longer exists, and `{:error, :timeout}` on a Hub call exit.
  """
  @spec start_session(hub(), String.t(), keyword()) ::
          {:ok, Helyx.Session.t()} | {:error, atom() | term()}
  def start_session(hub, user_id, opts) when is_binary(user_id) and is_list(opts) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.start_session(arg, user_id, opts)
  end

  @doc """
  Resumes `session_id` for `user_id`, enforcing the live-session cap and
  binding the acting user for coordinator tools. Returns
  `{:error, :too_many_sessions}` at cap, `{:error, :session_not_found}` when
  missing, `{:error, :unknown_user}` if the user no longer exists, and
  `{:error, :timeout}` on a Hub call exit.
  """
  @spec resume(hub(), String.t(), String.t(), keyword()) ::
          {:ok, Helyx.Session.t()} | {:error, term()}
  def resume(hub, user_id, session_id, opts \\ [])
      when is_binary(user_id) and is_binary(session_id) and is_list(opts) do
    with {:ok, arg} <- api_arg(hub),
         do: Helyx.Hub.Api.resume(arg, user_id, session_id, Keyword.get(opts, :token))
  end

  @doc """
  Authorizes a session operation for `user_id` before calling `Helyx.Session`
  directly. `op` is one of `subscribe`, `history`, `prompt`, `steer`,
  `follow_up`, `abort`, `set_model`, `compact`, `answer`, and `stop`; `params`
  is `%{"session" => id}` (with `"text"` for text ops, which also touches the
  record). Returns `:ok`, `:session_not_found` when unreadable/missing, or
  `:forbidden` when readable but not owned.
  """
  @spec authorize(hub(), String.t(), String.t(), map(), keyword()) ::
          :ok
          | {:error, :session_not_found | :forbidden | :unknown_user | :busy | :timeout | :failed}
  def authorize(hub, user_id, op, params, opts \\ [])
      when is_binary(user_id) and is_map(params) and is_list(opts) do
    with {:ok, arg} <- api_arg(hub),
         do: Helyx.Hub.Api.authorize(arg, user_id, op, params, Keyword.get(opts, :token))
  end

  @doc """
  The owner of a session: its record owner, or the default owner for a session
  with no record that is running or stored. Returns `{:error, :session_not_found}`
  when no session exists for `session_id`.
  """
  @spec owner(hub(), String.t()) ::
          {:ok, String.t()} | {:error, :session_not_found | :busy | :timeout | :failed}
  def owner(hub, session_id) when is_binary(session_id) do
    with {:ok, arg} <- api_arg(hub), do: Helyx.Hub.Api.owner(arg, session_id)
  end

  @doc """
  The user for whom a running session acts: the user whose start or resume
  through Hub created or attached to its running process, while that user
  exists and owns the session. Returns `{:error, :session_not_found}` if Hub
  did not start/resume it, its record or user was removed, or Hub restarted.
  """
  @spec actor(hub(), String.t()) ::
          {:ok, String.t()} | {:error, :session_not_found | :busy | :timeout | :failed}
  def actor(hub, session_id) when is_binary(session_id) do
    call(hub, {:actor, session_id})
  catch
    :exit, _reason -> {:error, :timeout}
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
    with {:ok, core} <- required(opts, :core, &is_atom/1),
         {:ok, sessions_dir} <- sessions_dir(core),
         {:ok, _} <- optional(opts, :name, nil, &name_option?/1),
         {:ok, owner} <- required(opts, :default_owner, &name?/1),
         {:ok, server_token} <- optional(opts, :server_token, nil, &is_function(&1, 0)),
         {:ok, store} <- optional(opts, :store, Helyx.Hub.Store.SQLite, &store?/1),
         {:ok, max_live} <- optional(opts, :max_live_sessions, @max_live, &live_cap?/1),
         {:ok, path} <- path(opts, sessions_dir) do
      {:ok,
       %{
         core: core,
         sessions_dir: sessions_dir,
         default_owner: owner,
         server_token: server_token,
         store: store,
         max_live: max_live,
         path: path
       }}
    end
  end

  defp live_cap?(n), do: is_integer(n) and n in 1..@max_live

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
      function_exported?(mod, :users, 1)
  end

  defp loaded?(mod), do: is_atom(mod) and Code.ensure_loaded?(mod)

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

  defp path(opts, sessions_dir) do
    case {Keyword.fetch(opts, :path), sessions_dir} do
      {{:ok, path}, _} when is_binary(path) and path != "" -> safe_folder(Path.expand(path))
      {{:ok, _}, _} -> {:error, {:invalid_option, :path}}
      {:error, nil} -> {:ok, nil}
      {:error, dir} -> safe_folder(Helyx.Store.db_path(dir))
    end
  end

  defp sessions_dir(core) do
    {:ok, Helyx.Core.config(core, :sessions_dir)}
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

  @doc false
  @spec name?(term()) :: boolean()
  def name?(name), do: Helyx.Hub.Params.text?(name, 1, @max_name_bytes)
end
