defmodule Helyx.Core.PluginState do
  @moduledoc false
  # Owns the authoritative plugin tables and dynamic product plugin set for one
  # `Helyx.Core` instance. Reads are atomic lock-free ETS lookups; mutations
  # and live-session refreshes are serialized in this process so concurrent
  # updates cannot race and `Sessions` Registry restarts preserve runtime
  # product plugin state.
  #
  # Pre-validates and caches fixed tool specs + concurrency flags once per
  # update so live sessions never invoke product callbacks or duplicate work.

  use GenServer

  alias Helyx.Core.Plugins
  alias Helyx.Session.ToolSpecs

  @type snapshot :: %{
          base_plugins: [module()],
          product_plugins: [module()],
          product_enabled: boolean(),
          generation: non_neg_integer(),
          plugins: %{module() => [module()]},
          fixed_tools: [{module(), Helyx.Tool.spec()}] | nil,
          fixed_concurrent: MapSet.t(String.t()) | nil,
          provider_ids: %{String.t() => module()},
          provider_ids_by_module: %{module() => [String.t()]},
          limit_providers: [module()],
          native_tool_providers: [module()],
          hooks: %{Helyx.Hook.point() => [{module(), pos_integer()}]}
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

  @spec set_product_plugins(Helyx.Core.name(), [module()]) :: :ok | {:error, term()}
  def set_product_plugins(core, modules) do
    case set_product_plugins_returning_generation(core, modules) do
      {:ok, _gen} -> :ok
      {:error, _} = err -> err
    end
  end

  @spec set_product_plugins_returning_generation(Helyx.Core.name(), [module()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def set_product_plugins_returning_generation(core, modules),
    do: call_server(core, {:set_product_plugins, modules})

  @spec disable_product_plugins(Helyx.Core.name()) :: :ok | {:error, term()}
  def disable_product_plugins(core), do: call_server(core, :disable_product_plugins)

  @spec enable_product_plugins(Helyx.Core.name()) :: :ok | {:error, term()}
  def enable_product_plugins(core), do: call_server(core, :enable_product_plugins)

  @spec register_product_supervisor(Helyx.Core.name(), pid()) :: :ok
  def register_product_supervisor(core, pid) when is_pid(pid),
    do: call_server(core, {:register_product_supervisor, pid})

  @spec report_product_failure(Helyx.Core.name(), non_neg_integer(), module(), term()) :: :ok
  def report_product_failure(core, generation, mod, reason)
      when is_integer(generation) and is_atom(mod),
      do: call_server(core, {:report_product_failure, generation, mod, reason})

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

    {:ok,
     %{
       core: core,
       table: table,
       snapshot: initial,
       plugin_config: plugin_config,
       product_supervisor: nil,
       product_supervisor_ref: nil
     }}
  end

  @impl true
  def handle_call({:set_product_plugins, modules}, _from, state) do
    with :ok <- check_dynamic_list(modules, state.snapshot.base_plugins),
         {:ok, snapshot} <-
           rebuild_snapshot(state.snapshot, modules, true, state.plugin_config) do
      commit_and_notify(state, snapshot, {:ok, snapshot.generation})
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:disable_product_plugins, _from, %{snapshot: %{product_enabled: false}} = state) do
    {:reply, :ok, state}
  end

  def handle_call(:disable_product_plugins, _from, state) do
    case rebuild_snapshot(
           state.snapshot,
           state.snapshot.product_plugins,
           false,
           state.plugin_config
         ) do
      {:ok, snapshot} -> commit_and_notify(state, snapshot, :ok)
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:enable_product_plugins, _from, state) do
    modules = state.snapshot.product_plugins

    with :ok <- check_dynamic_list(modules, state.snapshot.base_plugins),
         {:ok, snapshot} <-
           rebuild_snapshot(state.snapshot, modules, true, state.plugin_config) do
      commit_and_notify(state, snapshot, :ok)
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:register_product_supervisor, pid}, _from, state) do
    if state.product_supervisor_ref, do: Process.demonitor(state.product_supervisor_ref, [:flush])
    ref = Process.monitor(pid)
    {:reply, :ok, %{state | product_supervisor: pid, product_supervisor_ref: ref}}
  end

  def handle_call({:report_product_failure, generation, mod, reason}, _from, state) do
    with true <-
           state.snapshot.generation == generation and state.snapshot.product_enabled and
             mod in state.snapshot.product_plugins,
         {:ok, snapshot} <-
           rebuild_snapshot(
             state.snapshot,
             state.snapshot.product_plugins,
             false,
             state.plugin_config
           ) do
      :ets.insert(state.table, {:state, snapshot})
      notify_sessions(state.core)

      if is_pid(state.product_supervisor),
        do: send(state.product_supervisor, {:product_plugin_failed, generation, mod, reason})

      {:reply, :ok, %{state | snapshot: snapshot}}
    else
      _ -> {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{product_supervisor_ref: ref} = state) do
    {:noreply, %{state | product_supervisor: nil, product_supervisor_ref: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp commit_and_notify(state, snapshot, reply) do
    :ets.insert(state.table, {:state, snapshot})
    notify_sessions(state.core)
    {:reply, reply, %{state | snapshot: snapshot}}
  end

  defp check_dynamic_list(modules, base_plugins) do
    cond do
      not is_list(modules) or List.improper?(modules) ->
        {:error, {:invalid_plugins, modules}}

      length(modules) != length(Enum.uniq(modules)) ->
        [dup | _] = modules -- Enum.uniq(modules)
        {:error, {:duplicate_plugin, dup}}

      overlap = Enum.find(modules, &(&1 in base_plugins)) ->
        {:error, {:duplicate_plugin, overlap}}

      true ->
        check_no_restart_required(modules)
    end
  end

  defp check_no_restart_required(modules) do
    bad =
      Enum.find(modules, fn mod ->
        is_atom(mod) and Code.ensure_loaded?(mod) and
          (function_exported?(mod, :child_spec, 1) or Helyx.Tool.source?(mod))
      end)

    if bad, do: {:error, {:requires_restart, bad}}, else: :ok
  end

  defp rebuild_snapshot(snapshot, product_plugins, enabled?, plugin_config) do
    active =
      if enabled?,
        do: snapshot.base_plugins ++ product_plugins,
        else: snapshot.base_plugins

    with {:ok, table} <- Plugins.resolve(active),
         {:ok, providers} <- check_providers(table),
         {:ok, ids, ids_by_mod} <- Plugins.provider_ids(providers, plugin_config),
         {:ok, limited} <- Plugins.limit_providers(providers),
         {:ok, native_tools} <- Plugins.native_tool_providers(providers),
         {:ok, hooks} <- Plugins.hooks(Map.get(table, Helyx.Hook, []), plugin_config),
         tools = Map.get(table, Helyx.Tool, []),
         :ok <- Plugins.tools(tools),
         {:ok, fixed_tools, fixed_concurrent} <-
           validate_fixed_tools(Enum.reject(tools, &Helyx.Tool.source?/1), enabled?) do
      {:ok,
       %{
         snapshot
         | product_plugins: product_plugins,
           product_enabled: enabled?,
           generation: snapshot.generation + 1,
           plugins: table,
           fixed_tools: fixed_tools,
           fixed_concurrent: fixed_concurrent,
           provider_ids: ids,
           provider_ids_by_module: ids_by_mod,
           limit_providers: limited,
           native_tool_providers: native_tools,
           hooks: hooks
       }}
    end
  rescue
    exception -> {:error, {:plugin_callback_failed, exception}}
  catch
    kind, reason -> {:error, {:plugin_callback_failed, {kind, reason}}}
  end

  defp validate_fixed_tools(fixed_mods, check_availability?) do
    with {:ok, fixed_tools} <- ToolSpecs.validate_fixed(fixed_mods),
         :ok <- if(check_availability?, do: ToolSpecs.check_available(fixed_tools), else: :ok) do
      concurrent = Helyx.Tool.concurrent(fixed_tools)
      {:ok, Enum.sort_by(fixed_tools, fn {_mod, spec} -> spec.name end), concurrent}
    end
  end

  defp check_providers(%{Helyx.Provider => providers}), do: {:ok, providers}
  defp check_providers(_table), do: {:error, {:missing_plugin, Helyx.Provider}}

  # Notify live sessions asynchronously so PluginState never blocks on or deadlocks with sessions.
  defp notify_sessions(core) do
    for pid <- live_session_pids(core) do
      send(pid, :refresh_plugins)
    end

    :ok
  end

  defp live_session_pids(core) do
    reg = Helyx.Core.sessions_registry(core)

    Registry.select(reg, [
      {{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [:"$2"]}
    ])
  rescue
    ArgumentError -> []
  end
end
