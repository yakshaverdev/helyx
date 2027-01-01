defmodule Helyx.Transport.WebSocket.ProductExtensions do
  @moduledoc false
  # Owns the per-Core ETS table holding live-reloadable product WebSocket
  # extensions managed by `Helyx.ProductSupervisor`. Monitors each registering
  # owner process so dynamic extensions are automatically cleared if the
  # supervisor is brutally killed, and tags each registration with a unique
  # generation ref so stale bound requests cannot execute after a reload or
  # safe-mode transition.

  use GenServer

  @table :helyx_product_extensions

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @doc false
  @spec put_indexed(Helyx.Core.name() | nil, pid(), map() | nil) :: :ok
  def put_indexed(nil, _owner, _indexed), do: :ok
  def put_indexed(core, _owner, nil), do: clear(core)

  def put_indexed(core, owner, indexed)
      when is_atom(core) and is_pid(owner) and is_map(indexed) do
    if empty_indexed?(indexed) do
      clear(core)
    else
      GenServer.call(__MODULE__, {:put, core, owner, indexed})
    end
  catch
    :exit, _reason -> :ok
  end

  @doc false
  @spec mark_reloading(Helyx.Core.name() | nil, pid()) :: :ok
  def mark_reloading(nil, _owner), do: :ok

  def mark_reloading(core, owner) when is_atom(core) and is_pid(owner) do
    GenServer.call(__MODULE__, {:mark_reloading, core, owner})
  catch
    :exit, _reason -> :ok
  end

  @doc false
  @spec reloading?(Helyx.Core.name() | nil) :: boolean()
  def reloading?(nil), do: false

  def reloading?(core) when is_atom(core) do
    case :ets.lookup(@table, core) do
      [{^core, :reloading}] -> true
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc false
  @spec clear(Helyx.Core.name() | nil) :: :ok
  def clear(nil), do: :ok

  def clear(core) when is_atom(core) do
    GenServer.call(__MODULE__, {:clear, core})
  catch
    :exit, _reason -> :ok
  end

  @doc false
  @spec get(Helyx.Core.name() | nil) :: {reference(), map()} | nil
  def get(nil), do: nil

  def get(core) when is_atom(core) do
    case :ets.lookup(@table, core) do
      [{^core, gen, indexed}] when is_reference(gen) -> {gen, indexed}
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc false
  @spec current?(Helyx.Core.name() | nil, reference()) :: boolean()
  def current?(core, gen) when is_atom(core) and is_reference(gen) do
    case :ets.lookup(@table, core) do
      [{^core, ^gen, _indexed}] -> true
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  defp empty_indexed?(indexed) do
    map_size(indexed.ops) == 0 and indexed.hooks == [] and indexed.names == [] and
      indexed.extra_start_params == %{}
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{owners: %{}, monitors: %{}}}
  end

  @impl true
  def handle_call({:put, core, owner, indexed}, _from, state) do
    state = drop_owner(state, core)
    ref = Process.monitor(owner)
    gen = make_ref()
    :ets.insert(@table, {core, gen, indexed})

    state = %{
      state
      | owners: Map.put(state.owners, core, {owner, ref}),
        monitors: Map.put(state.monitors, ref, core)
    }

    {:reply, :ok, state}
  end

  def handle_call({:mark_reloading, core, owner}, _from, state) do
    state = drop_owner(state, core)
    ref = Process.monitor(owner)
    :ets.insert(@table, {core, :reloading})

    state = %{
      state
      | owners: Map.put(state.owners, core, {owner, ref}),
        monitors: Map.put(state.monitors, ref, core)
    }

    {:reply, :ok, state}
  end

  def handle_call({:clear, core}, _from, state) do
    :ets.delete(@table, core)
    {:reply, :ok, drop_owner(state, core)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, monitors} ->
        {:noreply, %{state | monitors: monitors}}

      {core, monitors} ->
        :ets.delete(@table, core)
        {:noreply, %{state | owners: Map.delete(state.owners, core), monitors: monitors}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp drop_owner(state, core) do
    case Map.pop(state.owners, core) do
      {nil, owners} ->
        %{state | owners: owners}

      {{_pid, ref}, owners} ->
        Process.demonitor(ref, [:flush])
        %{state | owners: owners, monitors: Map.delete(state.monitors, ref)}
    end
  end
end
