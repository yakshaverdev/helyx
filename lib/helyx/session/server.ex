defmodule Helyx.Session.Server do
  @moduledoc false

  alias Helyx.Session.{Progress, Runs, Turn}
  alias Helyx.Session.Server.{Approvals, Calls, Events, Feed, Flow, IdleStop, Open, Records}
  alias Helyx.Session.Server.Flow.Provider
  alias Helyx.Session.Server.{Sources, State, Steering, Stop, Summary, Suspended, ToolRuns}
  alias Helyx.Session.Server.{TurnInactivity, TurnLoop, Wait}

  use GenServer, restart: :temporary, shutdown: Stop.shutdown_ms()

  defdelegate start(state, tools, open, requested_tools \\ nil), to: Open
  defdelegate create(state, tools, open), to: Open

  def start_link({%State{id: id, core: core}, _start} = args) do
    GenServer.start_link(__MODULE__, args, name: via(core, id))
  end

  @impl true
  def init(args), do: Open.init(args)

  @impl true
  def handle_continue(continue, state), do: Open.handle_continue(continue, state) |> synced()

  @impl true
  def handle_call(request, from, state), do: Calls.handle(request, from, state) |> synced()

  @impl true
  def handle_info(message, state), do: info(message, state) |> synced()

  # Sync inactivity timer and feed after every callback; stops rely on :DOWN.
  defp synced({:noreply, state}), do: {:noreply, state |> TurnInactivity.sync() |> Feed.sync()}

  defp synced({:reply, reply, state}),
    do: {:reply, reply, state |> TurnInactivity.sync() |> Feed.sync()}

  defp synced(stop) when elem(stop, 0) == :stop, do: stop

  # Task and release completions come first so refs never collide with TurnLoop messages.
  defp info({ref, result}, %State{runs: %Runs{tasks: tasks}} = state)
       when is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, Runs.task_done(state, ref, result)}
  end

  defp info({ref, left}, %State{runs: %Runs{releases: releases}} = state)
       when is_map_key(releases, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, Runs.release_done(state, ref, left)}
  end

  defp info({:runs_launch, ref, source, fun}, %State{} = state),
    do: {:noreply, Runs.launch_server(state, ref, source, fun)}

  defp info({:runs_nested_call, ref, caller, name, arguments, expected_origin}, %State{} = state),
    do: {:noreply, Runs.start_nested(state, ref, caller, name, arguments, expected_origin)}

  defp info({:tool_progress, token}, %State{} = state),
    do: {:noreply, Progress.handle_update(state, token)}

  defp info({:tool_progress_flush, token}, %State{} = state),
    do: {:noreply, Progress.handle_flush(state, token)}

  # Summary call clauses come before active-turn clauses because summary uses its own id.
  defp info(
         {:provider_ready, pid} = message,
         %State{summary_call: %Summary{pid: pid}} = state
       ),
       do: {:noreply, Summary.handle(message, touch_summary(state))}

  defp info({tag, id, _} = message, %State{summary_call: %Summary{id: id}} = state)
       when tag in [:stream_event, :stream_end, :need_context],
       do: {:noreply, Summary.handle(message, touch_summary(state))}

  defp info({:need_context, id} = message, %State{summary_call: %Summary{id: id}} = state),
    do: {:noreply, Summary.handle(message, state)}

  defp info(
         {:tool_request, pid, _, _, _, _} = message,
         %State{summary_call: %Summary{pid: pid}} = state
       ),
       do: {:noreply, Summary.handle(message, state)}

  defp info(
         {:provider_activity, pid},
         %State{summary_call: %Summary{pid: pid, status: :running}} = state
       ),
       do: {:noreply, TurnInactivity.touch(state)}

  defp info(
         {:provider_activity, pid},
         %State{phase: %Flow.Live{provider: %Provider{status: :up, pid: pid}}} = state
       ),
       do: {:noreply, TurnInactivity.touch(state)}

  defp info({:provider_activity, _pid}, state), do: {:noreply, state}

  defp info({:stream_event, _turn_id, :turn_start} = message, state),
    do: {:noreply, TurnLoop.handle(message, state)}

  defp info({:stream_event, turn_id, event}, %State{phase: %{turn: %Turn{id: turn_id}}} = state),
    do: {:noreply, state |> TurnInactivity.touch() |> event(event)}

  defp info(
         {:tool_request, _pid, turn_id, call, bytes, origin_call_id},
         %State{phase: %{turn: %Turn{id: turn_id}}} = state
       ) do
    state = TurnInactivity.touch(state)

    case ToolRuns.request(state, call, bytes, origin_call_id) do
      {:ok, state} -> {:noreply, state}
      {:stop, reason} -> {:noreply, TurnLoop.stop_provider(state, reason)}
    end
  end

  defp info({:tool_request, pid, turn_id, call, _bytes, _origin_call_id}, state),
    do: {:noreply, ToolRuns.late(state, pid, turn_id, call.id)}

  defp info(
         {:approval, _pid, turn_id, approval_id, call_id},
         %State{phase: %{turn: %Turn{id: turn_id}}} = state
       ) do
    state = TurnInactivity.touch(state)

    case Approvals.request(state, approval_id, call_id) do
      {:ok, state} -> {:noreply, state}
      {:stop, reason} -> {:noreply, TurnLoop.stop_provider(state, reason)}
    end
  end

  defp info({:approval, pid, turn_id, approval_id, _call_id}, state),
    do: {:noreply, Approvals.late(state, pid, turn_id, approval_id)}

  defp info(
         {:resume_id, pid, turn_id, id, cut},
         %State{phase: %{turn: %Turn{id: turn_id}, provider: %Provider{status: :up, pid: pid}}} =
           state
       ),
       do: {:noreply, state |> TurnInactivity.touch() |> Records.resume_id(turn_id, id, cut)}

  defp info(
         {:resume_id, pid, turn_id, id, cut},
         %State{
           phase: %Flow.Waiting{
             wait: %Wait{turn: turn_id},
             provider: %Provider{status: :up, pid: pid}
           }
         } = state
       ),
       do: {:noreply, Records.resume_id(state, turn_id, id, cut)}

  defp info({:resume_id, _pid, _turn_id, _id, _cut}, state), do: {:noreply, state}
  defp info({:stream_event, _turn_id, _event}, state), do: {:noreply, state}

  defp info({:timeout, _timer, {:deferred, ref}}, state),
    do: {:noreply, Sources.timeout(state, ref)}

  defp info({:timeout, ref, :idle_stop}, %State{idle_stop: ref} = state),
    do: IdleStop.fired(state)

  defp info({:timeout, ref, :suspension_expiry}, %State{phase: %Flow.Suspended{}} = state),
    do: {:noreply, Suspended.expired_timeout(state, ref)}

  defp info({:timeout, _ref, :suspension_expiry}, state), do: {:noreply, state}

  defp info(
         {:timeout, ref, :suspension_sources_timeout},
         %State{phase: %Flow.Suspended{}} = state
       ),
       do: {:noreply, Suspended.sources_timeout(state, ref)}

  defp info({:timeout, _ref, :suspension_sources_timeout}, state), do: {:noreply, state}

  defp info(
         {:timeout, ref, :turn_inactivity},
         %State{phase: %{turn: %Turn{inactivity: ref}}} = state
       ),
       do: {:noreply, TurnInactivity.fired(state)}

  defp info({:unsubscribe, pid}, %State{} = state),
    do: {:noreply, Events.unsubscribe(state, pid)}

  defp info({:ack, pid, seq}, state), do: {:noreply, Events.ack(state, pid, seq)}

  defp info(
         {:DOWN, ref, :process, _pid, reason},
         %State{runs: %Runs{tasks: tasks}} = state
       )
       when is_map_key(tasks, ref),
       do: {:noreply, Runs.task_done(state, ref, {:exit, reason})}

  defp info(
         {:DOWN, ref, :process, _pid, _reason},
         %State{runs: %Runs{releases: releases}} = state
       )
       when is_map_key(releases, ref),
       do: {:noreply, Runs.release_crashed(state, ref)}

  defp info(
         {:DOWN, ref, :process, pid, _reason} = message,
         %State{subscribers: subscribers} = state
       ) do
    case subscribers do
      %{^pid => {^ref, _, _, _, _}} -> {:noreply, Events.subscriber_down(state, pid)}
      _other -> {:noreply, TurnLoop.handle(message, state)}
    end
  end

  # Ignore EXIT signals from Tasks we spawned (handled via reply/:DOWN); stop on any other exit
  # (parent supervisor, Registry partition, or external shutdown signal).
  defp info({:EXIT, pid, reason}, %State{runs: runs} = state) do
    if Runs.task_exit?(runs, pid),
      do: {:noreply, Runs.drop_exit(state, pid)},
      else: {:stop, reason, state}
  end

  defp info(:refresh_plugins, state),
    do: {:noreply, TurnLoop.settle(Calls.refresh_plugins_if_stale(state))}

  defp info({:helyx_sync, watcher}, state), do: {:noreply, Feed.reply(state, watcher)}

  defp info(message, state), do: {:noreply, TurnLoop.handle(message, state)}

  # Releases run under task_supervisor, which Core stops after sessions.
  @impl true
  def terminate(_reason, state), do: stop(state)

  defp stop(%State{runs: nil}), do: :ok

  defp stop(state) do
    report = Stop.run(state)
    if state.stopper, do: GenServer.reply(state.stopper, report)
  end

  def via(core, id), do: {:via, Registry, {Helyx.Core.sessions_registry(core), id}}

  defp touch_summary(%State{summary_call: %Summary{status: :running}} = state),
    do: TurnInactivity.touch(state)

  defp touch_summary(state), do: state

  defp event(state, {:message_end, stop_reason, usage}),
    do: Records.end_assistant(state, stop_reason, usage)

  defp event(state, {:compaction, before, after_}), do: Records.compaction(state, before, after_)

  defp event(state, {:tool_result, call_id, result}),
    do: Records.tool_result(state, call_id, result)

  defp event(state, {:tool_result, call_id, exec_id, result}),
    do: Records.tool_result(state, call_id, result, exec_id)

  defp event(state, {:mcp_call_open, call_id}),
    do: Helyx.Session.Server.Executions.mark_mcp_call_open(state, call_id)

  defp event(state, :suspended), do: Suspended.enter(state)

  defp event(state, {:user_message, steer_id}), do: Steering.take(state, steer_id)

  defp event(state, event) do
    case Records.delta(state, event) do
      {:ok, state} -> state
      {:error, reason, state} -> TurnLoop.stop_provider(state, reason)
    end
  end
end
