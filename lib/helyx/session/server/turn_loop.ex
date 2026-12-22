defmodule Helyx.Session.Server.TurnLoop do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 3]
  import Helyx.Session.Server.Flow, only: [is_turn: 1]

  alias Helyx.Session.{Id, Limits, Queue, Turn}
  alias Helyx.Session.Server.{Compaction, Connect, IdleStop, Prepare, Records, Settle, State}
  alias Helyx.Session.Server.Flow
  alias Helyx.Session.Server.Flow.{Connecting, Dying, Idle, Live, Preparing, Sending, Up, Waiting}
  alias Helyx.Session.Server.{Steering, Summary, TurnInactivity, Wait}

  # Queue new client inputs during Waiting so a turn cannot call hands while hands is releasing.
  def admit(op, user, limits, grants \\ MapSet.new(), %State{} = state) do
    if admit_compatible?(op, limits, state),
      do: admit_checked(op, user, limits, grants, state),
      else: {{:error, :limits_exceeded}, state}
  end

  defp admit_compatible?(_op, nil, _state), do: true

  defp admit_compatible?(:steer, limits, %State{phase: %{turn: %Turn{} = turn}} = state) do
    Limits.satisfies?(State.live_env(state), limits) and
      Limits.satisfies?(State.live_env(state, turn), limits)
  end

  defp admit_compatible?(_op, limits, %State{} = state),
    do: Limits.satisfies?(State.live_env(state), limits)

  defp admit_checked(_op, user, limits, grants, %State{phase: %Idle{}} = state),
    do: {:ok, begin_turn(state, [user], limits, grants)}

  defp admit_checked(:prompt, _user, _limits, _grants, %State{phase: %{turn: %Turn{}}} = state),
    do: {{:error, :turn_running}, state}

  defp admit_checked(:steer, user, limits, grants, state),
    do: Steering.steer(state, user, limits, grants)

  defp admit_checked(_op, user, limits, grants, state),
    do: Steering.queue(state, :follow_ups, user, limits, grants)

  @spec handle(term(), State.t()) :: State.t()
  def handle(
        {:stream_event, turn_id, :turn_start},
        %State{phase: %Idle{provider: %Up{} = provider}} = state
      ),
      do: start_provider_turn(state, provider, turn_id)

  def handle(
        {:stream_end, turn_id, terminal},
        %State{phase: %{turn: %Turn{id: turn_id}}} = state
      ),
      do: end_turn(terminal, state)

  def handle(
        {:provider_ready, pid},
        %State{phase: %{provider: %Connecting{pid: pid} = provider} = phase} = state
      ),
      do: Connect.arm_idle(submit(%{state | phase: %{phase | provider: Flow.up(provider)}}))

  def handle(
        {ref, {:prepared, result}},
        %State{phase: %{turn: %Turn{prepare: {ref, _, _}}}} = state
      ),
      do: Prepare.prepared(state, result)

  def handle(
        {:need_context, id},
        %State{phase: %Live{turn: %Turn{id: id, prepare: nil, compact: nil}, pending: nil}} =
          state
      ) do
    if Summary.open?(state),
      do: stop_provider(state, {:bad_action, {:need_context, id}}),
      else: Prepare.start(state, :auto)
  end

  def handle({:need_context, turn_id}, %State{phase: %{turn: %Turn{id: turn_id}}} = state),
    do: stop_provider(state, {:bad_action, {:need_context, turn_id}})

  def handle({:provider_reply, from, kind, reply}, %State{phase: phase} = state)
      when is_turn(phase) and phase.pending == from do
    phase =
      if reply == :ok,
        do: %Live{turn: phase.turn, provider: phase.provider, pending: nil},
        else: %Sending{turn: phase.turn, provider: phase.provider, pending: nil}

    state = TurnInactivity.touch(%{state | phase: phase})

    case {kind, reply} do
      {:turn, :ok} -> Steering.send_local_steers(state)
      {:compact, :unsupported} -> Prepare.start(state, :manual)
      _ -> state
    end
  end

  def handle({:provider_reply, from, :steer, reply}, state),
    do: progress(Steering.answer(state, from, reply))

  def handle(
        {:provider_reply, from, kind, reply},
        %State{phase: %Waiting{wait: %Wait{reply: from}}} = state
      ),
      do: progress(Wait.answered(state, kind, reply))

  def handle(
        {:timeout, ref, :idle_close},
        %State{idle: ref, phase: %Idle{provider: %Up{pid: pid} = provider}} = state
      ) do
    from = ask(state, pid, :idle_close, :close)
    %{state | idle: nil, phase: %Waiting{wait: %Wait{reply: from}, provider: provider}}
  end

  def handle(
        {:provider_down, pid, reason},
        %State{phase: %{provider: %{pid: pid} = provider}} = state
      ),
      do: provider_down(state, provider, reason)

  def handle(
        {:provider_start, ref, {:ok, pid}},
        %State{phase: %{provider: %Connecting{start: ref} = provider} = phase} = state
      ) do
    Process.monitor(pid)
    send(pid, :start)
    %{state | phase: %{phase | provider: %{provider | pid: pid}}}
  end

  def handle(
        {:provider_start, ref, {:error, text}},
        %State{phase: %{turn: %Turn{}, provider: %{start: ref}}} = state
      ),
      do: Wait.finish(state, {:error, text}, :none)

  def handle(
        {:provider_start, ref, {:error, _text}},
        %State{phase: %{provider: %{start: ref}} = phase} = state
      ),
      do: progress(%{state | phase: Flow.no_provider(phase)})

  def handle({:provider_start, ref, result}, %State{summary_call: %Summary{start: ref}} = state),
    do: Summary.started(state, result)

  def handle(
        {:DOWN, _ref, :process, pid, _reason},
        %State{phase: %{provider: %{pid: pid}}} = state
      ),
      do: monitor_down(state)

  def handle(
        {:DOWN, _ref, :process, pid, reason},
        %State{phase: %{turn: %Turn{prepare: {_task_ref, pid, _messages}}}} = state
      ),
      do: Prepare.prepared(state, {:error, Prepare.down_reason(reason)})

  def handle({:stream_event, _id, :turn_start}, state), do: state
  def handle({:stream_end, _turn_id, _terminal}, state), do: state
  def handle({:provider_ready, _pid}, state), do: state
  def handle({_ref, {:prepared, _result}}, state), do: state
  def handle({:need_context, _turn_id}, state), do: state
  def handle({:provider_reply, _from, _kind, _reply}, state), do: state
  def handle({:timeout, _ref, :idle_close}, state), do: state
  def handle({:timeout, _ref, :idle_stop}, state), do: state
  def handle({:timeout, _ref, :turn_inactivity}, state), do: state
  def handle({:DOWN, _ref, :process, _pid, _reason}, state), do: state

  def handle(message, %State{phase: %Waiting{wait: %Wait{hands: request}}} = state)
      when request != nil,
      do: progress(Wait.cleanup(state, message))

  defp begin_turn(%State{} = state, users, work_limits, grants) do
    # The opening prompt already has a durable id in history and live events.
    # Clients can join checkpoints on that id even when other turns failed.
    id =
      case users do
        [%Helyx.Message{id: id} | _] when is_binary(id) -> id
        _ -> Id.new()
      end

    turn_modes = State.modes(state)

    turn = %Turn{
      id: id,
      model: state.model,
      provider: state.provider,
      modes: turn_modes,
      tool_modes: turn_modes,
      work_limits: work_limits,
      grants: grants
    }

    state = Steering.open(open_turn(Steering.count(state, users), turn, %{}))
    call_provider(Enum.reduce(users, state, &Records.append_user(&2, &1)))
  end

  defp start_provider_turn(%State{} = state, provider, turn_id) do
    turn_modes = provider.modes || State.modes(state)

    {work_limits, grants} =
      case provider.last_work do
        {limits, grants} -> {limits, grants}
        nil -> {nil, MapSet.new([:provider])}
      end

    turn = %Turn{
      id: turn_id,
      model: provider.model,
      provider: state.provider,
      modes: turn_modes,
      tool_modes: turn_modes,
      work_limits: work_limits,
      grants: grants
    }

    phase = %Live{turn: Turn.open(turn, length(state.transcript)), provider: provider}
    Steering.open(emit(%{state | phase: phase}, :turn_start, %{origin: :provider}))
  end

  defp open_turn(%State{phase: %Idle{provider: provider}} = state, turn, data) do
    phase = %Preparing{turn: Turn.open(turn, length(state.transcript)), provider: provider}
    emit(%{state | phase: phase}, :turn_start, data)
  end

  defp call_provider(state, mode \\ :reuse)

  defp call_provider(
         %State{phase: %Preparing{turn: %Turn{prepare: nil, context: nil}}} = state,
         mode
       ),
       do: state |> Connect.run(mode) |> Prepare.start(:auto)

  defp call_provider(state, mode), do: Connect.run(state, mode)

  # Append queued steers/ends as part of the prompt; recall message goes last.
  def submit(
        %State{
          phase: %Preparing{turn: %Turn{context: context}, provider: %Up{pid: pid} = provider}
        } = state
      )
      when context != nil do
    {steers, %State{phase: %{turn: turn}} = state} = Steering.append_steers(state)
    context = %{context | messages: context.messages ++ steers ++ List.wrap(turn.recall)}
    from = ask(state, pid, {:turn, turn.id, context}, :reply)
    turn = %{turn | context: nil, recall: nil}

    provider = %{
      provider
      | last_work: Steering.merge_work(provider.last_work, {turn.work_limits, turn.grants})
    }

    %{state | phase: %Sending{turn: turn, provider: provider, pending: from}}
  end

  def submit(state), do: Compaction.submit(state)

  defp provider_down(%State{phase: %Waiting{wait: wait} = phase} = state, _provider, _reason) do
    phase = %{phase | provider: :none, wait: %{wait | reply: nil}}
    progress(Steering.provider_down(%{state | phase: phase}))
  end

  # If a provider from an earlier turn dies during Preparing, reconnect once without failing this turn.
  defp provider_down(
         %State{phase: %Preparing{turn: %Turn{id: id}}} = state,
         %{turn: started_by},
         _reason
       )
       when started_by != id,
       do: call_provider(Steering.provider_down(state), :restart)

  defp provider_down(%State{phase: %{turn: %Turn{}}} = state, _provider, reason),
    do: Steering.provider_down(Wait.finish(state, {:error, reason}, :none))

  defp provider_down(%State{phase: %Idle{} = phase} = state, _provider, _reason),
    do: settle(Steering.provider_down(%{state | phase: Flow.no_provider(phase)}))

  # Mark provider Dying on :DOWN outside a sent turn to hold back requests until :provider_down arrives.
  defp monitor_down(%State{phase: %Preparing{provider: provider} = phase} = state),
    do: %{state | phase: %{phase | provider: Flow.dying(provider)}}

  defp monitor_down(%State{phase: %Idle{provider: provider}} = state),
    do: %{state | phase: %Waiting{wait: %Wait{}, provider: Flow.dying(provider)}}

  defp monitor_down(%State{phase: %Waiting{provider: provider} = phase} = state),
    do: %{state | phase: %{phase | provider: Flow.dying(provider)}}

  defp monitor_down(%State{} = state), do: state

  # Defer abort reply until Wait completes since hands release can exceed normal call timeouts.
  def abort(%State{phase: %Idle{}} = state, from) do
    state = Steering.abort(state)
    GenServer.reply(from, :ok)
    state
  end

  def abort(%State{phase: %Waiting{}} = state, from), do: progress(Wait.abort(state, from))

  def abort(%State{phase: %{turn: %Turn{}}} = state, from),
    do: put_in(Wait.finish(state, :aborted).phase.wait.callers, [from])

  def abort_turn_only(%State{phase: %{turn: %Turn{}}} = state, from),
    do:
      put_in(Wait.finish(state, :aborted, state.phase.provider, true).phase.wait.callers, [from])

  def abort_revoked(%State{phase: %{turn: %Turn{}, provider: p}} = state) do
    provider =
      if is_map(p) and Map.has_key?(p, :close_on_idle), do: %{p | close_on_idle: true}, else: p

    progress(Wait.finish(state, :aborted, provider, true))
  end

  def abort_revoked(state), do: state

  def progress(%State{phase: %Waiting{provider: %Dying{}}} = state), do: state

  def progress(%State{phase: %Waiting{}, summary_call: %Summary{}} = state), do: state

  def progress(%State{phase: %Waiting{wait: %Wait{settle: :revoke} = wait}} = state)
      when wait.hands == nil and wait.reply == nil,
      do: Settle.revoke(state)

  def progress(%State{phase: %Waiting{wait: %Wait{settle: {:due, _, _}} = wait}} = state)
      when wait.hands == nil and wait.reply == nil,
      do: Settle.start(state)

  def progress(
        %State{phase: %Waiting{wait: %Wait{hands: nil, reply: nil, settle: nil} = wait} = phase} =
          state
      ) do
    Enum.each(wait.callers, &GenServer.reply(&1, :ok))
    settle(%{state | phase: %Idle{provider: phase.provider}})
  end

  def progress(%State{phase: %Idle{}} = state), do: settle(state)
  def progress(state), do: state

  def settle(%State{phase: %Idle{}} = state) do
    with %State{phase: %Idle{}} = state <- close_switched(state) do
      state |> start_queued() |> Connect.arm_idle() |> IdleStop.arm()
    end
  end

  def settle(state), do: state

  # A provider started with another model or other modes, or marked to close after grant revocation, closes on idle.
  defp close_switched(%State{phase: %Idle{provider: %{pid: pid} = provider}} = state) do
    if provider.close_on_idle or provider.model != state.model or
         provider.modes != State.modes(state) do
      ask(state, pid, :close, :close)
      %{state | phase: %Waiting{wait: %Wait{}, provider: Flow.dying(provider)}}
    else
      state
    end
  end

  defp close_switched(state), do: state

  defp start_queued(%State{pending_compact: text} = state) when text != nil do
    turn_modes = State.modes(state)

    turn =
      Turn.new(
        id: Id.new(),
        model: state.model,
        provider: state.provider,
        modes: turn_modes,
        tool_modes: turn_modes,
        compact: text
      )

    call_provider(open_turn(%{state | pending_compact: nil}, turn, %{origin: :compaction}))
  end

  defp start_queued(%State{} = state) do
    case Steering.drain(state) do
      {[], _work_limits, _grants, state} ->
        cond do
          pending_queue?(state.queue) -> start_queued(state)
          Queue.wake?(state.queue) -> start_wake_ends(state)
          true -> state
        end

      {users, work_limits, grants, state} ->
        begin_turn(state, users, work_limits, grants)
    end
  end

  defp start_wake_ends(state) do
    case Steering.drain_wake_ends(state) do
      {true, work_limits, grants, state} -> begin_turn(state, [], work_limits, grants)
      {false, _work_limits, _grants, state} -> state
    end
  end

  defp pending_queue?(%Queue{steers: steers, follow_ups: follow_ups, continue: continue}),
    do: steers != [] or follow_ups != [] or continue != nil

  defp end_turn({:done, %{stop_reason: stop_reason, usage: usage}}, state),
    do: progress(Wait.finish(state, Compaction.outcome(state, {:done, stop_reason, usage})))

  defp end_turn({:error, reason}, state), do: fail_turn(reason, state)

  def stop_provider(%State{phase: %{provider: %{pid: pid} = provider}} = state, reason) do
    Process.exit(pid, {:shutdown, reason})
    Wait.finish(state, {:error, reason}, Flow.dying(provider))
  end

  def fail_turn(reason, state), do: Wait.finish(state, {:error, reason})
