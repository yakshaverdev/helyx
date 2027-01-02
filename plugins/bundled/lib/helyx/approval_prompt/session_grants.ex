defmodule Helyx.ApprovalPrompt.SessionGrants do
  @moduledoc false

  use GenServer

  @table :helyx_approval_session_grants

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  def allowed?(session_pid, tool, provider) when is_pid(session_pid) do
    :ets.member(@table, {session_pid, tool, provider})
  rescue
    ArgumentError -> false
  end

  def allowed?(_session_pid, _tool, _provider), do: false

  def grant(session_pid, tool, provider) when is_pid(session_pid) do
    GenServer.call(__MODULE__, {:grant, session_pid, tool, provider})
  catch
    :exit, _ -> :ok
  end

  def grant(_session_pid, _tool, _provider), do: :ok

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    {:ok, %{monitors: %{}}}
  end

  @impl true
  def handle_call({:grant, session_pid, tool, provider}, _from, state) do
    if Process.alive?(session_pid) do
      :ets.insert(@table, {{session_pid, tool, provider}, true})

      monitors =
        if Map.has_key?(state.monitors, session_pid) do
          state.monitors
        else
          ref = Process.monitor(session_pid)
          Map.put(state.monitors, session_pid, ref)
        end

      {:reply, :ok, %{state | monitors: monitors}}
    else
      {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, session_pid, _reason}, state) do
    :ets.match_delete(@table, {{session_pid, :_, :_}, :_})
    {:noreply, %{state | monitors: Map.delete(state.monitors, session_pid)}}
  end
end
