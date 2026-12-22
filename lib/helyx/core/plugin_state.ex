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
          limit_providers: [module()],
          native_tool_providers: [module()],
          hooks: %{Helyx.Hook.point() => [{module(), pos_integer()}]},
          disabled_plugins: MapSet.t(module())
        }

  @spec start_link({Helyx.Core.name(), snapshot()}) :: GenServer.on_start()
  def start_link({core, initial}) do
    GenServer.start_link(__MODULE__, {core, initial}, name: server_name(core))
  end

  @spec snapshot!(Helyx.Core.name()) :: snapshot()
  def snapshot!(core) do
    :ets.lookup_element(table_name(core), :state, 2)
  end

  @spec disable_plugins(Helyx.Core.name(), [module()]) :: :ok
  def disable_plugins(core, modules) do
    GenServer.call(server_name(core), {:disable_plugins, modules}, :infinity)
  catch
    :exit, {:noproc, _} ->
      raise ArgumentError, "the Core #{inspect(core)} is not running"
  end

  @spec enable_plugins(Helyx.Core.name(), [module()]) :: :ok | {:error, term()}
  def enable_plugins(core, modules) do
    swap_plugins(core, [], modules)
  end

  @spec swap_plugins(Helyx.Core.name(), [module()], [module()]) :: :ok | {:error, term()}
  def swap_plugins(core, disable, enable) do
    GenServer.call(server_name(core), {:swap_plugins, disable, enable}, :infinity)
  catch
    :exit, {:noproc, _} ->
      raise ArgumentError, "the Core #{inspect(core)} is not running"
  end

  @spec server_name(Helyx.Core.name()) :: atom()
  def server_name(core), do: Module.concat(core, PluginState)

  @spec table_name(Helyx.Core.name()) :: atom()
  def table_name(core), do: Module.concat(core, PluginTable)

  @impl true
  def init({core, initial}) do
    table =
      :ets.new(table_name(core), [
        :named_table,
        :protected,
        :set,
        read_concurrency: true
      ])

    :ets.insert(table, {:state, initial})
    {:ok, %{core: core, table: table, snapshot: initial}}
  end

  @impl true
  def handle_call({:disable_plugins, modules}, _from, state) do
    disabled = MapSet.union(state.snapshot.disabled_plugins, MapSet.new(modules))
    snapshot = %{state.snapshot | disabled_plugins: disabled}
    :ets.insert(state.table, {:state, snapshot})
    notify_sessions(state.core, {:disable_plugins, disabled})
    {:reply, :ok, %{state | snapshot: snapshot}}
  end

  def handle_call({:swap_plugins, disable, enable}, _from, state) do
    next_disabled =
      state.snapshot.disabled_plugins
      |> MapSet.union(MapSet.new(disable))
      |> MapSet.difference(MapSet.new(enable))

    missing = Enum.reject(enable, &(&1 in state.snapshot.all_plugins))
    all_plugins = Enum.uniq(state.snapshot.all_plugins ++ missing)
    active = Enum.reject(all_plugins, &MapSet.member?(next_disabled, &1))

    case rebuild_snapshot(state.snapshot, all_plugins, active, missing, next_disabled) do
      {:ok, snapshot} ->
        :ets.insert(state.table, {:state, snapshot})
        notify_transition(state.core, disable, enable, next_disabled)
        {:reply, :ok, %{state | snapshot: snapshot}}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp notify_transition(_core, [], [], _disabled), do: :ok

  defp notify_transition(core, [], _enable, _disabled),
    do: notify_sessions(core, :refresh_plugins)

  defp notify_transition(core, _disable, [], disabled),
    do: notify_sessions(core, {:disable_plugins, disabled})

  defp notify_transition(core, _disable, _enable, disabled),
    do: notify_sessions(core, {:swap_plugins, disabled})

  defp rebuild_snapshot(snapshot, all_plugins, active, missing, disabled) do
    with {:ok, table} <- Helyx.Core.Plugins.resolve(active),
         :ok <- check_no_child_spec(missing),
         providers = Map.get(table, Helyx.Provider, []),
         {:ok, ids} <- Helyx.Core.Plugins.provider_ids(providers),
         {:ok, limited} <- Helyx.Core.Plugins.limit_providers(providers),
         {:ok, native_tools} <- Helyx.Core.Plugins.native_tool_providers(providers),
         {:ok, hooks} <- Helyx.Core.Plugins.hooks(Map.get(table, Helyx.Hook, [])),
         :ok <- Helyx.Core.Plugins.tools(Map.get(table, Helyx.Tool, [])) do
      {:ok,
       %{
         snapshot
         | all_plugins: all_plugins,
           plugins: table,
           provider_ids: ids,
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
