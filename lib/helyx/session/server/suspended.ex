defmodule Helyx.Session.Server.Suspended do
  @moduledoc false
  # Runtime orchestration for durable mid-turn suspension (`%Flow.Suspended{}`):
  # parking tool calls or approval asks during Live, entering suspended state
  # once sibling calls flush, accepting durable deliveries/answers (both while
  # siblings run and while suspended), scheduling resumed calls through the
  # turn's real `ToolQueue` and `{:call, call_id}` runner, TTL expiry, and clean
  # abort/unload.

  import Helyx.Session.Server.Events, only: [emit: 4]
  import Helyx.Session.Server.State, only: [ask: 4]

  alias Helyx.Message.ToolCall
  alias Helyx.Provider, as: ProviderBehaviour
  alias Helyx.Session.{Id, Input, Progress, Runs, Suspension, ToolQueue, ToolRegistry}
  alias Helyx.Session.Server.{Asks, Calls, Executions, Flow, IdleStop, Records, State}
  alias Helyx.Session.Server.Flow.{Provider, Suspended}
  alias Helyx.Session.Server.{Steering, ToolRuns, TurnInactivity, TurnLoop, UIBlocks, Wait}
  alias Helyx.Session.Suspension.Item
  alias Helyx.Session.{Transcript, Turn}

  @expired_tool_error "suspended tool call expired"
  @expired_turn_error "suspended turn expired"
  # Covers bundled MCP source startup timeout (30s) plus margin.
  @default_sources_wait_ms 35_000

  @doc "Builds the real `%Turn{}` backing `%Flow.Suspended{}` so `ToolQueue` and full tool APIs work."
  @spec build_turn(State.t(), Suspension.t()) :: Turn.t()
  def build_turn(%State{} = state, %Suspension{} = susp) do
    strictest = Input.strictest_modes(susp.modes, State.modes(state))

    provider_mod =
      case Helyx.Core.resolve_provider(state.core, susp.model.provider) do
        {:ok, info} -> info.module
        {:error, _} -> nil
      end

    Turn.new(
      id: susp.turn_id,
      model: susp.model,
      provider: provider_mod,
      modes: strictest,
      tool_modes: strictest
    )
    |> Turn.open(susp.start)
  end

  @doc """
  Called right after `Open` loads a session: persists any mode narrowing from
  resume options, resolves crashed `:executing` items as interrupted, handles
  offline TTL expiries, and replays durably accepted deliveries/answers.
  """
  @spec on_open(State.t()) :: State.t()
  def on_open(%State{phase: %Suspended{suspension: %Suspension{}}} = state) do
    state
    |> narrow_modes_on_open()
    |> resolve_crashed_executing()
    |> check_expiry(:on_open)
    |> finish_or_replay_on_open()
  end

  def on_open(state), do: state

  defp narrow_modes_on_open(
         %State{phase: %Suspended{suspension: %Suspension{} = susp, turn: turn}} = state
       ) do
    strictest = Input.strictest_modes(susp.modes, State.modes(state))

    if strictest == susp.modes do
      state
    else
      susp = %{susp | modes: strictest}
      turn = %{turn | modes: strictest, tool_modes: strictest}
      state = state |> put_phase(susp, turn) |> Records.update_suspended_modes(strictest)
      if state.save == :stopped, do: fail_persistence(state, susp, :on_open), else: state
    end
  end

  @doc """
  Attempts to durably park a running tool call that returned `{:suspend_tool, spec}` or
  `{:suspend_hook, spec}`. Fails closed with a deterministic tool error when the provider
  is not suspendable, persistence is unavailable, or the suspend spec is invalid.
  """
  @spec park_call(State.t(), String.t(), {:suspend_tool | :suspend_hook, map()}) :: State.t()
  def park_call(%State{phase: %{turn: %Turn{} = turn}} = state, call_id, {kind, spec}) do
    with :ok <- check_suspendable(state, turn),
         {:ok, item} <- build_item(state, turn, call_id, kind, spec),
         {:ok, state} <- persist_parked(state, turn, item) do
      complete_park(state, turn, call_id, item)
    else
      {:error, reason, next_state} ->
        ToolRuns.result(next_state, call_id, {:error, reason})

      {:error, reason} ->
        ToolRuns.result(state, call_id, {:error, reason})
    end
  end

  @doc "Persists narrowed turn modes while a live turn already has parked items."
  @spec persist_live_modes(State.t()) :: State.t()
  def persist_live_modes(%State{phase: %{turn: %Turn{parked: [_ | _]} = turn}} = state) do
    strictest = Input.strictest_modes(turn.tool_modes || turn.modes, State.modes(state))
    Records.update_suspended_modes(state, strictest)
  end

  def persist_live_modes(state), do: state

  @doc "Transitions from `%Flow.Live{}` into `%Flow.Suspended{}` after sibling results flushed."
  @spec enter(State.t()) :: State.t()
  def enter(%State{phase: %{turn: %Turn{parked: [_ | _] = parked} = turn} = phase} = state) do
    TurnInactivity.cancel(turn)
    state = state |> Steering.suspend() |> close_provider_for_suspend(phase.provider)

    susp = live_suspension(state, turn, parked)

    state =
      if susp.modes != turn.modes,
        do: Records.update_suspended_modes(state, susp.modes),
        else: state

    if state.save == :stopped do
      fail_persistence(state, susp, :live)
    else
      susp_turn = build_turn(state, susp)
      state = %{state | phase: %Suspended{suspension: susp, turn: susp_turn}}
      state = emit(state, turn.id, :turn_suspended, Suspension.event_data(parked))

      state
      |> enqueue_accepted_items(:defer_sources)
      |> arm_timer()
      |> IdleStop.arm()
    end
  end

  def enter(state), do: state

  @doc "Cancels any in-turn parked items when an active turn aborts or fails before entering Suspended."
  @spec cancel_turn_parked(State.t(), Turn.t()) :: State.t()
  def cancel_turn_parked(state, %Turn{parked: []}), do: state

  def cancel_turn_parked(state, %Turn{parked: parked} = turn) do
    state = Records.clear_suspension(state)

    Enum.reduce(parked, state, fn
      %Item{ask_id: ask_id, stage: :waiting}, acc when is_binary(ask_id) ->
        emit(acc, turn.id, :ask_end, %{ask_id: ask_id, outcome: :ended})

      _item, acc ->
        acc
    end)
  end

  @doc "Narrows and durably persists modes when `set_mode/2` tightens permissions while suspended."
  @spec narrow_modes(State.t()) :: State.t()
  def narrow_modes(
        %State{phase: %Suspended{suspension: %Suspension{} = susp, turn: %Turn{} = turn}} = state
      ) do
    strictest = Input.strictest_modes(susp.modes, State.modes(state))

    if strictest == susp.modes do
      state
    else
      susp = %{susp | modes: strictest}
      turn = %{turn | modes: strictest, tool_modes: strictest}
      state = state |> put_phase(susp, turn) |> Records.update_suspended_modes(strictest)
      if state.save == :stopped, do: fail_persistence(state, susp, :live), else: state
    end
  end

  def narrow_modes(
        %State{
          phase:
            %Flow.Waiting{
              wait:
                %Wait{
                  suspended: %Suspended{suspension: %Suspension{} = susp, turn: %Turn{} = turn}
                } =
                  wait
            } = phase
        } = state
      ) do
    strictest = Input.strictest_modes(susp.modes, State.modes(state))

    if strictest == susp.modes do
      state
    else
      next_suspended = %Suspended{
        suspension: %{susp | modes: strictest},
        turn: %{turn | modes: strictest, tool_modes: strictest}
      }

      %{state | phase: %{phase | wait: %{wait | suspended: next_suspended}}}
      |> Records.update_suspended_modes(strictest)
    end
  end

  def narrow_modes(state), do: state

  @doc "Marks an approved tool item as `:executing` right before invoking `tool.run/2`."
  @spec mark_executing(State.t(), String.t(), pid()) ::
          {:ok | {:error, String.t()}, State.t()}
  def mark_executing(
        %State{phase: %Suspended{suspension: %Suspension{} = susp, turn: %Turn{} = turn}} = state,
        call_id,
        pid
      ) do
    if Runs.turn_task?(state.runs, susp.turn_id, pid) do
      persist_executing(state, susp, turn, call_id)
    else
      {{:error, "tool call is not running"}, state}
    end
  end

  def mark_executing(state, _call_id, _pid),
    do: {{:error, "session is not suspended"}, state}

  defp persist_executing(state, susp, turn, call_id) do
    case Enum.find(susp.items, &(&1.call_id == call_id)) do
      %Item{} = item ->
        state = Records.mark_suspended_executing(state, call_id)

        if state.save == :stopped do
          {{:error, Runs.persistence_refusal()}, state}
        else
          next_item = %{item | stage: :executing, accepted: nil}
          next_susp = %{susp | items: replace_item(susp.items, call_id, next_item)}
          {:ok, put_phase(state, next_susp, turn)}
        end

      nil ->
        {{:error, "tool call is no longer suspended"}, state}
    end
  end

  @doc "Called when dynamic tool sources register tools or exit so deferred accepted replays proceed."
  @spec sources_updated(State.t()) :: State.t()
  def sources_updated(%State{phase: %Suspended{suspension: %Suspension{} = susp}} = state) do
    if state.save == :stopped do
      fail_persistence(state, susp, :live)
    else
      mode =
        if ToolRegistry.sources_pending?(state.registry, state.sources),
          do: :defer_sources,
          else: :force

      state |> enqueue_accepted_items(mode) |> IdleStop.arm()
    end
  end

  def sources_updated(state), do: state

  @doc "Fallback timer firing when a dynamic tool source did not register a deferred tool in time."
  @spec sources_timeout(State.t(), reference()) :: State.t()
  def sources_timeout(
        %State{phase: %Suspended{suspension: %Suspension{sources_timer: ref} = susp, turn: turn}} =
          state,
        ref
      ) do
    if state.save == :stopped do
      fail_persistence(state, susp, :live)
    else
      next_items = mark_deferred_timed_out(state, susp.items, turn.tool_queue)

      state
      |> put_phase(%{susp | items: next_items, sources_timer: nil}, turn)
      |> enqueue_accepted_items(:defer_sources)
      |> IdleStop.arm()
    end
  end

  def sources_timeout(state, _ref), do: state

  defp mark_deferred_timed_out(state, items, tool_queue) do
    Enum.map(items, fn
      %Item{stage: :accepted, call_id: cid, tool: tool_name} = item ->
        if not ToolQueue.open?(tool_queue, cid) and Runs.lookup_tool(state, tool_name) == :error,
          do: %{item | source_timed_out?: true},
          else: item

      other ->
        other
    end)
  end

  @doc "Delivers an external tool result for a parked tool call by `token` (while Live or Suspended)."
  @spec deliver_result(State.t(), String.t(), term()) ::
          {:ok
           | {:error,
              :not_suspended
              | :stopping
              | :unknown_token
              | :expired
              | :invalid_result
              | :persistence_failed}, State.t()}
  def deliver_result(%State{phase: %Suspended{}} = state, token, raw_result) do
    with :ok <- check_token_input(token),
         {:ok, normalized} <- Suspension.validate_delivery_result(raw_result) do
      deliver_to_suspended(state, token, normalized)
    else
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  def deliver_result(%State{phase: %{turn: %Turn{parked: [_ | _]}}} = state, token, raw_result) do
    with :ok <- check_token_input(token),
         {:ok, normalized} <- Suspension.validate_delivery_result(raw_result) do
      deliver_to_live_parked(state, token, normalized)
    else
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  def deliver_result(
        %State{phase: %Flow.Waiting{wait: %Wait{suspended: %Suspended{}}}} = state,
        _token,
        _result
      ),
      do: {{:error, :stopping}, state}

  def deliver_result(%State{} = state, _token, _result),
    do: {{:error, :not_suspended}, state}

  @doc "Answers a durable ask (`kind: :tool` with `ask:` or `kind: :approval_ask`) while Live or Suspended."
  @spec answer(State.t(), String.t(), map()) ::
          {:ok | {:error, :not_waiting | :persistence_failed}, State.t()}
  def answer(%State{phase: %Suspended{suspension: %Suspension{}}} = state, ask_id, answer) do
    state = check_expiry(state, :live)

    case state.phase do
      %Suspended{suspension: %Suspension{} = susp} ->
        case find_waiting_by_ask(susp.items, ask_id) do
          nil ->
            {{:error, :not_waiting}, state}

          %Item{} = item ->
            accept_suspended(state, susp, item, {:answer, answer}, :answered)
        end

      _expired ->
        {{:error, :not_waiting}, state}
    end
  end

  def answer(%State{phase: %{turn: %Turn{parked: [_ | _] = parked} = turn}} = state, ask_id, ans) do
    case find_waiting_by_ask(parked, ask_id) do
      nil ->
        {{:error, :not_waiting}, state}

      %Item{} = item ->
        if expired_item?(item, System.system_time(:millisecond)),
          do: {{:error, :not_waiting}, state},
          else: accept_live_parked(state, turn, item, {:answer, ans}, :answered)
    end
  end

  def answer(state, _ask_id, _answer), do: {{:error, :not_waiting}, state}

  @doc "Handles completion of a resumed `{:call, call_id}` task scheduled via `turn.tool_queue`."
  @spec call_done(State.t(), String.t(), term()) :: State.t()
  def call_done(
        %State{phase: %Suspended{suspension: %Suspension{} = susp, turn: %Turn{} = turn}} = state,
        call_id,
        result
      ) do
    {state, snapshot} = Calls.sync_plugins(state)
    concurrent? = fn name -> match?({_tool, true}, state.registry.tools[name]) end

    {queue, effects} = ToolQueue.park(turn.tool_queue, call_id, concurrent?)
    turn = %{turn | tool_queue: queue}

    state =
      state
      |> put_phase(susp, turn)
      |> Progress.clear_call(call_id)
      |> Asks.call_end(call_id)
      |> UIBlocks.call_end(call_id)

    state =
      case Enum.find(susp.items, &(&1.call_id == call_id)) do
        nil -> state
        %Item{} = item -> apply_resolution(state, item, result)
      end

    state
    |> continue_after_call(effects, snapshot)
    |> maybe_finish_suspension()
  end

  def call_done(state, _call_id, _result), do: state

  defp continue_after_call(
         %State{phase: %Suspended{suspension: susp}} = state,
         effects,
         snapshot
       ) do
    if state.save == :stopped do
      fail_persistence(state, susp, :live)
    else
      state
      |> run_queued_effects(effects, snapshot, :defer_sources)
      |> enqueue_accepted_items(:defer_sources)
    end
  end

  defp continue_after_call(state, _effects, _snapshot), do: state

  @doc "Handles TTL expiry timer firing."
  @spec expired_timeout(State.t(), reference()) :: State.t()
  def expired_timeout(
        %State{phase: %Suspended{suspension: %Suspension{timer: ref} = susp, turn: turn}} = state,
        ref
      ) do
    state
    |> put_phase(%{susp | timer: nil}, turn)
    |> check_expiry(:live)
    |> IdleStop.arm()
  end

  def expired_timeout(state, _ref), do: state

  @doc "Unloads a suspended session cleanly without cancelling its durable suspension in Store."
  @spec prepare_stop(State.t(), GenServer.from()) :: State.t()
  def prepare_stop(
        %State{phase: %Suspended{suspension: %Suspension{} = susp, turn: turn}} = state,
        from
      ) do
    cancel_timers(susp)
    {_revoked_ids, releasing?, state} = Runs.revoke(state, susp.turn_id)

    idle_suspended = %Suspended{
      suspension: %{susp | timer: nil, sources_timer: nil},
      turn: %{turn | tool_queue: %ToolQueue{}}
    }

    if releasing? do
      cleanup = %{turn_id: susp.turn_id, scope: :all, revoked_ids: [], error: nil}

      wait = %Wait{
        cleanup: cleanup,
        turn: susp.turn_id,
        stop_callers: [from],
        suspended: idle_suspended
      }

      %{state | phase: %Flow.Waiting{wait: wait, provider: :none}}
    else
      GenServer.reply(from, :ok)
      %{state | phase: idle_suspended}
    end
  end

  @doc "Aborts a durably suspended turn cleanly, cancelling remaining parked items, asks, and queue."
  @spec abort(State.t(), GenServer.from()) :: State.t()
  def abort(%State{phase: %Suspended{suspension: %Suspension{} = susp}} = state, from) do
    cancel_timers(susp)
    state = Asks.finish(state)
    {revoked_ids, releasing?, state} = Runs.revoke(state, susp.turn_id)

    specs =
      Enum.map(susp.items, fn item ->
        {item_call(item), item.execution_id, Helyx.Session.aborted_result(), []}
      end)

    call_ids = Enum.map(susp.items, & &1.call_id)
    state = Records.complete_suspended_calls(state, susp.turn_id, specs, call_ids, true, false)
    state = emit_waiting_ask_ends(state, susp)

    {reply_value, end_data} =
      if state.save == :stopped do
        {{:error, :persistence_failed}, %{outcome: :error, error: Runs.persistence_refusal()}}
      else
        {:ok, %{outcome: :aborted}}
      end

    state = Steering.abort(state)

    finish_failed_turn(
      state,
      susp.turn_id,
      revoked_ids,
      releasing?,
      end_data,
      [from],
      reply_value
    )
  end

  defp emit_waiting_ask_ends(state, %Suspension{turn_id: turn_id, items: items}) do
    Enum.reduce(items, state, fn
      %Item{ask_id: ask_id, stage: :waiting}, acc when is_binary(ask_id) ->
        emit(acc, turn_id, :ask_end, %{ask_id: ask_id, outcome: :ended})

      _item, acc ->
        acc
    end)
  end

  defp finish_failed_turn(state, turn_id, revoked_ids, true, end_data, callers, reply_value) do
    cleanup = %{turn_id: turn_id, scope: :all, revoked_ids: revoked_ids, error: nil}

    wait = %Wait{
      cleanup: cleanup,
      turn: turn_id,
      running: %{data: end_data, started_ms: System.monotonic_time(:millisecond)},
      callers: callers,
      reply_value: reply_value
    }

    %{state | phase: %Flow.Waiting{wait: wait, provider: :none}}
  end

  defp finish_failed_turn(state, turn_id, revoked_ids, false, end_data, callers, reply_value) do
    state = if revoked_ids == [], do: state, else: Steering.revoked(state, revoked_ids)
    state = emit(state, turn_id, :turn_end, end_data)
    Enum.each(callers, &GenServer.reply(&1, reply_value))
    TurnLoop.settle(%{state | phase: %Flow.Idle{provider: :none}})
  end

  defp fail_persistence(state, %Suspension{} = susp, mode \\ :live) do
    cancel_timers(susp)
    state = Asks.finish(state)
    {revoked_ids, releasing?, state} = Runs.revoke(state, susp.turn_id)
    state = close_open_items_in_memory(state, susp)

    if mode == :live do
      state = emit_waiting_ask_ends(state, susp)
      state = Steering.end_turn(state, susp.turn_id, false)
      data = %{outcome: :error, error: Runs.persistence_refusal()}
      finish_failed_turn(state, susp.turn_id, revoked_ids, releasing?, data, [], :ok)
    else
      state = if revoked_ids == [], do: state, else: Steering.revoked(state, revoked_ids)
      TurnLoop.settle(%{state | phase: %Flow.Idle{provider: :none}})
    end
  end

  defp close_open_items_in_memory(state, %Suspension{turn_id: turn_id, items: items}) do
    open_ids = state.transcript |> Transcript.open_calls() |> MapSet.new(& &1.id)

    unanswered =
      for %Item{call_id: cid} = item <- items,
          MapSet.member?(open_ids, cid),
          do: {item_call(item), item.execution_id, {:error, Runs.persistence_refusal()}, []}

    if unanswered == [],
      do: state,
      else: Records.complete_suspended_calls(state, turn_id, unanswered, [], true, false)
  end

  # -- Parking during Live --

  defp check_suspendable(%State{save: save}, %Turn{provider: provider, model: model}) do
    cond do
      not ProviderBehaviour.suspendable?(provider) ->
        {:error, "durable suspension is not supported by provider #{model.provider}"}

      not match?({:saving, _}, save) ->
        {:error, "durable suspension requires a persisted session store"}

      true ->
        :ok
    end
  end

  defp build_item(state, %Turn{parked: parked}, call_id, kind, spec) do
    with :ok <- check_item_capacity(parked),
         {:ok, {call, msg_id, place, exec_id}} <- resolve_persisted_call(state, call_id) do
      make_item(kind, spec, call, msg_id, place, exec_id, parked)
    end
  end

  defp check_item_capacity(parked) do
    if length(parked) < Suspension.max_items(),
      do: :ok,
      else: {:error, "too many suspended tool calls in one turn"}
  end

  defp resolve_persisted_call(state, call_id) do
    with {msg_id, open} <- Transcript.open_call_entries(state.transcript),
         {call, place} <- Enum.find(open, fn {c, _p} -> c.id == call_id end),
         {exec_id, _ui_id} <- Executions.active_info(state, call_id),
         exec_id = exec_id || Transcript.execution_id(msg_id, place),
         true <- is_binary(msg_id) and is_binary(exec_id) do
      {:ok, {call, msg_id, place, exec_id}}
    else
      _other ->
        {:error, "durable suspension requires a persisted assistant tool call"}
    end
  end

  defp make_item(:suspend_tool, spec, call, msg_id, place, exec_id, parked) do
    if Enum.any?(parked, &(&1.token == spec.token)) do
      {:error, "duplicate suspension token in turn"}
    else
      now = System.system_time(:millisecond)
      ask_id = if spec.ask, do: Id.new()

      {:ok,
       %Item{
         kind: :tool,
         call_id: call.id,
         tool: call.name,
         arguments: call.arguments,
         execution_id: exec_id,
         message_id: msg_id,
         position: place,
         token: spec.token,
         metadata: spec.metadata,
         ask_id: ask_id,
         request: spec.ask,
         hook_answers: Map.get(spec, :hook_answers, %{}),
         expires_at: Suspension.expires_at(spec.ttl_ms, now)
       }}
    end
  end

  defp make_item(:suspend_hook, spec, call, msg_id, place, exec_id, _parked) do
    now = System.system_time(:millisecond)

    {:ok,
     %Item{
       kind: :approval_ask,
       call_id: call.id,
       tool: call.name,
       arguments: call.arguments,
       execution_id: exec_id,
       message_id: msg_id,
       position: place,
       ask_id: Id.new(),
       request: spec.request,
       hook: Atom.to_string(spec.hook),
       hook_answers: Map.get(spec, :hook_answers, %{}),
       expires_at: Suspension.expires_at(spec.ttl_ms, now)
     }}
  end

  defp live_suspension(state, %Turn{} = turn, parked) do
    modes = Input.strictest_modes(turn.tool_modes || turn.modes, State.modes(state))

    %Suspension{
      turn_id: turn.id,
      message_id: hd(parked).message_id,
      model: turn.model,
      modes: modes,
      start: turn.start || 0,
      items: parked,
      any_delivered: Enum.any?(parked, &(&1.stage != :waiting))
    }
  end

  defp persist_parked(state, %Turn{parked: parked} = turn, item) do
    susp = live_suspension(state, turn, [item | parked])

    case Records.park_suspended_call(state, %{susp | items: []}, item) do
      {:ok, state} ->
        {:ok, state}

      {:error, :duplicate_token, state} ->
        {:error, "duplicate suspension token in session", state}

      {:error, :persistence_failed, state} ->
        {:error, Runs.persistence_refusal(), state}
    end
  end

  defp complete_park(state, %Turn{} = turn, call_id, %Item{} = item) do
    {state, snapshot} = Calls.sync_plugins(state)
    concurrent? = fn name -> match?({_tool, true}, state.registry.tools[name]) end
    {queue, effects} = ToolQueue.park(turn.tool_queue, call_id, concurrent?)

    turn = %{turn | tool_queue: queue, parked: turn.parked ++ [item]}
    state = %{state | phase: %{state.phase | turn: turn}}

    state =
      if is_binary(item.ask_id),
        do: emit(state, turn.id, :ask, Suspension.item_ask(item)),
        else: state

    state =
      state
      |> Asks.call_end(call_id)
      |> notify_provider_suspended(turn.id, call_id)

    Enum.reduce(effects, state, fn {:run, next_call}, acc ->
      ToolRuns.run_effect(acc, turn.id, next_call, snapshot)
    end)
  end

  defp notify_provider_suspended(
         %State{phase: %{provider: %Provider{status: :up, pid: pid}}} = state,
         turn_id,
         call_id
       ) do
    ask(state, pid, {:tool_suspended, turn_id, call_id}, :reply)
    state
  end

  defp notify_provider_suspended(state, _turn_id, _call_id), do: state

  defp close_provider_for_suspend(state, %Provider{pid: pid}) when is_pid(pid) do
    if Process.alive?(pid), do: Process.exit(pid, {:shutdown, :suspended})
    state
  end

  defp close_provider_for_suspend(state, _provider), do: state

  # -- Acceptance (Live & Suspended) --

  defp check_token_input(token),
    do: if(Suspension.valid_token?(token), do: :ok, else: {:error, :unknown_token})

  defp deliver_to_suspended(state, token, normalized) do
    state = check_expiry(state, :live)

    case state.phase do
      %Suspended{suspension: %Suspension{} = susp} ->
        case find_waiting_by_token(susp.items, token) do
          nil ->
            {{:error, :unknown_token}, state}

          %Item{} = item ->
            accept_suspended(state, susp, item, {:result, normalized}, :ended)
        end

      _expired ->
        {{:error, :expired}, state}
    end
  end

  defp deliver_to_live_parked(
         %State{phase: %{turn: %Turn{parked: parked} = turn}} = state,
         token,
         normalized
       ) do
    case find_waiting_by_token(parked, token) do
      nil ->
        {{:error, :unknown_token}, state}

      %Item{} = item ->
        if expired_item?(item, System.system_time(:millisecond)),
          do: {{:error, :expired}, state},
          else: accept_live_parked(state, turn, item, {:result, normalized}, :ended)
    end
  end

  defp accept_live_parked(state, %Turn{} = turn, %Item{} = item, delivery, ask_outcome) do
    state = Records.accept_suspended_call(state, item.call_id, delivery)

    if state.save == :stopped do
      {{:error, :persistence_failed}, state}
    else
      accepted_item = %{item | stage: :accepted, accepted: delivery}
      next_parked = replace_item(turn.parked, item.call_id, accepted_item)
      turn = %{turn | parked: next_parked}
      state = %{state | phase: %{state.phase | turn: turn}}
      state = maybe_emit_ask_end(state, turn.id, item, ask_outcome)
      {:ok, state}
    end
  end

  defp accept_suspended(
         %State{phase: %Suspended{turn: %Turn{} = turn}} = state,
         %Suspension{} = susp,
         %Item{} = item,
         delivery,
         ask_outcome
       ) do
    state = Records.accept_suspended_call(state, item.call_id, delivery)

    if state.save == :stopped do
      {{:error, :persistence_failed}, fail_persistence(state, susp, :live)}
    else
      accepted_item = %{item | stage: :accepted, accepted: delivery}

      next_susp = %{
        susp
        | items: replace_item(susp.items, item.call_id, accepted_item),
          any_delivered: true
      }

      state =
        state
        |> put_phase(next_susp, turn)
        |> maybe_emit_ask_end(susp.turn_id, item, ask_outcome)
        |> enqueue_item(accepted_item, :defer_sources)
        |> sync_sources_timer(:defer_sources)
        |> arm_timer()
        |> IdleStop.arm()

      {:ok, state}
    end
  end

  defp maybe_emit_ask_end(state, turn_id, %Item{ask_id: ask_id}, outcome)
       when is_binary(ask_id),
       do: emit(state, turn_id, :ask_end, %{ask_id: ask_id, outcome: outcome})

  defp maybe_emit_ask_end(state, _turn_id, _item, _outcome), do: state

  defp find_waiting_by_token(items, token) do
    Enum.find(items, fn %Item{kind: kind, token: t, stage: stage} ->
      kind == :tool and t == token and stage == :waiting
    end)
  end

  defp find_waiting_by_ask(items, ask_id) do
    Enum.find(items, fn %Item{ask_id: id, stage: stage} ->
      id == ask_id and stage == :waiting
    end)
  end

  defp expired_item?(%Item{expires_at: exp}, now) when is_integer(exp), do: exp <= now
  defp expired_item?(_item, _now), do: false

  # -- ToolQueue Scheduling & Resolution --

  defp enqueue_accepted_items(
         %State{save: :stopped, phase: %Suspended{suspension: %Suspension{} = susp}} = state,
         _source_mode
       ),
       do: fail_persistence(state, susp, :live)

  defp enqueue_accepted_items(
         %State{phase: %Suspended{suspension: %Suspension{items: items}}} = state,
         source_mode
       ) do
    state =
      Enum.reduce(items, state, fn
        %Item{stage: :accepted} = item, acc -> enqueue_item(acc, item, source_mode)
        _other, acc -> acc
      end)

    sync_sources_timer(state, source_mode)
  end

  defp enqueue_accepted_items(state, _source_mode), do: state

  defp enqueue_item(
         %State{phase: %Suspended{suspension: susp, turn: %Turn{} = turn}} = state,
         %Item{} = item,
         source_mode
       ) do
    cond do
      ToolQueue.open?(turn.tool_queue, item.call_id) ->
        state

      not ToolQueue.has_room?(turn.tool_queue) ->
        state

      defer_for_sources?(state, item, source_mode) ->
        state

      true ->
        enqueue_into_queue(state, susp, turn, item, source_mode)
    end
  end

  defp defer_for_sources?(_state, %Item{source_timed_out?: true}, _mode), do: false

  defp defer_for_sources?(state, %Item{tool: tool_name}, :defer_sources) do
    ToolRegistry.sources_pending?(state.registry, state.sources) and
      Runs.lookup_tool(state, tool_name) == :error
  end

  defp defer_for_sources?(_state, _item, _mode), do: false

  defp sync_sources_timer(
         %State{phase: %Suspended{suspension: %Suspension{} = susp, turn: %Turn{} = turn}} = state,
         :defer_sources
       ) do
    waiting_for_source? =
      Enum.any?(susp.items, fn
        %Item{stage: :accepted, call_id: cid} = item ->
          not ToolQueue.open?(turn.tool_queue, cid) and
            defer_for_sources?(state, item, :defer_sources)

        _other ->
          false
      end)

    cond do
      waiting_for_source? and susp.sources_timer == nil ->
        wait_ms =
          Application.get_env(:helyx, :suspension_sources_wait_ms, @default_sources_wait_ms)

        ref = :erlang.start_timer(wait_ms, self(), :suspension_sources_timeout)
        put_phase(state, %{susp | sources_timer: ref}, turn)

      not waiting_for_source? and is_reference(susp.sources_timer) ->
        cancel_timer(susp.sources_timer)
        put_phase(state, %{susp | sources_timer: nil}, turn)

      true ->
        state
    end
  end

  defp sync_sources_timer(
         %State{phase: %Suspended{suspension: %Suspension{sources_timer: ref} = susp, turn: turn}} =
           state,
         :force
       )
       when is_reference(ref) do
    cancel_timer(ref)
    put_phase(state, %{susp | sources_timer: nil}, turn)
  end

  defp sync_sources_timer(state, _mode), do: state

  defp enqueue_into_queue(state, susp, turn, item, source_mode) do
    {state, snapshot} = Calls.sync_plugins(state)
    concurrent_fn = fn name -> match?({_tool, true}, state.registry.tools[name]) end
    call = item_call(item)

    case ToolQueue.request(turn.tool_queue, call, 0, concurrent_fn.(call.name), concurrent_fn) do
      {:ok, {queue, effects}} ->
        state = put_phase(state, susp, %{turn | tool_queue: queue})
        run_queued_effects(state, effects, snapshot, source_mode)

      :open ->
        state
    end
  end

  defp run_queued_effects(state, effects, snapshot, source_mode) do
    Enum.reduce(effects, state, fn
      {:run, %ToolCall{id: call_id}}, %State{phase: %Suspended{suspension: susp}} = acc ->
        dispatch_queued_call(acc, susp, call_id, snapshot, source_mode)

      {:result, call_id, result}, %State{phase: %Suspended{suspension: susp}} = acc ->
        case Enum.find(susp.items, &(&1.call_id == call_id)) do
          %Item{} = item -> record_completed_item(acc, item, result)
          nil -> acc
        end
    end)
  end

  defp dispatch_queued_call(
         %State{phase: %Suspended{turn: %Turn{} = turn}} = state,
         susp,
         call_id,
         snapshot,
         source_mode
       ) do
    case Enum.find(susp.items, &(&1.call_id == call_id)) do
      %Item{stage: :accepted, accepted: delivery} = item ->
        if defer_for_sources?(state, item, source_mode) do
          redefer_queued_call(state, susp, turn, call_id, snapshot, source_mode)
        else
          state
          |> UIBlocks.request(call_id)
          |> Runs.run_resumed_tool(susp, item, delivery, snapshot)
        end

      _missing ->
        state
    end
  end

  defp redefer_queued_call(state, susp, turn, call_id, snapshot, source_mode) do
    concurrent? = fn name -> match?({_tool, true}, state.registry.tools[name]) end
    {queue, more} = ToolQueue.park(turn.tool_queue, call_id, concurrent?)

    state
    |> put_phase(susp, %{turn | tool_queue: queue})
    |> run_queued_effects(more, snapshot, source_mode)
    |> sync_sources_timer(source_mode)
  end

  defp apply_resolution(
         %State{phase: %Suspended{suspension: susp}} = state,
         item,
         {kind, spec}
       )
       when kind in [:suspend_tool, :suspend_hook] do
    other_items = Enum.reject(susp.items, &(&1.call_id == item.call_id))
    call = item_call(item)

    case make_item(
           kind,
           spec,
           call,
           item.message_id,
           item.position,
           item.execution_id,
           other_items
         ) do
      {:ok, next_item} -> persist_resuspended(state, item, next_item)
      {:error, reason} -> record_completed_item(state, item, {:error, reason})
    end
  end

  defp apply_resolution(state, item, result),
    do: record_completed_item(state, item, result)

  defp persist_resuspended(
         %State{phase: %Suspended{suspension: susp, turn: turn}} = state,
         item,
         next_item
       ) do
    case Records.replace_suspended_call(state, next_item) do
      {:ok, state} ->
        next_susp = %{susp | items: replace_item(susp.items, item.call_id, next_item)}
        state = put_phase(state, next_susp, turn)

        if is_binary(next_item.ask_id),
          do: emit(state, susp.turn_id, :ask, Suspension.item_ask(next_item)),
          else: state

      {:error, :duplicate_token, state} ->
        record_completed_item(state, item, {:error, "duplicate suspension token in session"})

      {:error, :persistence_failed, state} ->
        fail_persistence(state, susp)
    end
  end

  defp record_completed_item(
         %State{phase: %Suspended{suspension: susp, turn: turn}} = state,
         %Item{} = item,
         result
       ) do
    remaining = Enum.reject(susp.items, &(&1.call_id == item.call_id))
    next_susp = %{susp | items: remaining, any_delivered: true}
    clear? = remaining == []

    state =
      Records.complete_suspended_calls(
        state,
        susp.turn_id,
        [{item_call(item), item.execution_id, result, []}],
        [item.call_id],
        clear?,
        true
      )

    if state.save == :stopped,
      do: fail_persistence(state, susp),
      else: put_phase(state, next_susp, turn)
  end

  defp maybe_finish_suspension(
         %State{
           phase: %Suspended{
             suspension: %Suspension{items: []} = susp,
             turn: %Turn{tool_queue: %{running: running, waiting: []}}
           }
         } = state
       )
       when map_size(running) == 0 do
    cancel_timers(susp)
    resume_turn(state, susp)
  end

  defp maybe_finish_suspension(%State{phase: %Suspended{}} = state),
    do: state |> arm_timer() |> IdleStop.arm()

  defp maybe_finish_suspension(state), do: state

  defp resume_turn(state, %Suspension{} = susp) do
    strictest = Input.strictest_modes(susp.modes, State.modes(state))

    with {:ok, info} <- Helyx.Core.resolve_provider(state.core, susp.model.provider),
         true <- ProviderBehaviour.suspendable?(info.module) do
      turn =
        Turn.new(
          id: susp.turn_id,
          model: susp.model,
          provider: info.module,
          modes: strictest,
          tool_modes: strictest
        )
        |> Turn.open(susp.start)

      TurnLoop.resume_suspended(state, turn)
    else
      _other ->
        err = "cannot resume suspended turn with provider #{susp.model.provider}"

        state
        |> emit(susp.turn_id, :turn_end, %{outcome: :error, error: err})
        |> Steering.end_turn(susp.turn_id, false)
        |> then(&TurnLoop.settle(%{&1 | phase: %Flow.Idle{provider: :none}}))
    end
  end

  # -- On-Open Recovery & Expiry --

  defp resolve_crashed_executing(
         %State{phase: %Suspended{suspension: %Suspension{items: items} = susp, turn: turn}} =
           state
       ) do
    case Enum.split_with(items, &(&1.stage == :executing)) do
      {[], _rest} ->
        state

      {executing, kept} ->
        next_susp = %{susp | items: kept, any_delivered: true}
        call_ids = Enum.map(executing, & &1.call_id)

        specs =
          Enum.map(executing, fn item ->
            {item_call(item), item.execution_id, {:error, Transcript.interrupted_text()}, []}
          end)

        state =
          Records.complete_suspended_calls(state, susp.turn_id, specs, call_ids, kept == [], true)

        cond do
          state.save == :stopped -> fail_persistence(state, susp, :on_open)
          kept == [] -> resume_turn(state, next_susp)
          true -> put_phase(state, next_susp, turn)
        end
    end
  end

  defp resolve_crashed_executing(state), do: state

  defp finish_or_replay_on_open(
         %State{phase: %Suspended{suspension: %Suspension{items: []} = susp}} = state
       ) do
    state = Records.clear_suspension(state)

    cond do
      state.save == :stopped -> fail_persistence(state, susp, :on_open)
      susp.any_delivered -> resume_turn(state, susp)
      true -> %{state | phase: %Flow.Idle{provider: :none}}
    end
  end

  defp finish_or_replay_on_open(%State{phase: %Suspended{}} = state),
    do: state |> enqueue_accepted_items(:defer_sources) |> arm_timer()

  defp finish_or_replay_on_open(state), do: state

  defp check_expiry(%State{phase: %Suspended{suspension: %Suspension{} = susp}} = state, mode) do
    now = System.system_time(:millisecond)

    case Suspension.partition_expired(susp, now) do
      {[], _kept} ->
        arm_timer(state)

      {expired, kept} ->
        apply_expiry(state, susp, expired, kept, mode)
    end
  end

  defp check_expiry(state, _mode), do: state

  defp apply_expiry(
         %State{phase: %Suspended{turn: %Turn{} = turn}} = state,
         susp,
         expired,
         kept,
         mode
       ) do
    next_susp = %{susp | items: kept}
    done? = kept == [] and turn.tool_queue.running == %{} and turn.tool_queue.waiting == []
    call_ids = Enum.map(expired, & &1.call_id)

    specs =
      Enum.map(expired, fn item ->
        {item_call(item), item.execution_id, {:error, @expired_tool_error}, []}
      end)

    state =
      Records.complete_suspended_calls(
        state,
        susp.turn_id,
        specs,
        call_ids,
        done?,
        next_susp.any_delivered
      )

    if state.save == :stopped do
      fail_persistence(state, susp, mode)
    else
      state = emit_expired_asks(state, susp.turn_id, expired, mode)
      finish_expiry(state, next_susp, turn, done?, mode)
    end
  end

  defp emit_expired_asks(state, turn_id, expired, :live) do
    Enum.reduce(expired, state, fn
      %Item{ask_id: ask_id}, acc when is_binary(ask_id) ->
        emit(acc, turn_id, :ask_end, %{ask_id: ask_id, outcome: :ended})

      _item, acc ->
        acc
    end)
  end

  defp emit_expired_asks(state, _turn_id, _expired, _mode), do: state

  defp finish_expiry(state, next_susp, _turn, true, mode) do
    cancel_timers(next_susp)

    if next_susp.any_delivered do
      resume_turn(state, next_susp)
    else
      finish_expired_turn(state, next_susp, mode)
    end
  end

  defp finish_expiry(state, next_susp, turn, false, _mode) do
    state
    |> put_phase(next_susp, turn)
    |> arm_timer()
  end

  defp finish_expired_turn(state, susp, :live) do
    state = Asks.finish(state)
    {revoked_ids, releasing?, state} = Runs.revoke(state, susp.turn_id)
    state = Steering.end_turn(state, susp.turn_id, false)
    data = %{outcome: :error, error: @expired_turn_error}
    finish_failed_turn(state, susp.turn_id, revoked_ids, releasing?, data, [], :ok)
  end

  defp finish_expired_turn(state, _susp, _mode),
    do: TurnLoop.settle(%{state | phase: %Flow.Idle{provider: :none}})

  defp arm_timer(%State{phase: %Suspended{suspension: %Suspension{} = susp, turn: turn}} = state) do
    cancel_timer(susp.timer)
    now = System.system_time(:millisecond)

    case Suspension.next_expiry_ms(susp, now) do
      :none ->
        put_phase(state, %{susp | timer: nil}, turn)

      :expired ->
        ref = :erlang.start_timer(1, self(), :suspension_expiry)
        put_phase(state, %{susp | timer: ref}, turn)

      ms ->
        # Cap single Erlang timer chunk to 24h; re-arms cleanly on wake.
        chunk = min(ms, 86_400_000)
        ref = :erlang.start_timer(chunk, self(), :suspension_expiry)
        put_phase(state, %{susp | timer: ref}, turn)
    end
  end

  defp arm_timer(state), do: state

  defp cancel_timers(%Suspension{timer: timer, sources_timer: sources_timer}) do
    cancel_timer(timer)
    cancel_timer(sources_timer)
  end

  defp cancel_timer(ref) when is_reference(ref), do: :erlang.cancel_timer(ref)
  defp cancel_timer(_other), do: :ok

  defp replace_item(items, call_id, replacement) do
    Enum.map(items, fn
      %Item{call_id: ^call_id} -> replacement
      other -> other
    end)
  end

  defp item_call(%Item{call_id: id, tool: name, arguments: args}),
    do: %ToolCall{id: id, name: name, arguments: args}

  defp put_phase(%State{phase: %Suspended{} = phase} = state, susp, turn),
    do: %{state | phase: %{phase | suspension: susp, turn: turn}}
end
