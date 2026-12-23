defmodule Helyx.Core.PluginState do
  @moduledoc false
  # Owns the authoritative plugin tables and disabled-plugin set for one
  # `Helyx.Core` instance. Reads are atomic lock-free ETS lookups; mutations
  # and live-session notifications are serialized in this process so concurrent
  # disable/enable calls cannot race and `Sessions` Registry restarts preserve
  # runtime plugin state.

  use GenServer

  @type snapshot :: %{
          all_plugins: [module()],
          plugins: %{module() => [module()]},
          provider_ids: %{String.t() => module()},
          provider_ids_by_module: %{module() => [String.t()]},
          limit_providers: [module()],
          native_tool_providers: [module()],
          hooks: %{Helyx.Hook.point() => [{module(), pos_integer()}]},
          disabled_plugins: MapSet.t(module())
        }

  @spec start_link({Helyx.Core.name(), snapshot(), %{atom() => term()}}) :: GenServer.on_start()
  def start_link({core, initial, plugin_config}) do
    GenServer.start_link(__MODULE__, {core, initial, plugin_config}, name: server_name(core))
  end

  @spec snapshot!(Helyx.Core.name()) :: snapshot()
  def snapshot!(core) do
    :ets.lookup_element(table_name(core), :state, 2)
  end

  @spec fetch_plugin_config(Helyx.Core.name(), atom()) :: {:ok, term()} | :error
  def fetch_plugin_config(core, key) when is_atom(core) and is_atom(key) do
    tid = :ets.whereis(table_name(core))

    if tid == :undefined or not :ets.member(tid, :state) do
      raise ArgumentError, "the Core #{inspect(core)} is not running"
    end

    case :ets.lookup(tid, {:plugin_config, key}) do
      [{_, value}] -> {:ok, value}
      [] -> :error
    end
  end

  @spec disable_plugins(Helyx.Core.name(), [module()]) :: :ok
  def disable_plugins(core, modules), do: call_server(core, {:disable_plugins, modules})

  @spec enable_plugins(Helyx.Core.name(), [module()]) :: :ok | {:error, term()}
  def enable_plugins(core, modules), do: call_server(core, {:enable_plugins, modules})

  defp call_server(core, message) do
    GenServer.call(server_name(core), message, :infinity)
  catch
    :exit, {:noproc, _} ->
      raise ArgumentError, "the Core #{inspect(core)} is not running"
  end

  @spec server_name(Helyx.Core.name()) :: atom()
  def server_name(core), do: Module.concat(core, PluginState)

  @spec table_name(Helyx.Core.name()) :: atom()
  def table_name(core), do: Module.concat(core, PluginTable)

  @impl true
  def init({core, initial, plugin_config}) do
    table =
      :ets.new(table_name(core), [
        :named_table,
        :protected,
        :set,
        read_concurrency: true
      ])

    entries = for {key, value} <- plugin_config, do: {{:plugin_config, key}, value}
    if entries != [], do: :ets.insert(table, entries)
    # Insert :state last so concurrent readers never observe an uninitialized config table.
    :ets.insert(table, {:state, initial})
    {:ok, %{core: core, table: table, snapshot: initial, plugin_config: plugin_config}}
  end

  @impl true
  def handle_call({:disable_plugins, modules}, _from, state) do
    disabled = MapSet.union(state.snapshot.disabled_plugins, MapSet.new(modules))
    snapshot = %{state.snapshot | disabled_plugins: disabled}
    :ets.insert(state.table, {:state, snapshot})
    notify_sessions(state.core, {:disable_plugins, disabled})
    {:reply, :ok, %{state | snapshot: snapshot}}
  end

  def handle_call({:enable_plugins, enable}, _from, state) do
    next_disabled = MapSet.difference(state.snapshot.disabled_plugins, MapSet.new(enable))
    missing = Enum.reject(enable, &(&1 in state.snapshot.all_plugins))
    all_plugins = Enum.uniq(state.snapshot.all_plugins ++ missing)
    active = Enum.reject(all_plugins, &MapSet.member?(next_disabled, &1))

    case rebuild_snapshot(
           state.snapshot,
           all_plugins,
           active,
           missing,
           next_disabled,
           state.plugin_config
         ) do
      {:ok, snapshot} ->
        :ets.insert(state.table, {:state, snapshot})
        notify_sessions(state.core, :refresh_plugins)
        {:reply, :ok, %{state | snapshot: snapshot}}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp rebuild_snapshot(snapshot, all_plugins, active, missing, disabled, plugin_config) do
    with {:ok, table} <- Helyx.Core.Plugins.resolve(active),
         :ok <- check_no_child_spec(missing),
         providers = Map.get(table, Helyx.Provider, []),
         {:ok, ids, ids_by_mod} <- Helyx.Core.Plugins.provider_ids(providers, plugin_config),
         {:ok, limited} <- Helyx.Core.Plugins.limit_providers(providers),
         {:ok, native_tools} <- Helyx.Core.Plugins.native_tool_providers(providers),
         {:ok, hooks} <- Helyx.Core.Plugins.hooks(Map.get(table, Helyx.Hook, []), plugin_config),
         :ok <- Helyx.Core.Plugins.tools(Map.get(table, Helyx.Tool, [])) do
      {:ok,
       %{
         snapshot
         | all_plugins: all_plugins,
           plugins: table,
           provider_ids: ids,
           provider_ids_by_module: ids_by_mod,
           limit_providers: limited,
           native_tool_providers: native_tools,
           hooks: hooks,
           disabled_plugins: disabled
       }}
    end
  rescue
    exception -> {:error, {:plugin_callback_failed, exception}}
  catch
    kind, reason -> {:error, {:plugin_callback_failed, {kind, reason}}}
  end

  defp check_no_child_spec(modules) do
    case Enum.find(modules, &(Code.ensure_loaded?(&1) and function_exported?(&1, :child_spec, 1))) do
      nil -> :ok
      mod -> {:error, {:requires_restart, mod}}
    end
  end

  defp notify_sessions(core, message) do
    pids = live_session_pids(core)

    if pids != [] do
      Task.Supervisor.async_stream(
        Helyx.Core.task_supervisor(core),
        pids,
        &notify_session(&1, message),
        max_concurrency: length(pids),
        timeout: :infinity
      )
      |> Stream.run()
    end
  end

  defp live_session_pids(core) do
    reg = Helyx.Core.sessions_registry(core)

    Registry.select(reg, [
      {{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [:"$2"]}
    ])
  rescue
    ArgumentError -> []
  end

  defp notify_session(pid, message) do
    GenServer.call(pid, message, :infinity)
  catch
    :exit, _reason -> :ok
  end
end
