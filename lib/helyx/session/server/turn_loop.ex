defmodule Helyx.Session.Server.TurnLoop do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 3]
  import Helyx.Session.Server.Flow, only: [is_turn: 1]

  alias Helyx.Session.{Id, Input, Queue, Turn}
  alias Helyx.Session.Server.{Compaction, Connect, IdleStop, Prepare, Records, Settle, State}
  alias Helyx.Session.Server.Flow
  alias Helyx.Session.Server.Flow.{Idle, Live, Preparing, Provider, Sending, Suspended, Waiting}
  alias Helyx.Session.Server.{Steering, Summary, TurnInactivity, Wait}

  # Queue new client inputs during Waiting so a turn cannot start while releases finish.
  def admit(op, user, at_most, %State{} = state) do
    if admit_compatible?(op, at_most, state),
      do: admit_checked(op, user, at_most, state),
      else: {{:error, :mode_exceeded}, state}
  end

  defp admit_compatible?(_op, nil, _state), do: true

  defp admit_compatible?(:steer, at_most, %State{phase: %{turn: %Turn{} = turn}} = state) do
    Input.modes_at_most?(State.modes(state), at_most) and
      Input.modes_at_most?(turn.modes, at_most)
  end

  defp admit_compatible?(_op, at_most, %State{} = state),
    do: Input.modes_at_most?(State.modes(state), at_most)

  defp admit_checked(_op, user, _at_most, %State{phase: %Idle{}} = state),
    do: {:ok, begin_turn(state, [user])}

  defp admit_checked(_op, _user, _at_most, %State{phase: %Suspended{}} = state),
    do: {{:error, :turn_suspended}, state}

  defp admit_checked(
         _op,
         _user,
         _at_most,
         %State{phase: %Waiting{wait: %Wait{suspended: %Suspended{}}}} = state
       ),
       do: {{:error, :turn_suspended}, state}

  defp admit_checked(:prompt, _user, _at_most, %State{phase: %{turn: %Turn{}}} = state),
    do: {{:error, :turn_running}, state}

  defp admit_checked(:steer, user, at_most, state),
    do: Steering.steer(state, user, at_most)

  defp admit_checked(_op, user, at_most, state),
    do: Steering.queue(state, :follow_ups, user, at_most)

  @spec handle(term(), State.t()) :: State.t()
  def handle(
        {:stream_event, turn_id, :turn_start},
        %State{phase: %Idle{provider: %Provider{status: :up} = provider}} = state
      ),
      do: start_provider_turn(state, provider, turn_id)

  def handle(
        {:stream_end, turn_id, terminal},
        %State{phase: %{turn: %Turn{id: turn_id}}} = state
      ),
      do: end_turn(terminal, state)

  def handle(
        {:provider_ready, pid},
        %State{phase: %{provider: %Provider{status: :connecting, pid: pid} = provider} = phase} =
          state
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
        %State{idle: ref, phase: %Idle{provider: %Provider{status: :up, pid: pid} = provider}} =
          state
      ) do
    from = ask(state, pid, :idle_close, :close)
    %{state | idle: nil, phase: %Waiting{wait: %Wait{reply: from}, provider: provider}}
  end

  def handle(
        {:provider_down, pid, reason},
        %State{phase: %{provider: %Provider{pid: pid} = provider}} = state
      ),
      do: provider_down(state, provider, reason)

  def handle(
        {:DOWN, _ref, :process, pid, reason},
        %State{phase: %{turn: %Turn{prepare: {_task_ref, pid, _messages}}}} = state
      ),
      do: Prepare.prepared(state, {:error, Prepare.down_reason(reason)})

  def handle({:stream_event, _id, :turn_start}, state), do: state
  def handle({:stream_end, _turn_id, _terminal}, state), do: state
  def handle({:provider_ready, _pid}, state), do: state

  def handle({:provider_down, _pid, _reason}, %State{phase: %Suspended{}} = state),
    do: IdleStop.arm(state)

  def handle({:provider_down, _pid, _reason}, state), do: state
  def handle({_ref, {:prepared, _result}}, state), do: state
  def handle({:need_context, _turn_id}, state), do: state
  def handle({:provider_reply, _from, _kind, _reply}, state), do: state
  def handle({:timeout, _ref, :idle_close}, state), do: state
  def handle({:timeout, _ref, :idle_stop}, state), do: state
  def handle({:timeout, _ref, :turn_inactivity}, state), do: state
  def handle({:DOWN, _ref, :process, _pid, _reason}, state), do: state

  # Mark provider dying while its handles release asynchronously so no new request uses it.
  @spec provider_dying(State.t(), pid()) :: State.t()
  def provider_dying(%State{phase: %Idle{provider: %Provider{pid: pid} = provider}} = state, pid),
    do: %{state | phase: %Waiting{wait: %Wait{}, provider: Flow.dying(provider)}}

  def provider_dying(
        %State{phase: %{provider: %Provider{pid: pid} = provider} = phase} = state,
        pid
      ),
      do: %{state | phase: %{phase | provider: Flow.dying(provider)}}

  def provider_dying(state, _pid), do: state

  defp begin_turn(%State{} = state, users) do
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
      tool_modes: turn_modes
    }

    state = Steering.open(open_turn(Steering.count(state, users), turn, %{}))
    call_provider(Enum.reduce(users, state, &Records.append_user(&2, &1)))
  end

  defp start_provider_turn(%State{} = state, provider, turn_id) do
    turn_modes = provider.modes || State.modes(state)

    turn = %Turn{
      id: turn_id,
      model: provider.model,
      provider: state.provider,
      modes: turn_modes,
      tool_modes: turn_modes
    }

    phase = %Live{turn: Turn.open(turn, length(state.transcript)), provider: provider}
    Steering.open(emit(%{state | phase: phase}, :turn_start, %{origin: :provider}))
  end

  @doc false
  def resume_suspended(%State{} = state, %Turn{} = turn) do
    phase = %Preparing{turn: turn, provider: :none}
    call_provider(%{state | phase: phase})
  end

  defp open_turn(%State{phase: %Idle{provider: provider}} = state, turn, data) do
    phase = %Preparing{turn: Turn.open(turn, length(state.transcript)), provider: provider}
    emit(%{state | phase: phase}, :turn_start, data)
  end

  defp call_provider(state, mode \\ :reuse)

  defp call_provider(
         %State{phase: %Preparing{turn: %Turn{prepare: nil, context: nil}}} = state,
         mode
       ) do
    case Connect.run(state, mode) do
      %State{phase: %Preparing{turn: %Turn{prepare: nil, context: nil}}} = state ->
        Prepare.start(state, :auto)

      state ->
        state
    end
  end

  defp call_provider(state, mode), do: Connect.run(state, mode)

  # Append queued steers/ends as part of the prompt.
  def submit(
        %State{
          phase: %Preparing{
            turn: %Turn{context: context},
            provider: %Provider{status: :up, pid: pid} = provider
          }
        } = state
      )
      when context != nil do
    {steers, %State{phase: %{turn: turn}} = state} = Steering.append_steers(state)
    context = %{context | messages: context.messages ++ steers}
    from = ask(state, pid, {:turn, turn.id, context}, :reply)
    turn = %{turn | context: nil}
    %{state | phase: %Sending{turn: turn, provider: provider, pending: from}}
  end

  def submit(state), do: Compaction.submit(state)

  defp provider_down(%State{phase: %Waiting{wait: wait} = phase} = state, _provider, _reason) do
    phase = %{phase | provider: :none, wait: %{wait | reply: nil}}
    progress(Steering.provider_down(%{state | phase: phase}))
  end

  # If a provider from an earlier turn dies during Preparing, clear the dead provider
  # before reconnecting so a subsequent Connect failure does not wait for a second :DOWN.
  defp provider_down(
         %State{phase: %Preparing{turn: %Turn{id: id}} = phase} = state,
         %Provider{turn: started_by},
         _reason
       )
       when started_by != id do
    state = %{Steering.provider_down(state) | phase: %{phase | provider: :none}}
    call_provider(state, :restart)
  end

  defp provider_down(%State{phase: %{turn: %Turn{}}} = state, _provider, reason),
    do: progress(Steering.provider_down(Wait.finish(state, {:error, reason}, :none)))

  defp provider_down(%State{phase: %Idle{} = phase} = state, _provider, _reason),
    do: settle(Steering.provider_down(%{state | phase: Flow.no_provider(phase)}))

  # Defer abort reply until Wait completes since handle release can exceed normal call timeouts.
  def abort(%State{phase: %Idle{}} = state, from) do
    state = Steering.abort(state)
    GenServer.reply(from, :ok)
    state
  end

  def abort(%State{phase: %Suspended{}} = state, from),
    do: Helyx.Session.Server.Suspended.abort(state, from)

  def abort(%State{phase: %Waiting{wait: %Wait{suspended: %Suspended{}}}} = state, from) do
    GenServer.reply(from, {:error, :stopping})
    state
  end

  def abort(%State{phase: %Waiting{}} = state, from), do: progress(Wait.abort(state, from))

  def abort(%State{phase: %{turn: %Turn{}}} = state, from) do
    state = Wait.finish(state, :aborted)
    progress(put_in(state.phase.wait.callers, [from]))
  end

  def prepare_stop(%State{phase: %Idle{}} = state, from) do
    state = Steering.abort(state)
    GenServer.reply(from, :ok)
    state
  end

  def prepare_stop(%State{phase: %Waiting{}} = state, from),
    do: progress(Wait.prepare_stop(state, from))

  def prepare_stop(%State{phase: %{turn: %Turn{}}} = state, from) do
    state = Wait.finish(state, :aborted)
    progress(put_in(state.phase.wait.stop_callers, [from]))
  end

  def progress(%State{phase: %Waiting{provider: %Provider{status: :dying}}} = state), do: state

  def progress(%State{phase: %Waiting{}, summary_call: %Summary{}} = state), do: state

  def progress(%State{phase: %Waiting{wait: %Wait{settle: :revoke} = wait}} = state)
      when wait.cleanup == nil and wait.reply == nil,
      do: Settle.revoke(state)

  def progress(%State{phase: %Waiting{wait: %Wait{settle: {:due, _, _}} = wait}} = state)
      when wait.cleanup == nil and wait.reply == nil,
      do: Settle.start(state)

  def progress(
        %State{
          phase: %Waiting{
            wait:
              %Wait{cleanup: nil, reply: nil, settle: nil, suspended: %Suspended{} = susp} = wait
          }
        } = state
      ) do
    Enum.each(wait.callers, &GenServer.reply(&1, wait.reply_value))
    Enum.each(wait.stop_callers, &GenServer.reply(&1, :ok))
    %{state | phase: susp}
  end

  def progress(
        %State{
          phase: %Waiting{wait: %Wait{cleanup: nil, reply: nil, settle: nil} = wait} = phase
        } = state
      ) do
    Enum.each(wait.callers, &GenServer.reply(&1, wait.reply_value))
    Enum.each(wait.stop_callers, &GenServer.reply(&1, :ok))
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

  # A provider started with another model, modes, provider module, or tool set closes on idle.
  defp close_switched(%State{phase: %Idle{provider: %Provider{pid: pid} = provider}} = state) do
    if provider_stale?(provider, state) do
      ask(state, pid, :close, :close)
      %{state | phase: %Waiting{wait: %Wait{}, provider: Flow.dying(provider)}}
    else
      state
    end
  end

  defp close_switched(state), do: state

  defp provider_stale?(provider, state) do
    current_mod =
      case Helyx.Core.resolve_provider(state.core, state.model.provider) do
        {:ok, %{module: mod}} -> mod
        {:error, _} -> nil
      end

    provider.model != state.model or
      provider.modes != State.modes(state) or
      provider.module != current_mod or
      provider.fixed_tools_version != state.registry.fixed_version
  end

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
      {[], state} ->
        cond do
          pending_queue?(state.queue) -> start_queued(state)
          Queue.wake?(state.queue) -> begin_turn(state, [])
          true -> state
        end

      {users, state} ->
        begin_turn(state, users)
    end
  end

  defp pending_queue?(%Queue{steers: steers, follow_ups: follow_ups, continue: continue}),
    do: steers != [] or follow_ups != [] or continue != nil

  defp end_turn({:done, %{stop_reason: stop_reason, usage: usage}}, state),
    do: progress(Wait.finish(state, Compaction.outcome(state, {:done, stop_reason, usage})))

  defp end_turn({:error, reason}, state), do: fail_turn(reason, state)

  def stop_provider(%State{phase: %{provider: %Provider{pid: pid} = provider}} = state, reason) do
    Process.exit(pid, {:shutdown, reason})
    progress(Wait.finish(state, {:error, reason}, Flow.dying(provider)))
  end

  def fail_turn(reason, state), do: progress(Wait.finish(state, {:error, reason}))
