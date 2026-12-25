defmodule Helyx.Hub.RecordFeed do
  @moduledoc false

  alias Helyx.Hub.{Live, Records}
  alias Helyx.Transport.WebSocket.Bounds

  def page, do: Bounds.get("record_page")
  def max_live, do: Bounds.get("record_live")
  def max_pending, do: Bounds.get("record_pending")
  def max_subscribers, do: Bounds.get("record_subscribers")

  @doc "The most records of one reply: the page and the live records beside it."
  def max_reply, do: page() + max_live()

  def init(state),
    do: Map.merge(state, %{records: %{}, asks: %{}, ends: %{}})

  def subscribe(state, user, pid) when is_pid(pid) do
    if map_size(state.records) < max_subscribers() do
      ref = Process.monitor(pid)
      sub = %{pid: pid, user: user, pending: %{}, dropped: false}
      {:ok, %{state | records: Map.put(state.records, ref, sub)}}
    else
      {:error, :busy}
    end
  end

  def down(state, ref), do: %{state | records: Map.delete(state.records, ref)}

  # Exclude in-flight non-default starts and append any live records cut by the page limit.
  def list(%{store: mod, db: db} = state, user) do
    excluded = Live.pending_ids(state)

    with {:ok, newest} <- mod.owned(db, user, page() + 1, excluded),
         {:ok, live} <- mod.rows(db, Live.ids(state), excluded) do
      live_rows =
        live
        |> Enum.filter(&(&1.owner == user))
        |> Enum.uniq_by(& &1.session_id)

      live_ids = MapSet.new(live_rows, & &1.session_id)

      rows =
        (newest ++ live_rows)
        |> Enum.uniq_by(& &1.session_id)
        |> order(state)

      {prefix, _rest} = Enum.split(rows, page())
      prefix_ids = MapSet.new(prefix, & &1.session_id)

      extras =
        Enum.filter(rows, fn row ->
          MapSet.member?(live_ids, row.session_id) and
            not MapSet.member?(prefix_ids, row.session_id)
        end)

      with {:ok, views} <- Records.views(prefix ++ extras, user, state) do
        {:ok, Enum.map(views, &Records.wire/1), length(newest) > page()}
      end
    end
  end

  defp order(rows, state) do
    Enum.sort_by(rows, fn row ->
      {Live.status(state, row.session_id) != "waiting", -row.active_at, row.session_id}
    end)
  end

  def owner(%{records: records}, _session_id) when map_size(records) == 0, do: nil

  def owner(state, session_id) do
    case state.store.access(state.db, session_id) do
      {:ok, %{owner: owner}} -> owner
      _missing_or_failed -> nil
    end
  end

  def flush_pending(state, nil), do: state
  def flush_pending(state, session_id), do: changed(state, session_id, "new")

  def changed(%{records: records} = state, _session_id, _kind) when map_size(records) == 0,
    do: state

  def changed(state, session_id, kind) do
    if Live.pending?(state, session_id), do: state, else: push_changed(state, session_id, kind)
  end

  defp push_changed(state, session_id, kind) do
    case state.store.record(state.db, session_id) do
      {:ok, row} -> push_view(state, row, kind)
      {:error, :not_found} -> state
      _failed -> failed(state)
    end
  end

  defp push_view(state, row, kind) do
    case Records.view(row, row.owner, state) do
      {:ok, view} -> send_row(state, row.owner, change(kind, view))
      _failed -> failed(state)
    end
  end

  def moved(%{records: records} = state, _session_id, _prior_owner) when map_size(records) == 0,
    do: state

  def moved(state, session_id, prior_owner) do
    with {:ok, row} <- state.store.record(state.db, session_id),
         {:ok, view} <- Records.view(row, row.owner, state) do
      state = send_row(state, row.owner, change("changed", view))

      if prior_owner != nil and prior_owner != row.owner,
        do: send_row(state, prior_owner, change("removed", row.session_id)),
        else: state
    else
      _missing_or_failed -> failed(state)
    end
  end

  def removed(%{records: records} = state, _session_id, _owner) when map_size(records) == 0,
    do: state

  def removed(state, _session_id, nil), do: state

  def removed(state, session_id, owner),
    do: send_row(state, owner, change("removed", session_id))

  def refresh(%{records: records} = state, _user) when map_size(records) == 0, do: state

  def refresh(state, user) do
    case list(state, user) do
      {:ok, views, more} ->
        Enum.reduce(state.records, state, fn
          {ref, %{user: ^user}}, state -> send_full(state, ref, views, more)
          {_ref, _other}, state -> state
        end)

      _failed ->
        failed_for(state, user)
    end
  end

  def failed(state) do
    Enum.reduce(state.records, state, fn {ref, _sub}, state -> drop(state, ref) end)
  end

  defp failed_for(state, user) do
    Enum.reduce(state.records, state, fn
      {ref, %{user: ^user}}, state -> drop(state, ref)
      {_ref, _other}, state -> state
    end)
  end

  def ask(state, session_id, ask_id) do
    set = state.asks |> Map.get(session_id, MapSet.new()) |> MapSet.put(ask_id)
    %{state | asks: Map.put(state.asks, session_id, set)}
  end

  def ask_end(state, session_id, ask_id) do
    set = Map.get(state.asks, session_id, MapSet.new()) |> MapSet.delete(ask_id)
    %{state | asks: put_set(state.asks, session_id, set)}
  end

  def clear_asks(state, session_id), do: %{state | asks: Map.delete(state.asks, session_id)}

  def set_asks(state, session_id, ask_ids),
    do: %{state | asks: put_set(state.asks, session_id, MapSet.new(ask_ids))}

  def repaired(state) do
    Enum.reduce(state.records, state, fn {ref, sub}, state ->
      cond do
        sub.dropped -> resend_full(state, ref)
        map_size(sub.pending) > 0 -> flush(state, ref)
        true -> state
      end
    end)
  end

  defp resend_full(state, ref) do
    sub = Map.fetch!(state.records, ref)

    case list(state, sub.user) do
      {:ok, views, more} -> send_full(state, ref, views, more)
      _failed -> state
    end
  end

  defp flush(state, ref) do
    sub = Map.fetch!(state.records, ref)

    Enum.reduce_while(Map.keys(sub.pending), state, fn session_id, state ->
      flush_one(state, ref, session_id)
    end)
  end

  defp flush_one(state, ref, session_id) do
    sub = Map.fetch!(state.records, ref)

    cond do
      not Map.has_key?(sub.pending, session_id) ->
        {:cont, state}

      mailbox(sub.pid) >= max_pending() ->
        {:halt, drop(state, ref)}

      true ->
        state = put_sub(state, ref, %{sub | pending: Map.delete(sub.pending, session_id)})
        {:cont, flush_change(state, ref, sub, session_id)}
    end
  end

  defp flush_change(state, ref, sub, session_id) do
    case current(state, session_id, sub.user) do
      {:ok, change} ->
        send(sub.pid, {:record_change, change})
        state

      :error ->
        drop(state, ref)
    end
  end

  defp current(state, session_id, user) do
    if Live.pending?(state, session_id),
      do: {:ok, change("removed", session_id)},
      else: current_row(state, session_id, user)
  end

  defp current_row(state, session_id, user) do
    case state.store.record(state.db, session_id) do
      {:ok, %{owner: ^user} = row} -> current_view(row, user, state)
      {:ok, _other} -> {:ok, change("removed", session_id)}
      {:error, :not_found} -> {:ok, change("removed", session_id)}
      _failed -> :error
    end
  end

  defp current_view(row, user, state) do
    case Records.view(row, user, state) do
      {:ok, view} -> {:ok, change("changed", view)}
      _failed -> :error
    end
  end

  defp change("removed", session_id), do: %{"kind" => "removed", "session" => session_id}
  defp change(kind, view), do: %{"kind" => kind, "record" => Records.wire(view)}

  defp send_row(state, user, change) do
    id = change_id(change)

    Enum.reduce(state.records, state, fn
      {ref, %{user: ^user}}, state -> send_change(state, ref, id, change)
      {_ref, _other}, state -> state
    end)
  end

  defp change_id(%{"record" => %{"session" => session_id}}), do: session_id
  defp change_id(%{"session" => session_id}), do: session_id

  # Coalesce updates while the subscriber mailbox is non-empty; fall back to full refresh past `max_pending`.
  defp send_change(state, ref, session_id, change) do
    sub = Map.fetch!(state.records, ref)

    cond do
      sub.dropped ->
        state

      Map.has_key?(sub.pending, session_id) ->
        state

      mailbox(sub.pid) >= max_pending() or map_size(sub.pending) >= max_pending() ->
        drop(state, ref)

      mailbox(sub.pid) > 0 ->
        put_sub(state, ref, %{sub | pending: Map.put(sub.pending, session_id, true)})

      true ->
        send(sub.pid, {:record_change, change})
        state
    end
  end

  defp send_full(state, ref, views, more) do
    sub = Map.fetch!(state.records, ref)

    if mailbox(sub.pid) >= max_pending() do
      drop(state, ref)
    else
      send(sub.pid, {:records_full, views, more})
      put_sub(state, ref, %{sub | dropped: false, pending: %{}})
    end
  end

  defp drop(state, ref) do
    sub = Map.fetch!(state.records, ref)
    put_sub(state, ref, %{sub | dropped: true, pending: %{}})
  end

  @spec put_sub(map(), reference(), map()) :: map()
  defp put_sub(state, ref, sub), do: %{state | records: Map.put(state.records, ref, sub)}

  defp mailbox(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> n
      nil -> max_pending()
    end
  end

  defp put_set(sets, session_id, set) do
    if MapSet.size(set) == 0,
      do: Map.delete(sets, session_id),
      else: Map.put(sets, session_id, set)
  end
end
