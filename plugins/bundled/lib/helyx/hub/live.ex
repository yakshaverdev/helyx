defmodule Helyx.Hub.Live do
  @moduledoc false

  alias Helyx.Hub.Rules

  @place_ms 60_000

  def init(state), do: Map.merge(state, %{live: %{}, reserved: %{}, pending: %{}, starters: %{}})

  def reserve(state, user, caller, record?, reserved_id \\ nil) do
    state = release(state, caller)
    places = for {_caller, %{user: ^user} = place} <- state.reserved, do: place

    with :ok <- room(state, user, places),
         :ok <- record_room(state, user, places, record?),
         :ok <- pending_free(state, reserved_id) do
      monitor = Process.monitor(caller)
      timer = Process.send_after(self(), {:place_expired, caller, monitor}, @place_ms)
      session_id = if record?, do: reserved_id || Helyx.Session.Id.new(), else: reserved_id

      place = %{
        user: user,
        record?: record?,
        session_id: session_id,
        monitor: monitor,
        timer: timer
      }

      pending =
        if record? and session_id != nil,
          do: Map.put(state.pending, session_id, caller),
          else: state.pending

      {:ok, %{state | reserved: Map.put(state.reserved, caller, place), pending: pending}}
    end
  end

  defp pending_free(_state, nil), do: :ok

  defp pending_free(%{pending: pending, reserved: reserved} = state, id) do
    in_flight? =
      Map.has_key?(pending, id) or running?(state, id) or
        Enum.any?(reserved, fn {_caller, place} -> place.session_id == id end)

    if in_flight?, do: {:error, :eexist}, else: stored_free(state, id)
  end

  defp stored_free(%{store: mod, db: db}, id) do
    case mod.access(db, id) do
      {:ok, _access} -> {:error, :eexist}
      {:error, :not_found} -> :ok
      {:error, _} = error -> error
    end
  end

  defp room(state, user, places) do
    with {:ok, live} <- live_of(state, user) do
      if live + length(places) < state.max_live, do: :ok, else: {:error, :too_many_sessions}
    end
  end

  def pending?(state, session_id), do: Map.has_key?(Map.get(state, :pending, %{}), session_id)

  def pending_ids(state), do: state |> Map.get(:pending, %{}) |> Map.keys()

  def reserved_id(state, caller) do
    case Map.get(state.reserved, caller) do
      %{session_id: id} -> id
      nil -> nil
    end
  end

  def pending_for(state, caller) do
    case Map.get(state.reserved, caller) do
      %{record?: true, session_id: id} -> id
      _other -> nil
    end
  end

  def pending_for(state, caller, monitor) do
    case Map.get(state.reserved, caller) do
      %{record?: true, monitor: ^monitor, session_id: id} -> id
      _other -> nil
    end
  end

  defp record_room(_state, _user, _places, false), do: :ok

  defp record_room(%{store: mod, db: db}, user, places, true) do
    with {:ok, n} <- mod.count_records(db, user) do
      if n + Enum.count(places, & &1.record?) < Rules.max_records(),
        do: :ok,
        else: {:error, :too_many_records}
    end
  end

  defp live_of(%{live: live, pending: pending, store: mod, db: db}, user) do
    ids = for {_ref, {id, _pid, _status}} <- live, not Map.has_key?(pending, id), do: id

    with {:ok, rows} <- mod.records(db, ids) do
      {:ok, Enum.count(ids, &match?(%{owner: ^user}, Map.get(rows, &1)))}
    end
  end

  # Preserve status if a `Live` notice arrived before `started/5`.
  def started(state, caller, session_id, pid, user) when is_pid(pid) do
    status = status_of(state, pid) || "idle"
    state = state |> release(caller) |> watch(session_id, pid, status)

    %{
      state
      | pending: drop_pending(state.pending, session_id, caller),
        starters: Map.put(state.starters, session_id, user)
    }
  end

  def started(state, caller, session_id, nil, _user) do
    state = release(state, caller)
    %{state | pending: drop_pending(state.pending, session_id, caller)}
  end

  defp status_of(%{live: live}, pid) do
    Enum.find_value(live, fn {_ref, {_id, entry, status}} ->
      if entry == pid, do: status
    end)
  end

  def starter(state, session_id), do: Map.get(state.starters, session_id)

  def release(state, caller) do
    case Map.pop(state.reserved, caller) do
      {nil, _reserved} ->
        state

      {place, reserved} ->
        Process.demonitor(place.monitor, [:flush])
        Process.cancel_timer(place.timer)

        %{
          state
          | reserved: reserved,
            pending: drop_pending(state.pending, place.session_id, caller)
        }
    end
  end

  defp drop_pending(pending, nil, _caller), do: pending

  defp drop_pending(pending, session_id, caller) do
    case Map.fetch(pending, session_id) do
      {:ok, ^caller} -> Map.delete(pending, session_id)
      _other -> pending
    end
  end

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

  def down(state, ref, pid) do
    case Map.pop(state.live, ref) do
      {nil, _live} ->
        expired(state, pid, ref)

      {{id, _pid, _status}, live} ->
        %{state | live: live, starters: Map.delete(state.starters, id)}
    end
  end

  def expired(state, caller, monitor) do
    case state.reserved do
      %{^caller => %{monitor: ^monitor}} -> release(state, caller)
      _ -> state
    end
  end

  # Reject notices from old pids so a stale process cannot overwrite or clear the current entry.
  def stale?(%{core: core}, session_id, pid) do
    case Helyx.Session.pid(%Helyx.Session{id: session_id, core: core}) do
      nil -> false
      current -> current != pid
    end
  end

  def replaces?(%{live: live}, session_id, pid),
    do: Enum.any?(live, fn {_ref, {id, entry, _status}} -> id == session_id and entry != pid end)

  # Replace an old pid entry (dropping its starter) or update status in place for the same pid.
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

    %{
      state
      | live: Map.put(live, Process.monitor(pid), {session_id, pid, status}),
        starters: Map.delete(state.starters, session_id)
    }
  end
end
