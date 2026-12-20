defmodule Helyx.Transport.WebSocket.Gate do
  @moduledoc false

  use GenServer

  def start_link(max), do: GenServer.start_link(__MODULE__, max)

  def enter(gate), do: GenServer.call(gate, :enter)

  def leave(gate) do
    GenServer.call(gate, :leave)
  catch
    :exit, _reason -> :ok
  end

  def close(gate), do: GenServer.call(gate, :close)

  @impl true
  def init(max), do: {:ok, {max, %{}}}

  @impl true
  def handle_call(:enter, {pid, _tag}, {max, inside}) do
    if map_size(inside) < max,
      do: {:reply, :ok, {max, Map.put(inside, Process.monitor(pid), pid)}},
      else: {:reply, :full, {max, inside}}
  end

  def handle_call(:leave, {pid, _tag}, {max, inside}) do
    case Enum.find(inside, fn {_ref, p} -> p == pid end) do
      {ref, ^pid} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, {max, Map.delete(inside, ref)}}

      nil ->
        {:reply, :ok, {max, inside}}
    end
  end

  def handle_call(:close, _from, {_max, inside}) do
    # Gate monitors only admitted connections.
    {:monitors, monitors} = Process.info(self(), :monitors)
    {:reply, for({:process, pid} <- monitors, do: pid), {0, inside}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, {max, inside}),
    do: {:noreply, {max, Map.delete(inside, ref)}}
end