end

defmodule Helyx.Session.Server.Connect do
  @moduledoc false

  alias Helyx.Session.{Input, ProviderProcess, Runs, Transcript, Turn}
  alias Helyx.Session.Server.Flow.{Idle, Preparing, Provider}
  alias Helyx.Session.Server.{State, TurnLoop, Wait}

  @spec run(State.t(), :reuse | :restart) :: State.t()
  def run(state, mode \\ :reuse)

  def run(%State{phase: %Preparing{turn: turn} = phase} = state, mode) do
    with {:ok, info} <- Helyx.Core.resolve_provider(state.core, turn.model.provider),
         :ok <-
           Input.limit(
             info.max_output_tokens? or state.init.max_output_tokens == nil,
             turn.model.provider
           ),
         :ok <-
           Input.check_tools_support(
             state.registry.only != nil,
             info.native_tools?,
             turn.model.provider
           ) do
      turn = %{turn | provider: info.module}

      state_provider =
        if turn.model.provider == state.model.provider, do: info.module, else: state.provider

      state = %{state | provider: state_provider, phase: %{phase | turn: turn}}
      connect_or_reuse(state, mode)
    else
      {:error, reason} ->
        fail_provider(state, phase, reason)
    end
  end

  defp fail_provider(state, %{provider: %Provider{}}, reason),
    do: TurnLoop.stop_provider(state, reason)

  defp fail_provider(state, _phase, reason),
    do: TurnLoop.fail_turn(reason, state)

  defp connect_or_reuse(
         %State{
           registry: %{fixed_version: version},
           phase: %Preparing{
             turn: %Turn{model: model, modes: modes, provider: mod},
             provider: %Provider{
               status: status,
               model: model,
               modes: modes,
               module: mod,
               fixed_tools_version: version
             }
           }
         } = state,
         :reuse
       )
       when status in [:connecting, :up],
       do: state

  defp connect_or_reuse(
         %State{phase: %Preparing{provider: %Provider{pid: pid}, turn: turn} = phase} = state,
         _mode
       ) do
    if Process.alive?(pid), do: Process.exit(pid, {:shutdown, :provider_replaced})
    state = Helyx.Session.Server.Steering.provider_down(state)
    start(state, %{phase | provider: :none}, turn)
  end

  defp connect_or_reuse(%State{phase: %Preparing{turn: turn} = phase} = state, _mode),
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

    case Runs.start_provider(state, turn.provider, ProviderProcess.run(args)) do
      {:ok, pid, state} ->
        send(pid, :start)

        provider = %Provider{
          status: :connecting,
          pid: pid,
          model: turn.model,
          turn: turn.id,
          resumed: resumed,
          modes: turn.modes,
          module: turn.provider,
          fixed_tools_version: state.registry.fixed_version
        }

        %{state | phase: %{phase | provider: provider}}

      {:error, text, state} ->
        TurnLoop.progress(Wait.finish(state, {:error, text}, :none))
    end
  end

  @spec arm_idle(State.t()) :: State.t()
  def arm_idle(%State{phase: %Idle{provider: %Provider{status: :up}}} = state) do
    if state.idle, do: :erlang.cancel_timer(state.idle)
    %{state | idle: :erlang.start_timer(state.provider_ms.idle, self(), :idle_close)}
  end

  def arm_idle(state), do: state
