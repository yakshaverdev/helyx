defmodule Helyx.Core do
  @moduledoc """
  Registers, resolves, and supervises plugins.

  Start Core as a child of the product's supervision tree with the plugin list:

      children = [{Helyx.Core, plugins: [Helyx.Provider.Fake]}]

  Core checks that the plugins value is a proper list of atoms that name
  loadable Elixir modules, listed once, then groups the plugins by interface
  and checks each interface's mode. It calls `ids/1`, `ids/0`, or `id/0` of
  each provider once, the optional `max_output_tokens?/0` once, `limit/2` or
  `limit/1` of each hook plugin once for each point that the plugin exports,
  and checks each Tool plugin.
  Any check that fails refuses the start with its error tuple:
  `{:invalid_plugins, value}`, `{:invalid_plugin, entry}`,
  `{:duplicate_plugin, module}`, `{:not_a_plugin, module}`,
  `{:mode_violation, interface, plugins}`, `{:missing_plugin,
  Helyx.Provider}`, `{:invalid_provider_id, plugin}`,
  `{:duplicate_provider_id, id, [first, second]}`,
  `{:invalid_max_output_tokens, plugin}`, `{:no_hook_point, plugin}`,
  `{:invalid_hook_limit, plugin}`, `{:invalid_hook_name, plugin}`, and
  `{:invalid_tool_plugin, plugin}`. The bounds behind them are in
  `docs/features/coding-agent.md`, "Bounds", `docs/features/hooks.md`,
  `docs/features/before-settle.md`, and `docs/features/mcp-client.md`. A plugin callback that raises, throws, or
  exits at start is not contained: the error goes to the caller.

  A plugin that exports `child_spec/1` gets its process tree started under
  Core, with `[core: name]` as the argument.

  The server configuration of `Helyx.Sessions` adds `:sessions_dir`, the data folder for
  `Helyx.Store` (`<sessions_dir>/helyx.db`), and `:model`, the default model
  ref; a path that is not
  absolute and valid, or a model that does not parse, refuses the start with
  `{:invalid_option, key}`. `:idle_stop_ms` is the time with no work after
  which a session of the Core stops, a positive integer or nil, default nil;
  any other value refuses the start with `{:invalid_option, :idle_stop_ms}`
  (`docs/features/idle-unload.md`). `:turn_inactivity_ms` is the time with no
  activity after which an unattended live turn or summary call (no live
  subscribers, no pending asks, approvals, or tool runs) stops its provider and
  fails, a positive integer or nil, default `900_000`; any other value refuses
  the start with `{:invalid_option, :turn_inactivity_ms}`. Core runs at most 64
  sessions
  (`docs/features/server-management.md`).

  `:plugin_config` is an immutable map of atom keys to plugin configuration
  values scoped to this Core instance (default `%{}`); any other value refuses
  the start with `{:invalid_option, :plugin_config}`. Plugins read their
  per-Core entries with `fetch_plugin_config/2` or `plugin_config/3`. Several
  Core instances can run in one node under different names without sharing
  global application env. Sessions and their subscribers are scoped to the Core
  that started them.

  With `:sessions_dir`, Core creates the folder and supervises a `Helyx.Store`
  backed by `<sessions_dir>/helyx.db` in SQLite WAL mode. Start failures of
  the store (such as `{:error, {:create_failed, reason}}` or
  `{:error, {:unknown_version, v}}`) are returned from `start_link/1`.
  """

  use Supervisor

  @type name :: atom()

  @max_sessions 64

  @doc "Child spec for a product's supervision tree. Takes `name:`, `plugins:`, `plugin_config:`, `sessions_dir:`, `model:`, `idle_stop_ms:`, and `turn_inactivity_ms:`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc "Starts Core. Returns the resolution error instead of a pid when the plugin list is invalid."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    plugins = Keyword.get(opts, :plugins, [])
    plugin_config = Keyword.get(opts, :plugin_config, %{})
    idle_stop_ms = Keyword.get(opts, :idle_stop_ms)

    turn_inactivity_ms =
      Keyword.get(opts, :turn_inactivity_ms, Helyx.Session.Server.State.turn_inactivity_ms())

    with :ok <- check(:sessions_dir, opts[:sessions_dir]),
         :ok <- check(:model, opts[:model]),
         :ok <- check_plugin_config(plugin_config),
         :ok <- check_timer_ms(:idle_stop_ms, idle_stop_ms),
         :ok <- check_timer_ms(:turn_inactivity_ms, turn_inactivity_ms),
         {:ok, table} <- Helyx.Core.Plugins.resolve(plugins),
         {:ok, providers} <- providers(table),
         {:ok, ids, ids_by_mod} <- Helyx.Core.Plugins.provider_ids(providers, plugin_config),
         {:ok, limited} <- Helyx.Core.Plugins.limit_providers(providers),
         {:ok, native_tools} <- Helyx.Core.Plugins.native_tool_providers(providers),
         {:ok, hooks} <- Helyx.Core.Plugins.hooks(Map.get(table, Helyx.Hook, []), plugin_config),
         :ok <- Helyx.Core.Plugins.tools(Map.get(table, Helyx.Tool, [])) do
      initial_plugins = %{
        base_plugins: plugins,
        product_plugins: [],
        product_enabled: true,
        generation: 0,
        plugins: table,
        fixed_tools: nil,
        fixed_concurrent: nil,
        provider_ids: ids,
        provider_ids_by_module: ids_by_mod,
        limit_providers: limited,
        native_tool_providers: native_tools,
        hooks: hooks
      }

      meta = [
        sessions_dir: opts[:sessions_dir],
        model: opts[:model],
        idle_stop_ms: idle_stop_ms,
        turn_inactivity_ms: turn_inactivity_ms
      ]

      case Supervisor.start_link(
             __MODULE__,
             {name, plugins, initial_plugins, plugin_config, meta},
             name: name
           ) do
        {:error, {:shutdown, {:failed_to_start_child, Helyx.Store, reason}}} ->
          {:error, reason}

        result ->
          result
      end
    end
  end

  defp check_plugin_config(config) when is_map(config) and not is_struct(config) do
    if Enum.all?(Map.keys(config), &is_atom/1),
      do: :ok,
      else: {:error, {:invalid_option, :plugin_config}}
  end

  defp check_plugin_config(_other), do: {:error, {:invalid_option, :plugin_config}}

  defp check_timer_ms(_key, nil), do: :ok

  defp check_timer_ms(key, ms) when is_integer(ms) and ms > 0 do
    if ms <= Helyx.Session.Server.IdleStop.max_ms(),
      do: :ok,
      else: {:error, {:invalid_option, key}}
  end

  defp check_timer_ms(key, _ms), do: {:error, {:invalid_option, key}}

  # Sessions dir must be absolute so paths do not drift with the node's cwd.
  defp check(_key, nil), do: :ok

  defp check(:model, model) when is_binary(model) do
    if match?({:ok, _}, Helyx.ModelRef.parse(model)),
      do: :ok,
      else: {:error, {:invalid_option, :model}}
  end

  defp check(:sessions_dir, dir) do
    if match?({:ok, _}, Helyx.Session.Input.cwd(dir)) and Path.type(dir) == :absolute,
      do: :ok,
      else: {:error, {:invalid_option, :sessions_dir}}
  end

  defp check(key, _value), do: {:error, {:invalid_option, key}}

  defp providers(%{Helyx.Provider => providers}), do: {:ok, providers}
  defp providers(_table), do: {:error, {:missing_plugin, Helyx.Provider}}

  @impl true
  def init({name, plugins, initial_plugins, plugin_config, meta}) do
    plugin_children =
      for plugin <- plugins, function_exported?(plugin, :child_spec, 1) do
        plugin.child_spec(core: name)
      end

    # Start store first so it stops last, after all sessions finish.
    store_child =
      case Keyword.fetch!(meta, :sessions_dir) do
        nil -> []
        dir -> [{Helyx.Store, name: store(name), dir: dir}]
      end

    children =
      store_child ++
        [
          # Owns the atomic ETS plugin tables so Registry restarts preserve runtime product plugins.
          {Helyx.Core.PluginState, {name, initial_plugins, plugin_config}},
          # Meta lives in the child spec so Registry restarts preserve it.
          {Registry, keys: :unique, name: sessions_registry(name), meta: meta},
          # Before session_supervisor so the feed outlives stopping sessions.
          {Registry, keys: :duplicate, name: feed_registry(name)},
          {Task.Supervisor, name: task_supervisor(name)},
          {DynamicSupervisor,
           name: session_supervisor(name), strategy: :one_for_one, max_children: @max_sessions}
        ] ++ plugin_children

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc "Fetches the per-Core plugin configuration entry for `key`, or `:error` if unset."
  @spec fetch_plugin_config(name(), atom()) :: {:ok, term()} | :error
  def fetch_plugin_config(name, key) when is_atom(name) and is_atom(key) do
    Helyx.Core.PluginState.fetch_plugin_config(name, key)
  end

  @doc "Returns the per-Core plugin configuration value for `key`, or `default` if unset."
  @spec plugin_config(name(), atom(), term()) :: term()
  def plugin_config(name, key, default \\ nil) when is_atom(name) and is_atom(key) do
    case fetch_plugin_config(name, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @doc """
  Atomically registers or replaces the product plugin set on a running Core and
  refreshes live sessions without affecting bare plugins or active connections.
  """
  @spec set_product_plugins(name(), [module()]) :: :ok | {:error, term()}
  def set_product_plugins(name, modules) when is_atom(name) do
    Helyx.Core.PluginState.set_product_plugins(name, modules)
  end

  @doc """
  Disables the product plugin set on a running Core (bare plugins remain active)
  and refreshes live sessions immediately.
  """
  @spec disable_product_plugins(name()) :: :ok | {:error, term()}
  def disable_product_plugins(name) when is_atom(name) do
    Helyx.Core.PluginState.disable_product_plugins(name)
  end

  @doc """
  Re-validates and re-enables the stored product plugin set on a running Core
  and refreshes live sessions.
  """
  @spec enable_product_plugins(name()) :: :ok | {:error, term()}
  def enable_product_plugins(name) when is_atom(name) do
    Helyx.Core.PluginState.enable_product_plugins(name)
  end

  @doc "Returns the registered product plugin modules and whether they are currently enabled."
  @spec product_plugins(name()) :: %{plugins: [module()], enabled: boolean()}
  def product_plugins(name) when is_atom(name) do
    snapshot = Helyx.Core.PluginState.snapshot!(name)
    %{plugins: snapshot.product_plugins, enabled: snapshot.product_enabled}
  end

  @doc "Returns the plugins registered for an interface, in registration order."
  @spec plugins(name(), module()) :: [module()]
  def plugins(name, interface),
    do: Map.get(Helyx.Core.PluginState.snapshot!(name).plugins, interface, [])

  @doc false
  @spec provider_ids(name()) :: %{String.t() => module()}
  def provider_ids(name), do: Helyx.Core.PluginState.snapshot!(name).provider_ids

  @doc false
  @spec provider_ids_for(name(), module()) :: [String.t()]
  def provider_ids_for(name, module),
    do: Map.get(Helyx.Core.PluginState.snapshot!(name).provider_ids_by_module, module, [])

  @doc false
  @spec limit_providers(name()) :: [module()]
  def limit_providers(name), do: Helyx.Core.PluginState.snapshot!(name).limit_providers

  @doc false
  @spec native_tool_providers(name()) :: [module()]
  def native_tool_providers(name),
    do: Helyx.Core.PluginState.snapshot!(name).native_tool_providers

  @doc false
  @spec resolve_provider(name(), String.t()) ::
          {:ok, %{module: module(), max_output_tokens?: boolean(), native_tools?: boolean()}}
          | {:error, {:unknown_provider, String.t()}}
  def resolve_provider(name, id) do
    snapshot = Helyx.Core.PluginState.snapshot!(name)

    case Map.fetch(snapshot.provider_ids, id) do
      {:ok, mod} ->
        {:ok,
         %{
           module: mod,
           max_output_tokens?: mod in snapshot.limit_providers,
           native_tools?: mod in snapshot.native_tool_providers
         }}

      :error ->
        {:error, {:unknown_provider, id}}
    end
  end

  @doc false
  @spec hooks(name()) :: %{Helyx.Hook.point() => [{module(), pos_integer()}]}
  def hooks(name), do: Helyx.Core.PluginState.snapshot!(name).hooks

  @doc false
  @spec config(name(), :sessions_dir | :model | :idle_stop_ms | :turn_inactivity_ms) ::
          String.t() | pos_integer() | nil
  def config(name, key), do: meta!(name, key)

  # Raise ArgumentError (matching a missing ETS table) so callers like
  # Session.set_model/2 handle Registry startup/shutdown races uniformly.
  defp meta!(name, key) do
    case Registry.meta(sessions_registry(name), key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "the Core #{inspect(name)} holds no #{key}"
    end
  end

  @doc "The registered name of the `Helyx.Store` process of `name`."
  @spec store(name()) :: atom()
  def store(name), do: Module.concat(name, Store)

  @doc false
  def max_sessions, do: @max_sessions
  @doc false
  def sessions_registry(name), do: Module.concat(name, Sessions)
  @doc false
  def feed_registry(name), do: Module.concat(name, Feed)
  @doc false
  def task_supervisor(name), do: Module.concat(name, Tasks)
  @doc false
  def session_supervisor(name), do: Module.concat(name, SessionSupervisor)
end
