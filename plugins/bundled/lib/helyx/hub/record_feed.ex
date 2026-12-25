defmodule Helyx.Hub.RecordFeed do
  @moduledoc false

  use GenServer

  require Logger

  alias Helyx.Hub
  alias Helyx.Hub.{Live, Records}
  alias Helyx.Hub.Store.SQLite
  alias Helyx.Transport.WebSocket.Bounds

  @seen_ms 1_000
  @repair_ms 1_000
  @rewatch_ms 100
  @admission 1_024
  @shutdown_ms 5_000
  @feed_events [:ask, :ask_end, :message_end, :turn_end]
  @feed_keys [:live | @feed_events]

  def page, do: Bounds.get("record_page")
  def max_live, do: Bounds.get("record_live")
  def max_pending, do: Bounds.get("record_pending")
  def max_subscribers, do: Bounds.get("record_subscribers")

  @doc "The most records of one reply: the page and the live records beside it."
  def max_reply, do: page() + max_live()

  def child_spec(config) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [config]},
      shutdown: @shutdown_ms
    }
  end

  def start_link(config) do
    GenServer.start_link(__MODULE__, config)
  end

  # -- Client API --

  def subscribe_client(feed, pid, until \\ :infinity) when is_pid(pid),
    do: bounded_call(feed, {:subscribe, pid}, until)

  def overlay(feed, session_ids, until \\ :infinity) when is_list(session_ids) do
    bounded_call(feed, {:overlay, session_ids}, until)
  end

  def update(feed, session_id, changes, until \\ :infinity) do
    bounded_call(feed, {:update, session_id, changes}, until)
  end

  def organize(feed, session_id, action, until \\ :infinity) do
    bounded_call(feed, {:organize, session_id, action}, until)
  end

  def delete(feed, session_id, until \\ :infinity) do
    bounded_call(feed, {:delete, session_id}, until)
  end

  def set_thread_of(feed, session_id, thread_of, until \\ :infinity) do
    bounded_call(feed, {:set_thread_of, session_id, thread_of}, until)
  end

  def project_delete(feed, project_id, until \\ :infinity) do
    bounded_call(feed, {:project_delete, project_id}, until)
  end

  def notify_changed(config, session_id, kind \\ "changed", until \\ :infinity) do
    notify(config, {:changed, session_id, kind}, until)
  end

  def notify_removed(config, session_id, until \\ :infinity) do
    notify(config, {:removed, session_id}, until)
  end

  defp notify(config, request, until) do
    case bounded_call(Hub.record_feed(config.hub), request, until) do
      :ok -> :ok
      _error -> mark_dirty(config)
    end
  catch
    :exit, _reason -> mark_dirty(config)
  end

  defp mark_dirty(%{feed_dirty: ref}) do
    :atomics.add(ref, 1, 1)
    :ok
  end

  defp mark_dirty(_config), do: :ok

  def running?(feed, session_id) do
    GenServer.call(feed, {:running?, session_id})
  end

  def repair(feed), do: send(feed, :repair)

  defp bounded_call(feed, request, until) do
    pid =
      case feed do
        p when is_pid(p) -> p
        other -> GenServer.whereis(other)
      end || exit({:noproc, {__MODULE__, :bounded_call, [feed, request]}})

    now = System.monotonic_time(:millisecond)
    deadline = Hub.deadline(until)

    case Process.info(pid, :message_queue_len) do
      _ when deadline <= now -> {:error, :timeout}
      {:message_queue_len, n} when n >= @admission -> {:error, :busy}
      _ -> GenServer.call(pid, {:feed, deadline, request}, Hub.call_timeout(deadline))
    end
  end

  # -- GenServer callbacks --

  @impl true
  def init(config) do
    Process.set_label({__MODULE__, config.core})
    Process.flag(:trap_exit, true)

    state =
      config
      |> Map.merge(%{
        feed: nil,
        feed_dropped: 0,
        feed_dirty_seen: dirty_count(config),
        feed_ref: nil,
        feed_timer: nil,
        repair_timer: nil
      })
      |> Live.init()
      |> init_state()
      |> watch_feed()

    {:ok, state, {:continue, :live}}
  end

  @impl true
  def handle_continue(:live, state) do
    {:noreply, run_repair(state)}
  end

  @impl true
  def handle_call({:running?, session_id}, _from, state) do
    {:reply, Live.running?(state, session_id), state}
  end

  def handle_call({:feed, deadline, request}, _from, state) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:noreply, state}
    else
      {reply, state} = serve(request, deadline, state)
      {:reply, reply, state}
    end
  end

  defp serve({:subscribe, pid}, _deadline, state) do
    with {:ok, views, more} <- list(state),
         {:ok, state} <- subscribe(state, pid) do
      {{:ok, %{"records" => views, "more" => more}, self()}, state}
    else
      error -> {error, state}
    end
  end

  defp serve({:overlay, session_ids}, _deadline, state) do
    overlay =
      Map.new(session_ids, fn id ->
        {id, %{status: Live.status(state, id), ends: Map.get(state.ends, id)}}
      end)

    {{:ok, overlay}, state}
  end

  defp serve({:update, session_id, changes}, deadline, state) do
    case SQLite.update_record(state.db, session_id, changes, deadline) do
      :ok -> reply_with_view(state, session_id)
      {:error, :not_found} -> {{:error, :session_not_found}, state}
      {:error, :timeout} = error -> {error, failed(state)}
      error -> {error, state}
    end
  end

  defp serve({:organize, session_id, {:mark_read, seq}}, deadline, state) do
    changes = Records.mark_read_changes(state, session_id, seq)

    case SQLite.organize_record(state.db, session_id, changes, deadline) do
      :ok -> state |> Records.mark_read_synced(session_id) |> reply_with_view(session_id)
      {:error, :not_found} -> {{:error, :session_not_found}, state}
      {:error, :timeout} = error -> {error, failed(state)}
      error -> {error, state}
    end
  end

  defp serve({:organize, session_id, action}, deadline, state) do
    changes = Records.organize_changes(action)

    case SQLite.organize_record(state.db, session_id, changes, deadline) do
      :ok -> reply_with_view(state, session_id)
      {:error, :not_found} -> {{:error, :session_not_found}, state}
      {:error, :timeout} = error -> {error, failed(state)}
      error -> {error, state}
    end
  end

  defp serve({:delete, session_id}, deadline, state) do
    case SQLite.delete_record(state.db, session_id, deadline) do
      :ok -> {:ok, changed(state, session_id, "changed")}
      {:error, :not_found} -> {{:error, :session_not_found}, state}
      {:error, :timeout} = error -> {error, failed(state)}
      error -> {error, state}
    end
  end

  defp serve({:set_thread_of, session_id, thread_of}, deadline, state) do
    case SQLite.set_thread_of(state.db, session_id, thread_of, deadline) do
      :ok -> {:ok, changed(state, session_id, "changed")}
      {:error, :not_found} -> {{:error, :session_not_found}, state}
      {:error, :timeout} = error -> {error, failed(state)}
      error -> {error, state}
    end
  end

  defp serve({:project_delete, project_id}, deadline, state) do
    case SQLite.delete_project(state.db, project_id, deadline) do
      :ok -> {:ok, refresh(state)}
      {:error, :not_found} -> {{:error, :unknown_project}, state}
      {:error, :timeout} = error -> {error, failed(state)}
      error -> {error, state}
    end
  end

  defp serve({:changed, session_id, kind}, _deadline, state),
    do: {:ok, changed(state, session_id, kind)}

  defp serve({:removed, session_id}, _deadline, state),
    do: {:ok, removed(state, session_id)}

  @impl true
  def handle_info({:helyx_feed, pid, %Helyx.Sessions.Live{} = live}, state),
    do: {:noreply, state |> new_process(live.id, pid) |> seen(live, pid)}

  def handle_info({:helyx_feed, pid, %Helyx.Sessions.Sync{} = sync}, state) do
    %Helyx.Sessions.Sync{live: live, asks: asks} = sync

    if Live.stale?(state, live.id, pid),
      do: {:noreply, state},
      else: {:noreply, state |> set_asks(live.id, asks) |> seen(live, pid)}
  end

  # Drop asks for sessions not in the live set; Sync delivers their open asks on entry.
  def handle_info({:helyx_feed, _pid, %Helyx.Event{type: type} = event}, state)
      when type in [:ask, :ask_end] do
    %Helyx.Event{session_id: id, data: %{ask_id: ask_id}} = event

    if Live.running?(state, id),
      do: {:noreply, state |> apply_ask(type, id, ask_id) |> changed(id, "changed")},
      else: {:noreply, state}
  end

  def handle_info(
        {:helyx_feed, _pid,
         %Helyx.Event{
           type: :message_end,
           session_id: id,
           data: %{message: %Helyx.Message{role: :user}}
         }},
        state
      ) do
    if Live.running?(state, id),
      do: {:noreply, changed(state, id, "changed")},
      else: {:noreply, state}
  end

  def handle_info({:helyx_feed, _pid, %Helyx.Event{type: :turn_end} = event}, state) do
    %Helyx.Event{session_id: id, instance_id: instance_id, seq: seq} = event

    if Live.running?(state, id) do
      deadline = System.monotonic_time(:millisecond) + @seen_ms

      {:noreply,
       state
       |> Records.turn_end(id, instance_id, seq, deadline)
       |> changed(id, "changed")}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{feed_ref: ref} = state) do
    {:noreply, feed_lost(%{state | feed_ref: nil, feed: nil}, reason)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    id = Live.watched(state, ref)
    state = Live.down(state, ref)

    state =
      case id do
        nil -> state
        id -> state |> clear_asks(id) |> changed(id, "changed")
      end

    {:noreply, down(state, ref)}
  end

  def handle_info(:rewatch_feed, %{feed_ref: nil} = state),
    do: {:noreply, watch_feed(%{state | feed_timer: nil})}

  def handle_info(:rewatch_feed, state), do: {:noreply, state}

  # Registry.register links this process to the partition worker; re-watch if that partition died.
  def handle_info({:EXIT, _pid, reason}, state) do
    if state.feed_ref != nil and not watching_feed?(state.core) do
      {:noreply, feed_lost(state, reason)}
    else
      {:noreply, state}
    end
  end

  def handle_info(:repair, state), do: {:noreply, run_repair(state)}
  def handle_info(_message, state), do: {:noreply, state}

  # -- Feed repair & watch --

  defp run_repair(state) do
    if state.repair_timer, do: Process.cancel_timer(state.repair_timer)
    state = state |> synced() |> flush_dirty() |> repaired()
    %{state | repair_timer: next_repair()}
  end

  defp flush_dirty(%{feed_dirty: ref, feed_dirty_seen: seen} = state) do
    dirty = :atomics.get(ref, 1)

    if dirty > seen,
      do: %{state | feed_dirty_seen: dirty} |> failed(),
      else: state
  end

  defp flush_dirty(state), do: state

  defp dirty_count(%{feed_dirty: ref}), do: :atomics.get(ref, 1)
  defp dirty_count(_config), do: 0

  defp next_repair do
    if Application.get_env(:helyx_plugins, :hub_poll_timer) != false,
      do: Process.send_after(self(), :repair, @repair_ms)
  end

  # Store count before syncing so drops during the sync trigger another repair next poll.
  defp synced(%{feed: nil} = state), do: state

  defp synced(state) do
    dropped = Helyx.Sessions.dropped(state.feed)

    if dropped > state.feed_dropped do
      state = %{state | feed_dropped: dropped}

      case sync_feed(state.core) do
        :ok -> state
        :error -> feed_lost(state, :not_watching)
      end
    else
      state
    end
  end

  defp feed_lost(state, reason) do
    Logger.warning("hub feed lost (#{inspect(reason)}); re-watching")
    watch_feed(state)
  end

  # Monitor before watching so a feed_registry restart right after register still delivers :DOWN.
  defp watch_feed(state) do
    if state.feed_timer, do: Process.cancel_timer(state.feed_timer)
    if state.feed_ref, do: Process.demonitor(state.feed_ref, [:flush])

    case Process.whereis(Helyx.Core.feed_registry(state.core)) do
      pid when is_pid(pid) ->
        ref = Process.monitor(pid)

        case register_feed(state.core) do
          {:ok, dropped} ->
            # Refresh subscribers after re-watch; `Sync` updates live sessions and asks next.
            %{state | feed: dropped, feed_dropped: 0, feed_ref: ref, feed_timer: nil}
            |> failed()
            |> repaired()

          :error ->
            Process.demonitor(ref, [:flush])
            schedule_rewatch(state)
        end

      nil ->
        schedule_rewatch(state)
    end
  end

  defp register_feed(core) do
    with {:ok, dropped} <- Helyx.Sessions.watch(core, @feed_events),
         :ok <- Helyx.Sessions.sync(core),
         true <- watching_feed?(core) do
      {:ok, dropped}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp sync_feed(core) do
    if watching_feed?(core) and Helyx.Sessions.sync(core) == :ok, do: :ok, else: :error
  rescue
    ArgumentError -> :error
  end

  defp watching_feed?(core) do
    keys = Registry.keys(Helyx.Core.feed_registry(core), self())
    Enum.all?(@feed_keys, &(&1 in keys))
  rescue
    ArgumentError -> false
  end

  defp schedule_rewatch(state) do
    timer = Process.send_after(self(), :rewatch_feed, @rewatch_ms)
    %{state | feed: nil, feed_ref: nil, feed_timer: timer}
  end

  defp seen(state, %Helyx.Sessions.Live{} = live, pid) do
    if Live.stale?(state, live.id, pid) do
      state
    else
      kind = if Live.running?(state, live.id), do: "changed", else: "new"
      state = Live.watch(state, live.id, pid, Atom.to_string(live.status))
      changed(state, live.id, kind)
    end
  end

  defp new_process(state, id, pid) do
    if Live.replaces?(state, id, pid) and not Live.stale?(state, id, pid),
      do: clear_asks(state, id),
      else: state
  end

  defp apply_ask(state, :ask, id, ask_id), do: ask(state, id, ask_id)
  defp apply_ask(state, :ask_end, id, ask_id), do: ask_end(state, id, ask_id)

  # -- Pure state transitions (also used by unit tests) --

  @doc false
  def init_state(state), do: Map.merge(state, %{records: %{}, asks: %{}, ends: %{}})

  @doc false
  def subscribe(state, pid) when is_pid(pid) do
    if map_size(state.records) < max_subscribers() do
      ref = Process.monitor(pid)
      sub = %{pid: pid, pending: %{}, dropped: false}
      {:ok, %{state | records: Map.put(state.records, ref, sub)}}
    else
      {:error, :busy}
    end
  end

  @doc false
  def down(state, ref), do: %{state | records: Map.delete(state.records, ref)}

  # Append any live records cut by the page limit, reading rows and labels in one snapshot.
  @doc false
  def list(%{db: db} = state) do
    SQLite.Query.read_transaction(db, &do_list(&1, state))
  end

  defp do_list(conn, state) do
    with {:ok, newest} <- SQLite.owned(conn, page() + 1),
         {:ok, live} <- SQLite.rows(conn, Live.ids(state)),
         rows = combine_rows(newest, live, state),
         {:ok, views} <- Records.views_for_state(rows, conn, state) do
      {:ok, Enum.map(views, &Records.wire/1), length(newest) > page()}
    end
  end

  defp combine_rows(newest, live, state) do
    live_rows = Enum.uniq_by(live, & &1.session_id)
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

    prefix ++ extras
  end

  defp reply_with_view(state, session_id) do
    case read_view(state, session_id) do
      {:ok, view} ->
        state =
          if map_size(state.records) > 0,
            do: send_row(state, change("changed", view)),
            else: state

        {{:ok, view}, state}

      {:error, :not_found} ->
        {{:error, :session_not_found}, state}

      {:error, _} = error ->
        {error, failed(state)}
    end
  end

  defp order(rows, state) do
    Enum.sort_by(rows, fn row ->
      {Live.status(state, row.session_id) != "waiting", -row.active_at, row.session_id}
    end)
  end

  @doc false
  def changed(%{records: records} = state, _session_id, _kind) when map_size(records) == 0,
    do: state

  def changed(state, session_id, kind) do
    case read_view(state, session_id) do
      {:ok, view} -> send_row(state, change(kind, view))
      {:error, :not_found} -> state
      _failed -> failed(state)
    end
  end

  defp read_view(%{db: db} = state, session_id) do
    SQLite.Query.read_transaction(db, fn conn ->
      with {:ok, row} <- SQLite.record(conn, session_id),
           {:ok, [view]} <- Records.views_for_state([row], conn, state) do
        {:ok, view}
      end
    end)
  end

  @doc false
  def removed(%{records: records} = state, _session_id) when map_size(records) == 0, do: state
  def removed(state, session_id), do: send_row(state, change("removed", session_id))

  @doc false
  def refresh(%{records: records} = state) when map_size(records) == 0, do: state

  def refresh(state) do
    case list(state) do
      {:ok, views, more} ->
        Enum.reduce(state.records, state, fn {ref, _sub}, state ->
          send_full(state, ref, views, more)
        end)

      _failed ->
        failed(state)
    end
  end

  @doc false
  def failed(state) do
    Enum.reduce(state.records, state, fn {ref, _sub}, state -> drop(state, ref) end)
  end

  @doc false
  def ask(state, session_id, ask_id) do
    set = state.asks |> Map.get(session_id, MapSet.new()) |> MapSet.put(ask_id)
    %{state | asks: Map.put(state.asks, session_id, set)}
  end

  @doc false
  def ask_end(state, session_id, ask_id) do
    set = Map.get(state.asks, session_id, MapSet.new()) |> MapSet.delete(ask_id)
    %{state | asks: put_set(state.asks, session_id, set)}
  end

  @doc false
  def clear_asks(state, session_id), do: %{state | asks: Map.delete(state.asks, session_id)}

  @doc false
  def set_asks(state, session_id, ask_ids),
    do: %{state | asks: put_set(state.asks, session_id, MapSet.new(ask_ids))}

  @doc false
  def repaired(state) do
    snapshot = if Enum.any?(state.records, fn {_ref, sub} -> sub.dropped end), do: list(state)

    Enum.reduce(state.records, state, fn {ref, sub}, state ->
      cond do
        sub.dropped -> resend_full(state, ref, snapshot)
        map_size(sub.pending) > 0 -> flush(state, ref)
        true -> state
      end
    end)
  end

  defp resend_full(state, ref, {:ok, views, more}), do: send_full(state, ref, views, more)
  defp resend_full(state, _ref, _failed), do: state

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
    case current_row(state, session_id) do
      {:ok, change} ->
        send(sub.pid, {:record_change, change})
        state

      :error ->
        drop(state, ref)
    end
  end

  defp current_row(state, session_id) do
    case read_view(state, session_id) do
      {:ok, view} -> {:ok, change("changed", view)}
      {:error, :not_found} -> {:ok, change("removed", session_id)}
      _failed -> :error
    end
  end

  defp change("removed", session_id), do: %{"kind" => "removed", "session" => session_id}
  defp change(kind, view), do: %{"kind" => kind, "record" => Records.wire(view)}

  defp send_row(state, change) do
    id = change_id(change)

    Enum.reduce(state.records, state, fn {ref, _sub}, state ->
      send_change(state, ref, id, change)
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
      put_sub(state, ref, %{sub | pending: %{}, dropped: false})
    end
  end

  defp drop(state, ref) do
    sub = Map.fetch!(state.records, ref)
    put_sub(state, ref, %{sub | pending: %{}, dropped: true})
  end

  defp put_sub(state, ref, sub), do: %{state | records: Map.put(state.records, ref, sub)}

  defp put_set(asks, session_id, set) do
    if MapSet.size(set) == 0,
      do: Map.delete(asks, session_id),
      else: Map.put(asks, session_id, set)
  end

  defp mailbox(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> n
      nil -> max_pending()
    end
  end
end
