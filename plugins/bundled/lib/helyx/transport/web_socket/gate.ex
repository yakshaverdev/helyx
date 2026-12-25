defmodule Helyx.Transport.WebSocket.Gate do
  @moduledoc false

  use GenServer

  def start_link(limits) when is_map(limits), do: GenServer.start_link(__MODULE__, limits)

  def enter(gate, bucket), do: GenServer.call(gate, {:enter, bucket})

  def leave(gate, bucket) do
    GenServer.call(gate, {:leave, bucket})
  catch
    :exit, _reason -> :ok
  end

  def close(gate, bucket), do: GenServer.call(gate, {:close, bucket})

  @impl true
  def init(limits) do
    buckets = Map.new(limits, fn {bucket, max} -> {bucket, {max, %{}}} end)
    {:ok, %{buckets: buckets, refs: %{}}}
  end

  @impl true
  def handle_call({:enter, bucket}, {pid, _tag}, state) do
    {max, inside} = Map.fetch!(state.buckets, bucket)

    if map_size(inside) < max do
      ref = Process.monitor(pid)
      buckets = Map.put(state.buckets, bucket, {max, Map.put(inside, ref, pid)})
      {:reply, :ok, %{state | buckets: buckets, refs: Map.put(state.refs, ref, bucket)}}
    else
      {:reply, :full, state}
    end
  end

  def handle_call({:leave, bucket}, {pid, _tag}, state) do
    {max, inside} = Map.fetch!(state.buckets, bucket)

    case Enum.find(inside, fn {_ref, p} -> p == pid end) do
      {ref, ^pid} ->
        Process.demonitor(ref, [:flush])
        buckets = Map.put(state.buckets, bucket, {max, Map.delete(inside, ref)})
        {:reply, :ok, %{state | buckets: buckets, refs: Map.delete(state.refs, ref)}}

      nil ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:close, bucket}, _from, state) do
    {_max, inside} = Map.fetch!(state.buckets, bucket)
    buckets = Map.put(state.buckets, bucket, {0, inside})
    {:reply, Map.values(inside), %{state | buckets: buckets}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.refs, ref) do
      {nil, _refs} ->
        {:noreply, state}

      {bucket, refs} ->
        {max, inside} = Map.fetch!(state.buckets, bucket)
        buckets = Map.put(state.buckets, bucket, {max, Map.delete(inside, ref)})
        {:noreply, %{state | buckets: buckets, refs: refs}}
    end
  end
end
