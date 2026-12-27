defmodule Helyx.Transport.WebSocket.ProductExtensions do
  @moduledoc false
  # Owns the per-Core ETS table holding live-reloadable product WebSocket
  # extensions managed by `Helyx.ProductSupervisor`.

  use GenServer

  @table :helyx_product_extensions

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @doc false
  @spec put_indexed(Helyx.Core.name() | nil, map() | nil) :: :ok
  def put_indexed(nil, _indexed), do: :ok
  def put_indexed(core, nil), do: clear(core)

  def put_indexed(core, indexed) when is_atom(core) and is_map(indexed) do
    if map_size(indexed.ops) == 0 and indexed.hooks == [] and indexed.names == [] and
         indexed.extra_start_params == %{} do
      clear(core)
    else
      :ets.insert(@table, {core, indexed})
      :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec clear(Helyx.Core.name() | nil) :: :ok
  def clear(nil), do: :ok

  def clear(core) when is_atom(core) do
    :ets.delete(@table, core)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec get(Helyx.Core.name() | nil) :: map() | nil
  def get(nil), do: nil

  def get(core) when is_atom(core) do
    case :ets.lookup(@table, core) do
      [{^core, indexed}] -> indexed
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end
end