end

defmodule Helyx.Session.Server.Connect do
  @moduledoc false

  alias Helyx.Session.{Hands, ProviderProcess, Transcript, Turn}
  alias Helyx.Session.Server.Flow.{Connecting, Idle, Preparing, Up}
  alias Helyx.Session.Server.State

  @spec run(State.t(), :reuse | :restart) :: State.t()
  def run(state, mode \\ :reuse)

  def run(
        %State{
          phase: %Preparing{
            turn: %Turn{model: model, modes: modes},
            provider: %kind{model: model, modes: modes}
          }
        } = state,
        :reuse
      )
      when kind in [Connecting, Up],
      do: state

  def run(%State{phase: %Preparing{turn: turn} = phase} = state, _mode),
    do: start(state, phase, turn)

  defp start(state, phase, turn) do
    history = Enum.take(state.transcript, turn.start)
    {resumed, usage} = Transcript.resume(history, state.resume_ids, turn.model.provider)

    args = %{
      provider: turn.provider,
      model: turn.model.model,
      tools: state.registry.specs,
      opts: State.init_opts(state, turn.model, resumed, usage, turn.modes),
      session: self()
    }

    start = Hands.start_provider(state.hands, turn.provider, ProviderProcess.run(args))

    provider = %Connecting{
      start: start,
      model: turn.model,
      turn: turn.id,
      resumed: resumed,
      modes: turn.modes
    }

    %{state | phase: %{phase | provider: provider}}
  end

  @spec arm_idle(State.t()) :: State.t()
  def arm_idle(%State{phase: %Idle{provider: %Up{}}} = state) do
    if state.idle, do: :erlang.cancel_timer(state.idle)
    %{state | idle: :erlang.start_timer(state.provider_ms.idle, self(), :idle_close)}
  end

  def arm_idle(state), do: state
