defmodule Helyx.Hub.Live do
  @moduledoc false

  def init(state), do: Map.put(state, :live, %{})

  def running?(%{live: live}, session_id),
    do: Enum.any?(live, fn {_ref, {id, _pid, _status}} -> id == session_id end)

  def ids(%{live: live}), do: Enum.map(live, fn {_ref, {id, _pid, _status}} -> id end)

  def watched(%{live: live}, ref) do
    case Map.fetch(live, ref) do
      {:ok, {id, _pid, _status}} -> id
      :error -> nil
    end
  end

  def status(state, session_id) do
    if waiting?(state, session_id), do: "waiting", else: live_status(state, session_id)
  end

  defp live_status(%{live: live}, session_id) do
    Enum.find_value(live, "stopped", &entry_status(&1, session_id))
  end

  defp entry_status({_ref, {id, _pid, status}}, id), do: status
  defp entry_status(_entry, _id), do: nil

  defp waiting?(state, session_id) do
    case Map.get(state, :asks, %{}) do
      %{^session_id => set} -> MapSet.size(set) > 0
      _none -> false
    end
  end

  def down(state, ref), do: %{state | live: Map.delete(state.live, ref)}

  # Reject notices from old pids so a stale process cannot overwrite or clear the current entry.
  def stale?(%{core: core}, session_id, pid) do
    case Helyx.Session.pid(%Helyx.Session{id: session_id, core: core}) do
      nil -> false
      current -> current != pid
    end
  end

  def replaces?(%{live: live}, session_id, pid),
    do: Enum.any?(live, fn {_ref, {id, entry, _status}} -> id == session_id and entry != pid end)

  # Replace an old pid entry or update status in place for the same pid.
  def watch(state, session_id, pid, status) do
    case live_ref(state.live, pid) do
      nil ->
        replace(state, session_id, pid, status)

      ref ->
        {id, ^pid, _old_status} = Map.fetch!(state.live, ref)
        %{state | live: Map.put(state.live, ref, {id, pid, status})}
    end
  end

  defp live_ref(live, pid) do
    Enum.find_value(live, fn {ref, {_id, entry, _status}} ->
      if entry == pid, do: ref
    end)
  end

  defp replace(state, session_id, pid, status) do
    {old, live} =
      Map.split_with(state.live, fn {_ref, {id, _pid, _status}} -> id == session_id end)

    Enum.each(Map.keys(old), &Process.demonitor(&1, [:flush]))
    %{state | live: Map.put(live, Process.monitor(pid), {session_id, pid, status})}
  end
end