end

defmodule Helyx.Session.Server.Compaction do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 3]

  alias Helyx.Session.Server.Flow.{Idle, Preparing, Provider, Sending, Waiting}
  alias Helyx.Session.Server.{State, TurnLoop, Wait}
  alias Helyx.Session.Turn

  @unsupported "this provider keeps no history of its own, and the compaction plugin " <>
                 "made no summary, so there is nothing to compact"

  @spec admit(String.t(), State.t()) :: {:ok | {:error, :turn_running}, State.t()}
  def admit(_text, %State{phase: %{turn: %Turn{compact: compact}}} = state) when compact != nil,
    do: {{:error, :turn_running}, state}

  def admit(_text, %State{pending_compact: compact} = state) when compact != nil,
    do: {{:error, :turn_running}, state}

  def admit(_text, %State{phase: %Helyx.Session.Server.Flow.Suspended{}} = state),
    do: {{:error, :turn_suspended}, state}

  def admit(
        _text,
        %State{
          phase: %Waiting{
            wait: %Wait{suspended: %Helyx.Session.Server.Flow.Suspended{}}
          }
        } = state
      ),
      do: {{:error, :turn_suspended}, state}

  def admit(text, %State{phase: %Idle{}} = state),
    do: {:ok, TurnLoop.settle(%{state | pending_compact: text})}

  def admit(text, %State{phase: %{turn: %Turn{}}} = state),
    do: {:ok, TurnLoop.progress(%{Wait.finish(state, :aborted) | pending_compact: text})}

  def admit(text, %State{phase: %Waiting{}} = state), do: {:ok, %{state | pending_compact: text}}

  @spec submit(State.t()) :: State.t()
  def submit(
        %State{
          phase: %Preparing{
            turn: %Turn{compact: text} = turn,
            provider: %Provider{status: :up, pid: pid} = provider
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