end

defmodule Helyx.Session.Server.Compaction do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 3]

  alias Helyx.Session.Server.Flow.{Idle, Preparing, Sending, Up, Waiting}
  alias Helyx.Session.Server.{State, TurnLoop, Wait}
  alias Helyx.Session.Turn

  @unsupported "this provider keeps no history of its own, and the compaction plugin " <>
                 "made no summary, so there is nothing to compact"

  @spec admit(String.t(), State.t()) :: {:ok | {:error, :turn_running}, State.t()}
  def admit(_text, %State{phase: %{turn: %Turn{compact: compact}}} = state) when compact != nil,
    do: {{:error, :turn_running}, state}

  def admit(_text, %State{pending_compact: compact} = state) when compact != nil,
    do: {{:error, :turn_running}, state}

  def admit(text, %State{phase: %Idle{}} = state),
    do: {:ok, TurnLoop.settle(%{state | pending_compact: text})}

  def admit(text, %State{phase: %{turn: %Turn{}}} = state),
    do: {:ok, %{Wait.finish(state, :aborted) | pending_compact: text}}

  def admit(text, %State{phase: %Waiting{}} = state), do: {:ok, %{state | pending_compact: text}}

  @spec submit(State.t()) :: State.t()
  def submit(
        %State{
          phase: %Preparing{
            turn: %Turn{compact: text} = turn,
            provider: %Up{pid: pid} = provider
          }
        } = state
      )
      when is_binary(text) do
    from = ask(state, pid, {:compact, turn.id, text}, :reply)
    %{state | phase: %Sending{turn: turn, provider: provider, pending: from}}
  end

  def submit(state), do: state

  @spec unsupported(State.t()) :: State.t()
  def unsupported(state),
    do: state |> emit(:notice, %{text: @unsupported}) |> Wait.finish({:done, :end_turn, %{}})

  @spec outcome(State.t(), {:done, Helyx.Message.stop_reason(), map()}) ::
          {:done, Helyx.Message.stop_reason(), map()} | {:error, String.t()}
  def outcome(%State{phase: %{turn: %Turn{compact: text}}}, _done) when is_binary(text),
    do: {:error, "the provider reported no compaction"}

  def outcome(_state, done), do: done
end
