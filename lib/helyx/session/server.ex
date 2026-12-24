defmodule Helyx.Session.Server do
  @moduledoc false

  alias Helyx.Session.{ApprovalChains, Turn}
  alias Helyx.Session.Server.{Approvals, Asks, Calls, Events, Feed, Flow, IdleStop, Open, Records}
  alias Helyx.Session.Server.Flow.Up
  alias Helyx.Session.Server.{Settle, Sources, State, Steering}

  alias Helyx.Session.Server.{
    Stop,
    Summary,
    ToolRuns,
    TurnInactivity,
    TurnLoop,
    UIBlocks,
    Wait
  }

  use GenServer, restart: :temporary, shutdown: Stop.shutdown_ms()

  defdelegate start(state, tools, open, attach_limits \\ nil), to: Open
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

  # Summary call clauses come first because its turn id is no longer the active turn.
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
         {:provider_down, pid, _} = message,
         %State{summary_call: %Summary{pid: pid}} = state
       ),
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
         %State{phase: %Flow.Live{provider: %Up{pid: pid}}} = state
       ),
       do: {:noreply, TurnInactivity.touch(state)}

  defp info({:provider_activity, _pid}, state), do: {:noreply, state}

  defp info({:stream_event, _turn_id, :turn_start} = message, state),
    do: {:noreply, TurnLoop.handle(message, state)}

  defp info({:stream_event, turn_id, event}, %State{phase: %{turn: %Turn{id: turn_id}}} = state),
    do: {:noreply, state |> TurnInactivity.touch() |> event(event)}

  defp info(
         {:tool_request, _pid, turn_id, call, bytes, rejection},
         %State{phase: %{turn: %Turn{id: turn_id}}} = state
       ) do
    state = TurnInactivity.touch(state)

    case ToolRuns.request(state, call, bytes, rejection) do
      {:ok, state} -> {:noreply, state}
      {:stop, reason} -> {:noreply, TurnLoop.stop_provider(state, reason)}
    end
  end

  defp info({:tool_request, pid, turn_id, call, _bytes, _rejection}, state),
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
         {:approval_result, turn_id, call_id, decision},
         %State{phase: %{turn: %Turn{id: turn_id, approval_chains: chains}}} = state
       ) do
    if ApprovalChains.running?(chains, call_id),
      do: {:noreply, state |> TurnInactivity.touch() |> Approvals.result(call_id, decision)},
      else: {:noreply, state}
  end

  defp info({:approval_result, _turn_id, _call_id, _decision}, state), do: {:noreply, state}

  defp info(
         {:resume_id, pid, turn_id, id, cut},
         %State{phase: %{turn: %Turn{id: turn_id}, provider: %Up{pid: pid}}} = state
       ),
       do: {:noreply, state |> TurnInactivity.touch() |> Records.resume_id(turn_id, id, cut)}

  defp info(
         {:resume_id, pid, turn_id, id, cut},
         %State{phase: %Flow.Waiting{wait: %Wait{turn: turn_id}, provider: %Up{pid: pid}}} =
           state
       ),
       do: {:noreply, Records.resume_id(state, turn_id, id, cut)}

  defp info({:resume_id, _pid, _turn_id, _id, _cut}, state), do: {:noreply, state}

  defp info({:tool_result, turn_id, call_id, {:started, result, pid}}, state),
    do:
      info(
        {:tool_result, turn_id, call_id, result},
        Asks.started(
          Steering.started(state, Helyx.Session.Background.started_id(result)),
          call_id,
          pid
        )
      )

  defp info(
         {:tool_result, turn_id, call_id, result},
         %State{phase: %{turn: %Turn{id: turn_id, tool_queue: %{running: running}}}} = state
       )
       when is_map_key(running, call_id),
       do: {:noreply, state |> TurnInactivity.touch() |> ToolRuns.result(call_id, result)}

  defp info({:background_end, message}, state),
    do: {:noreply, state |> Steering.push_end(message) |> TurnLoop.settle()}

  defp info({:tool_result, _turn_id, _call_id, _result}, state), do: {:noreply, state}
  defp info({:stream_event, _turn_id, _event}, state), do: {:noreply, state}

  defp info({:asker, turn_id, pid, kind}, state),
    do: {:noreply, Asks.asker(state, turn_id, pid, kind)}

  defp info({:hook_answer, turn_id, record}, state),
    do: {:noreply, state |> Records.hook(turn_id, record) |> Asks.ended(record.pid)}

  defp info({:settle_answer, ref, answer}, state),
    do: {:noreply, Settle.answer(state, ref, answer)}

  defp info({:source, pid, plugin}, state), do: {:noreply, Sources.started(state, pid, plugin)}
  defp info({:source_down, pid}, state), do: {:noreply, Sources.down(state, pid)}

  defp info({:timeout, _timer, {:deferred, ref}}, state),
    do: {:noreply, Sources.timeout(state, ref)}

  defp info({:timeout, ref, :idle_stop}, %State{idle_stop: ref} = state),
    do: IdleStop.fired(state)

  defp info(
         {:timeout, ref, :turn_inactivity},
         %State{phase: %{turn: %Turn{inactivity: ref}}} = state
       ),
       do: {:noreply, TurnInactivity.fired(state)}

  defp info({:memory_notice, pid, text}, %State{sync: pid} = state),
    do: {:noreply, Events.emit(state, nil, :notice, %{text: text})}

  defp info({:unsubscribe, pid}, %State{} = state),
    do: {:noreply, Events.unsubscribe(state, pid)}

  defp info({:ack, pid, seq}, state), do: {:noreply, Events.ack(state, pid, seq)}

  defp info(
         {:DOWN, ref, :process, pid, _reason} = message,
         %State{subscribers: subscribers} = state
       ) do
    case subscribers do
      %{^pid => {^ref, _, _, _, _}} -> {:noreply, Events.subscriber_down(state, pid)}
      _other -> non_subscriber_down(message, ref, pid, state)
    end
  end

  # Stop on linked exits so a session never outlives its Registry entry.
  defp info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  defp info({:helyx_sync, watcher}, state), do: {:noreply, Feed.reply(state, watcher)}

  defp info(message, state), do: {:noreply, TurnLoop.handle(message, state)}

  defp non_subscriber_down(message, ref, pid, state) do
    case Asks.down(state, ref, pid) do
      {:ok, state} -> {:noreply, state}
      :error -> {:noreply, TurnLoop.handle(message, state)}
    end
  end

  # Hands must finish before session terminates; release Tasks run under task_supervisor,
  # which Core stops after sessions.
  @impl true
  def terminate(_reason, state), do: stop(state)

  defp stop(%State{hands: nil}), do: :ok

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

  defp event(state, {:ui_block, call_id, key, block}) do
    case UIBlocks.provider_block(state, call_id, key, block) do
      {:ok, state} -> state
      {:error, reason} -> TurnLoop.stop_provider(state, reason)
    end
  end

  defp event(state, {:user_message, steer_id}), do: Steering.take(state, steer_id)

  defp event(state, event) do
    case Records.delta(state, event) do
      {:ok, state} -> state
      {:error, reason, state} -> TurnLoop.stop_provider(state, reason)
    end
  end
end
