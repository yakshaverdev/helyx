defmodule Helyx.Hub.Server do
  @moduledoc false

  use GenServer

  require Logger

  alias Helyx.Hub.{
    Connections,
    Live,
    RecordFeed,
    Records,
    Rules,
    Schedules,
    Subscriptions,
    Wake,
    Webhook
  }

  @seen_ms 1_000
  @max_users 64
  @max_tokens 16
  @feed_events [:ask, :ask_end, :message_end, :turn_end]
  @feed_keys [:live | @feed_events]
  @rewatch_ms 100

  @impl true
  def init(config) do
    Process.set_label({__MODULE__, config.core})
    Process.flag(:trap_exit, true)

    with {:ok, store} <- config.store.open(path: config.path) do
      with {:ok, owner_id} <- default_owner(config.store, store, config.default_owner),
           :ok <- config.store.sync_sessions(store, owner_id) do
        state =
          Map.merge(config, %{
            db: store,
            default_owner_id: owner_id,
            feed: nil,
            feed_dropped: 0,
            feed_ref: nil,
            feed_timer: nil
          })
          |> Live.init()
          |> Connections.init()
          |> Wake.init()
          |> RecordFeed.init()
          |> watch_feed()

        {:ok, state, {:continue, :live}}
      else
        {:error, _} = error ->
          config.store.close(store)
          error
      end
    end
  end

  defp default_owner(mod, store, name) do
    with {:ok, users} <- mod.users(store) do
      case Enum.find(users, &(&1.name == name)) do
        %{id: id} -> {:ok, id}
        nil -> insert_user(mod, store, name, :infinity)
      end
    end
  end

  defp insert_user(mod, store, name, deadline) do
    user = %{id: Schedules.new_id(), name: name, created_at: System.os_time(:second)}

    case mod.add_user(store, user, @max_users, deadline) do
      :ok -> {:ok, user.id}
      {:error, :name_taken} -> {:error, :invalid_name}
      {:error, _} = error -> error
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

  defp serve({:start, auth, cwd_bytes}, caller, deadline, state),
    do: serve({:start, auth, cwd_bytes, nil}, caller, deadline, state)

  defp serve({:start, auth, cwd_bytes, reserved_id}, caller, deadline, state) do
    record? = auth.user != state.default_owner_id

    with :ok <- Rules.handle({:start, auth, cwd_bytes}, deadline, state),
         {:ok, state} <- Live.reserve(state, auth.user, caller, record?, reserved_id) do
      reply = if record?, do: {:ok, Live.reserved_id(state, caller)}, else: :ok
      {reply, state}
    else
      error -> {error, state}
    end
  end

  # Reserve slot before returning so cap rejections mutate nothing.
  defp serve({:resume, auth, id, running?}, caller, deadline, state) do
    with :ok <- Rules.handle({:session, auth, :resume, id}, deadline, state),
         {:ok, state} <- place(state, auth.user, caller, id, running?) do
      {:ok, RecordFeed.changed(state, id, "changed")}
    else
      error -> {error, state}
    end
  end

  defp serve({:newest, auth, _cwd} = request, caller, deadline, state) do
    case Records.handle(request, deadline, state) do
      {:ok, id} -> newest_place(auth, id, caller, state)
      error -> {error, state}
    end
  end

  defp serve({:started, auth, start, pid}, caller, deadline, state) do
    was_pending? = Live.pending?(state, start.session_id)

    prior_access =
      if was_pending?, do: {:ok, :missing}, else: Rules.access(start.session_id, state)

    prior_owner = access_owner(prior_access)
    reply = Rules.handle({:started, auth, start}, deadline, state)
    state = Live.started(state, caller, start.session_id, pid, auth.user)

    state =
      if reply == :ok or reply == {:error, :failed},
        do: lost_readers(prior_access, auth.user, start.session_id, state),
        else: state

    state = started_change(reply, state, auth.user, start.session_id, prior_owner)

    {reply, state}
  end

  defp serve({:resumed, auth, id, pid}, caller, deadline, state) do
    reply = Rules.handle({:credential, auth}, deadline, state)
    {reply, Live.started(state, caller, id, pid, auth.user)}
  end

  defp serve({:actor, id}, _caller, deadline, state),
    do: {Rules.handle({:actor, id, Live.starter(state, id)}, deadline, state), state}

  defp serve({:actor_auth, id, token}, _caller, deadline, state) do
    reply =
      with {:ok, user} <- Rules.handle({:actor, id, Live.starter(state, id)}, deadline, state),
           :ok <- Rules.credential(%{user: user, token: token}, state) do
        {:ok, %{user: user, token: token}}
      else
        :revoked -> {:error, :session_not_found}
        error -> error
      end

    {reply, state}
  end

  defp serve(:release, caller, _deadline, state) do
    released_id = Live.pending_for(state, caller)
    {:ok, state |> Live.release(caller) |> RecordFeed.flush_pending(released_id)}
  end

  defp serve({:hello, token_id, connection}, _caller, deadline, state) do
    case Rules.handle({:hello, token_id}, deadline, state) do
      {:ok, found} = reply -> {reply, Connections.add(state, connection, found.user, found.token)}
      reply -> {reply, state}
    end
  end

  defp serve({:paired, connection}, _caller, _deadline, state) do
    auth = %{user: state.default_owner_id, token: nil}
    {{:ok, auth}, Connections.add(state, connection, auth.user, auth.token)}
  end

  defp serve({:revoke_token, token_id} = request, caller, deadline, state),
    do: revoked(handle(request, deadline, state), token_id, caller, state)

  defp serve({:revoke, _auth, token_id} = request, caller, deadline, state),
    do: revoked(handle(request, deadline, state), token_id, caller, state)

  # Check for shared "hub" records before deletion; removing the user reverts them to default owner.
  defp serve({:remove_user, user_id} = request, caller, deadline, %{store: mod, db: db} = state) do
    shared? = mod.hub_records?(db, user_id) != {:ok, false}

    tokens =
      case mod.tokens(db, user_id) do
        {:ok, rows} -> Enum.map(rows, & &1.id)
        _ -> []
      end

    case handle(request, deadline, state) do
      :ok when shared? ->
        state =
          state
          |> Connections.close_others([state.default_owner_id])
          |> killed(user_id)
          |> RecordFeed.refresh(state.default_owner_id)

        {{:ok, revoke_in_core(state, caller, tokens)}, state}

      :ok ->
        state =
          state
          |> Connections.close_user(user_id)
          |> killed(user_id)
          |> RecordFeed.refresh(state.default_owner_id)

        {{:ok, revoke_in_core(state, caller, tokens)}, state}

      error ->
        {error, state}
    end
  end

  defp serve({:record_delete, auth, id} = request, _caller, deadline, state) do
    owner = RecordFeed.owner(state, id)
    {reply, state} = readers_change(request, auth.user, id, deadline, state)
    {reply, deleted_record(reply, state, id, owner)}
  end

  defp serve({:record_update, auth, id, _changes} = request, _caller, deadline, state) do
    {reply, state} = readers_change(request, auth.user, id, deadline, state)

    {reply,
     if(match?({:ok, _}, reply), do: RecordFeed.changed(state, id, "changed"), else: state)}
  end

  defp serve({:record_organize, _auth, id, action} = request, _caller, deadline, state) do
    reply = handle(request, deadline, state)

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

  defp serve({:project_delete, auth, _project} = request, _caller, deadline, state) do
    reply = handle(request, deadline, state)
    {reply, if(reply == :ok, do: RecordFeed.refresh(state, auth.user), else: state)}
  end

  defp serve({:records_subscribe, auth, pid}, _caller, deadline, state) do
    with :ok <- Rules.handle({:credential, auth}, deadline, state),
         {:ok, views, more} <- RecordFeed.list(state, auth.user),
         {:ok, state} <- RecordFeed.subscribe(state, auth.user, pid) do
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

  defp serve({:schedule_delete, _auth, id} = request, _caller, deadline, state),
    do: deleted(Schedules.handle(request, deadline, state), :schedule, id, state)

  defp serve({:subscription_delete, _auth, id} = request, _caller, deadline, state),
    do: deleted(Subscriptions.handle(request, deadline, state), :subscription, id, state)

  defp serve({:wake_gone, row}, caller, deadline, state) do
    {reply, state} = Wake.serve({:wake_refused, row}, caller, deadline, state)
    id = row.session_id
    {_, state} = readers_change({:record_gone, id}, row.owner, id, deadline, state)
    {reply, RecordFeed.removed(state, id, row.owner)}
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
              :wake_resumed,
              :wake_retry,
              :wake_refused
            ] or
              elem(request, 0) in [:wake_decide, :wake_outcome],
       do: Wake.serve(request, caller, deadline, state)

  defp serve({:webhook, id, signature, body}, _caller, deadline, state),
    do: {Webhook.accept(id, signature, body, deadline, state), state}

  defp serve(request, _caller, deadline, state), do: {handle(request, deadline, state), state}

  defp access_owner({:ok, %{owner: owner}}), do: owner
  defp access_owner(_other), do: nil

  defp newest_place(auth, id, caller, state) do
    running? = Helyx.Session.pid(%Helyx.Session{id: id, core: state.core}) != nil

    case place(state, auth.user, caller, id, running?) do
      {:ok, state} -> {{:ok, id}, RecordFeed.changed(state, id, "changed")}
      error -> {error, state}
    end
  end

  defp deleted_record(:ok, %{default_owner_id: owner} = state, id, owner),
    do: RecordFeed.changed(state, id, "changed")

  defp deleted_record(:ok, state, id, prior_owner) do
    state |> RecordFeed.removed(id, prior_owner) |> RecordFeed.changed(id, "changed")
  end

  defp deleted_record(_error, state, _id, _owner), do: state

  defp started_change(:ok, %{default_owner_id: user} = state, user, id, _prior),
    do: RecordFeed.changed(state, id, "changed")

  defp started_change(:ok, state, _user, id, prior_owner),
    do: RecordFeed.moved(state, id, prior_owner)

  defp started_change(_error, state, _user, _id, _prior), do: state

  defp killed(state, user_id), do: Wake.kill(state, &(&1.owner == user_id))

  defp deleted(:ok, key, id, state), do: {:ok, Wake.kill(state, &(Map.fetch!(&1, key) == id))}
  defp deleted(error, _key, _id, state), do: {error, state}

  defp revoked(:ok, token_id, caller, state) do
    state =
      state
      |> Connections.close_token(token_id)
      |> Wake.kill(&(&1.token == token_id))

    {{:ok, revoke_in_core(state, caller, [token_id])}, state}
  end

  defp revoked(error, _token_id, _caller, state), do: {error, state}

  defp revoke_in_core(_state, _caller, []), do: nil

  defp revoke_in_core(state, caller, grants) do
    ref = make_ref()

    _ =
      Task.Supervisor.start_child(state.wake.sup, fn ->
        result = Helyx.Sessions.revoke_grants(state.core, grants)
        send(caller, {ref, result})
      end)

    ref
  end

  defp place(state, user, caller, id, running?) do
    if running? or Live.running?(state, id),
      do: {:ok, state},
      else: Live.reserve(state, user, caller, false)
  end

  defp readers_change(request, user, id, deadline, state) do
    before = Rules.access(id, state)

    case handle(request, deadline, state) do
      # On `:failed`, the write may have committed, so close readers conservatively.
      {:error, :failed} = reply -> {reply, lost_readers(reply, user, id, state)}
      {:error, _} = reply -> {reply, state}
      reply -> {reply, lost_readers(before, user, id, state)}
    end
  end

  # Keep the prior owner (caller) and new owner connected so unsubscribed callers receive replies,
  # while revoking any open session subscriptions if ownership moved away from the prior owner.
  defp lost_readers({:ok, %{visibility: "hub", owner: owner}}, _user, id, state) do
    case Rules.access(id, state) do
      {:ok, %{visibility: "hub"}} ->
        state

      {:ok, %{owner: now}} ->
        state
        |> Connections.close_others([owner, now])
        |> maybe_revoke_owner(owner, now, id)

      _missing_or_failed ->
        state
        |> Connections.close_others([owner])
        |> Connections.revoke_session(owner, id)
    end
  end

  defp lost_readers({:ok, %{owner: owner}}, _user, id, state) do
    case Rules.access(id, state) do
      {:ok, %{owner: ^owner}} -> state
      _changed_or_failed -> Connections.revoke_session(state, owner, id)
    end
  end

  defp lost_readers({:ok, :missing}, _user, _id, state), do: state

  defp lost_readers(_failed, user, id, state) do
    state
    |> Connections.close_others([user])
    |> Connections.revoke_session(user, id)
  end

  defp maybe_revoke_owner(state, owner, owner, _id), do: state

  defp maybe_revoke_owner(state, owner, _now, id),
    do: Connections.revoke_session(state, owner, id)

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

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    id = Live.watched(state, ref)
    released_id = if id == nil, do: Live.pending_for(state, pid, ref)
    state = state |> Live.down(ref, pid) |> Connections.down(ref) |> Wake.ended(ref)

    state =
      case id do
        nil ->
          state

        id ->
          state
          |> RecordFeed.clear_asks(id)
          |> RecordFeed.changed(id, "changed")
      end

    {:noreply, state |> RecordFeed.down(ref) |> RecordFeed.flush_pending(released_id)}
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

  def handle_info({:place_expired, caller, monitor}, state) do
    released_id = Live.pending_for(state, caller, monitor)
    {:noreply, state |> Live.expired(caller, monitor) |> RecordFeed.flush_pending(released_id)}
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

  defp handle({:add_user, name}, deadline, %{store: mod, db: db}) do
    with {:ok, id} <- insert_user(mod, db, name, deadline) do
      {:ok, %{id: id, name: name}}
    end
  end

  defp handle(:peers, _deadline, %{store: mod, db: db}), do: mod.peers(db)

  defp handle({:put_peer, peer, max}, deadline, %{store: mod, db: db}),
    do: mod.put_peer(db, peer, max, deadline)

  defp handle({:peer, kind, name}, _deadline, %{store: mod, db: db}),
    do: mod.peer(db, kind, name)

  defp handle({:revoke_peer, kind, name}, deadline, %{store: mod, db: db}),
    do: mod.delete_peer(db, kind, name, deadline)

  defp handle({:record_gone, id}, deadline, %{store: mod, db: db, default_owner_id: owner}) do
    case mod.delete_record(db, id, owner, deadline) do
      {:error, :not_found} -> :ok
      other -> other
    end
  end

  defp handle({:remove_user, id}, _deadline, %{default_owner_id: id}),
    do: {:error, :default_owner}

  defp handle({:remove_user, id}, deadline, %{store: mod, db: db, default_owner_id: owner}) do
    case mod.remove_user(db, id, owner, deadline) do
      {:error, :not_found} -> {:error, :unknown_user}
      other -> other
    end
  end

  defp handle(:authority, _deadline, state),
    do: {:ok, %{core: state.core, dir: state.sessions_dir, default_owner: state.default_owner_id}}

  defp handle(:users, _deadline, %{store: mod, db: db}) do
    with {:ok, users} <- mod.users(db) do
      {:ok, Enum.map(users, &Map.take(&1, [:id, :name]))}
    end
  end

  defp handle({:create_token, user_id, name}, deadline, %{store: mod, db: db}) do
    id = Schedules.new_id()
    text = id <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    token = %{
      id: id,
      user_id: user_id,
      name: name,
      key: :crypto.hash(:sha256, text),
      created_at: System.os_time(:second)
    }

    with :ok <- mod.add_token(db, token, @max_tokens, deadline), do: {:ok, text}
  end

  defp handle({:revoke_token, token_id}, deadline, %{store: mod, db: db}) do
    case mod.revoke_token(db, :any, token_id, deadline) do
      {:error, :not_found} -> {:error, :unknown_token}
      other -> other
    end
  end

  defp handle(request, deadline, state), do: Rules.handle(request, deadline, state)
end
