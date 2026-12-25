defmodule Helyx.Hub.Server do
  @moduledoc false

  use GenServer

  require Logger

  alias Helyx.Hub.{Live, RecordFeed, Records, Schedules, Subscriptions, Wake, Webhook}

  @seen_ms 1_000
  @feed_events [:ask, :ask_end, :message_end, :turn_end]
  @feed_keys [:live | @feed_events]
  @rewatch_ms 100

  @impl true
  def init(config) do
    Process.set_label({__MODULE__, config.core})
    Process.flag(:trap_exit, true)

    with {:ok, store} <- config.store.open(path: config.path) do
      case config.store.sync_sessions(store) do
        :ok ->
          state =
            Map.merge(config, %{
              db: store,
              feed: nil,
              feed_dropped: 0,
              feed_ref: nil,
              feed_timer: nil
            })
            |> Live.init()
            |> Wake.init()
            |> RecordFeed.init()
            |> watch_feed()

          {:ok, state, {:continue, :live}}

        {:error, _} = error ->
          config.store.close(store)
          error
      end
    end
  end

  @impl true
  def handle_continue(:live, state) do
    {:noreply, poll(state)}
  end

  defp poll(state), do: state |> synced() |> RecordFeed.repaired() |> Wake.poll()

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
            |> RecordFeed.failed()
            |> RecordFeed.repaired()

          :error ->
            Process.demonitor(ref, [:flush])
            schedule_rewatch(state)
        end

      nil ->
        schedule_rewatch(state)
    end
  end

  defp register_feed(core) do
    # Watch before sync so sessions starting during sync are not missed.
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
      RecordFeed.changed(state, live.id, kind)
    end
  end

  @impl true
  def handle_call({:hub, deadline, request}, {caller, _tag}, state) do
    # Drop calls past their deadline; the caller has already timed out.
    if System.monotonic_time(:millisecond) >= deadline do
      {:noreply, state}
    else
      {reply, state} = serve(request, caller, deadline, state)
      {:reply, reply, state}
    end
  end

  defp serve({:thread, id, thread_of}, _caller, deadline, %{store: mod, db: db} = state) do
    reply =
      case mod.set_thread_of(db, id, thread_of, deadline) do
        {:error, :not_found} -> {:error, :session_not_found}
        other -> other
      end

    state = if reply == :ok, do: RecordFeed.changed(state, id, "changed"), else: state
    {reply, state}
  end

  defp serve({:record_delete, id} = request, _caller, deadline, state) do
    reply = Records.handle(request, deadline, state)
    {reply, if(reply == :ok, do: RecordFeed.changed(state, id, "changed"), else: state)}
  end

  defp serve({:record_update, id, _changes} = request, _caller, deadline, state) do
    reply = Records.handle(request, deadline, state)

    {reply,
     if(match?({:ok, _}, reply), do: RecordFeed.changed(state, id, "changed"), else: state)}
  end

  defp serve({:record_organize, id, action} = request, _caller, deadline, state) do
    reply = Records.handle(request, deadline, state)

    state =
      if match?({:ok, _}, reply) do
        state
        |> Records.mark_read_synced(id, action)
        |> RecordFeed.changed(id, "changed")
      else
        state
      end

    {reply, state}
  end

  defp serve({:project_delete, _project} = request, _caller, deadline, state) do
    reply = Records.handle(request, deadline, state)
    {reply, if(reply == :ok, do: RecordFeed.refresh(state), else: state)}
  end

  defp serve({:records_subscribe, pid}, _caller, _deadline, state) do
    with {:ok, views, more} <- RecordFeed.list(state),
         {:ok, state} <- RecordFeed.subscribe(state, pid) do
      {{:ok, %{"records" => views, "more" => more}}, state}
    else
      error -> {error, state}
    end
  end

  defp serve(request, _caller, deadline, state)
       when elem(request, 0) in [:schedule_list, :schedule_create],
       do: {Schedules.handle(request, deadline, state), state}

  defp serve(request, _caller, deadline, state)
       when elem(request, 0) in [:subscription_list, :subscription_create],
       do: {Subscriptions.handle(request, deadline, state), state}

  defp serve({:schedule_delete, id} = request, _caller, deadline, state),
    do: deleted(Schedules.handle(request, deadline, state), :schedule, id, state)

  defp serve({:subscription_delete, id} = request, _caller, deadline, state),
    do: deleted(Subscriptions.handle(request, deadline, state), :subscription, id, state)

  defp serve({:wake_gone, row}, caller, deadline, %{store: mod, db: db} = state) do
    {reply, state} = Wake.serve({:wake_refused, row}, caller, deadline, state)
    _ = mod.delete_record(db, row.session_id, deadline)
    {reply, RecordFeed.removed(state, row.session_id)}
  end

  defp serve({:wake_outcome, row, :delivered} = request, caller, deadline, state) do
    {reply, state} = Wake.serve(request, caller, deadline, state)

    {reply,
     if(reply == :ok, do: RecordFeed.changed(state, row.session_id, "changed"), else: state)}
  end

  defp serve(request, caller, deadline, state)
       when elem(request, 0) in [
              :wake_place,
              :wake_reload,
              :wake_retry,
              :wake_refused,
              :wake_decide,
              :wake_outcome
            ],
       do: Wake.serve(request, caller, deadline, state)

  defp serve({:webhook, id, signature, body}, _caller, deadline, state),
    do: {Webhook.accept(id, signature, body, deadline, state), state}

  defp serve(request, _caller, deadline, state), do: {handle(request, deadline, state), state}

  defp deleted(:ok, key, id, state), do: {:ok, Wake.kill(state, &(Map.fetch!(&1, key) == id))}
  defp deleted(error, _key, _id, state), do: {error, state}

  @impl true
  def handle_info({:helyx_feed, pid, %Helyx.Sessions.Live{} = live}, state),
    do: {:noreply, state |> new_process(live.id, pid) |> seen(live, pid)}

  def handle_info({:helyx_feed, pid, %Helyx.Sessions.Sync{} = sync}, state) do
    %Helyx.Sessions.Sync{live: live, asks: asks} = sync

    if Live.stale?(state, live.id, pid),
      do: {:noreply, state},
      else: {:noreply, state |> RecordFeed.set_asks(live.id, asks) |> seen(live, pid)}
  end

  # Drop asks for sessions not in the live set; Sync delivers their open asks on entry.
  def handle_info({:helyx_feed, _pid, %Helyx.Event{type: type} = event}, state)
      when type in [:ask, :ask_end] do
    %Helyx.Event{session_id: id, data: %{ask_id: ask_id}} = event

    if Live.running?(state, id),
      do: {:noreply, state |> ask(type, id, ask_id) |> RecordFeed.changed(id, "changed")},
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
      do: {:noreply, RecordFeed.changed(state, id, "changed")},
      else: {:noreply, state}
  end

  def handle_info({:helyx_feed, _pid, %Helyx.Event{type: :turn_end} = event}, state) do
    %Helyx.Event{session_id: id, instance_id: instance_id, seq: seq} = event

    if Live.running?(state, id) do
      deadline = System.monotonic_time(:millisecond) + @seen_ms

      {:noreply,
       state
       |> Records.turn_end(id, instance_id, seq, deadline)
       |> RecordFeed.changed(id, "changed")}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{feed_ref: ref} = state) do
    {:noreply, feed_lost(%{state | feed_ref: nil, feed: nil}, reason)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    id = Live.watched(state, ref)
    state = state |> Live.down(ref) |> Wake.ended(ref)

    state =
      case id do
        nil ->
          state

        id ->
          state
          |> RecordFeed.clear_asks(id)
          |> RecordFeed.changed(id, "changed")
      end

    {:noreply, RecordFeed.down(state, ref)}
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

  def handle_info(:wake_poll, state), do: {:noreply, poll(state)}
  def handle_info({:wake_kill, ref}, state), do: {:noreply, Wake.expired(state, ref)}

  def handle_info({ref, _result}, state) when is_reference(ref),
    do: {:noreply, Wake.ended(state, ref)}

  # Ignore unexpected messages; crashing would lose the live set.
  def handle_info(_message, state), do: {:noreply, state}

  defp new_process(state, id, pid) do
    if Live.replaces?(state, id, pid) and not Live.stale?(state, id, pid),
      do: RecordFeed.clear_asks(state, id),
      else: state
  end

  defp ask(state, :ask, id, ask_id), do: RecordFeed.ask(state, id, ask_id)
  defp ask(state, :ask_end, id, ask_id), do: RecordFeed.ask_end(state, id, ask_id)

  @impl true
  def terminate(_reason, state) do
    Wake.stop(state)
    state.store.close(state.db)
  end

  defp handle(:peers, _deadline, %{store: mod, db: db}), do: mod.peers(db)

  defp handle({:put_peer, peer, max}, deadline, %{store: mod, db: db}),
    do: mod.put_peer(db, peer, max, deadline)

  defp handle({:peer, kind, name}, _deadline, %{store: mod, db: db}),
    do: mod.peer(db, kind, name)

  defp handle({:revoke_peer, kind, name}, deadline, %{store: mod, db: db}),
    do: mod.delete_peer(db, kind, name, deadline)

  defp handle({:session_exists, id}, _deadline, %{store: mod, db: db}),
    do: mod.exists?(db, id)

  defp handle(:authority, _deadline, state),
    do: {:ok, %{core: state.core, dir: state.sessions_dir, server_token: state.server_token}}

  defp handle(request, deadline, state), do: Records.handle(request, deadline, state)
end
