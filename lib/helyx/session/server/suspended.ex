defmodule Helyx.Session.Server.Suspended do
  @moduledoc false
  # Runtime orchestration for durable mid-turn suspension (`%Flow.Suspended{}`):
  # parking tool calls or approval asks, entering suspended state once sibling
  # calls flush, handling `deliver_result/3` and `answer/3` (including after
  # `IdleStop` reload / server restart), TTL expiry, and clean abort.

  import Helyx.Session.Server.Events, only: [emit: 4]
  import Helyx.Session.Server.State, only: [ask: 4]

  alias Helyx.Message.ToolCall
  alias Helyx.Provider, as: ProviderBehaviour
  alias Helyx.Session.{Id, Input, Runs, Suspension, ToolQueue, Transcript, Turn}
  alias Helyx.Session.Server.{Asks, Calls, Executions, Flow, IdleStop, Records, State, ToolRuns}
  alias Helyx.Session.Server.Flow.{Provider, Suspended}
  alias Helyx.Session.Server.{TurnInactivity, TurnLoop, Wait}
  alias Helyx.Session.Suspension.Item

  @expired_tool_error "suspended tool call expired"
  @expired_turn_error "suspended turn expired"

  @doc "Called right after `Open` loads a session: resolves already-expired items or arms TTL timer."
  @spec on_open(State.t()) :: State.t()
  def on_open(%State{phase: %Suspended{suspension: %Suspension{}}} = state),
    do: check_expiry(state, :on_open)

  def on_open(state), do: state

  @doc """
  Attempts to durably park a running tool call that returned `{:suspend_tool, spec}` or
  `{:suspend_hook, spec}`. Fails closed with a deterministic tool error when the provider
  is not suspendable, persistence is unavailable, or the suspend spec is invalid.
  """
  @spec park_call(State.t(), String.t(), {:suspend_tool | :suspend_hook, map()}) :: State.t()
  def park_call(
        %State{phase: %{turn: %Turn{} = turn}} = state,
        call_id,
        {kind, spec}
      ) do
    with :ok <- check_suspendable(state, turn),
         {:ok, item} <- build_item(state, turn, call_id, kind, spec),
         {:ok, state} <- persist_parked(state, turn, item) do
      complete_park(state, turn, call_id, item)
    else
      {:error, reason} ->
        ToolRuns.result(state, call_id, {:error, reason})
    end
  end

  @doc "Transitions from `%Flow.Live{}` into `%Flow.Suspended{}` after sibling results flushed."
  @spec enter(State.t()) :: State.t()
  def enter(%State{phase: %{turn: %Turn{parked: [_ | _] = parked} = turn} = phase} = state) do
    TurnInactivity.cancel(turn)
    state = close_provider_for_suspend(state, phase.provider)

    msg_id = hd(parked).message_id

    susp = %Suspension{
      turn_id: turn.id,
      message_id: msg_id,
      model: turn.model,
      modes: turn.tool_modes || turn.modes,
      start: turn.start || 0,
      items: parked
    }

    state = %{state | phase: %Suspended{suspension: susp}}
    state = emit(state, turn.id, :turn_suspended, Suspension.event_data(parked))
    state |> arm_timer() |> IdleStop.arm()
  end

  def enter(state), do: state

  @doc "Cancels any in-turn parked items when an active turn aborts or fails before entering Suspended."
  @spec cancel_turn_parked(State.t(), Turn.t()) :: State.t()
  def cancel_turn_parked(state, %Turn{parked: []}), do: state

  def cancel_turn_parked(state, %Turn{parked: parked} = turn) do
    susp = %Suspension{
      turn_id: turn.id,
      message_id: hd(parked).message_id,
      model: turn.model,
      modes: turn.tool_modes || turn.modes,
      start: turn.start || 0,
      items: parked
    }

    state = persist_status(state, susp, :cancelled)

    Enum.reduce(parked, state, fn
      %Item{ask_id: ask_id}, acc when is_binary(ask_id) ->
        emit(acc, turn.id, :ask_end, %{ask_id: ask_id, outcome: :ended})

      _item, acc ->
        acc
    end)
  end

  @doc "Delivers an external tool result for a parked tool call by `token`."
  @spec deliver_result(State.t(), String.t(), term()) ::
          {:ok | {:error, :not_suspended | :unknown_token | :expired | :invalid_result},
           State.t()}
  def deliver_result(%State{phase: %Suspended{}} = state, token, raw_result) do
    with :ok <- check_token_input(token),
         {:ok, normalized} <- Suspension.validate_delivery_result(raw_result) do
      deliver_to_suspended(state, token, normalized)
    else
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  def deliver_result(%State{} = state, _token, _result),
    do: {{:error, :not_suspended}, state}

  @doc "Answers a durable ask (`kind: :tool` with `ask:` or `kind: :approval_ask`) while suspended."
  @spec answer(State.t(), String.t(), map()) ::
          {:ok | {:error, :not_waiting | :expired}, State.t()}
  def answer(%State{phase: %Suspended{suspension: %Suspension{}}} = state, ask_id, answer) do
    state = check_expiry(state, :live)

    case state.phase do
      %Suspended{suspension: %Suspension{} = susp} ->
        case find_waiting_by_ask(susp, ask_id) do
          nil ->
            {{:error, :not_waiting}, state}

          %Item{} = item ->
            state = emit(state, susp.turn_id, :ask_end, %{ask_id: ask_id, outcome: :answered})
            start_resolution(state, susp, item, {:answer, answer})
        end

      _expired ->
        {{:error, :expired}, state}
    end
  end

  def answer(state, _ask_id, _answer), do: {{:error, :not_waiting}, state}

  @doc "Handles completion of a resumption Task for a parked item."
  @spec task_done(State.t(), String.t(), String.t(), term()) :: State.t()
  def task_done(
        %State{phase: %Suspended{suspension: %Suspension{turn_id: turn_id} = susp}} = state,
        turn_id,
        call_id,
        outcome
      ) do
    case Map.pop(susp.resolving, call_id) do
      {nil, _resolving} ->
        state

      {%Item{} = item, resolving} ->
        susp = %{susp | resolving: resolving}
        state = put_suspension(state, susp)
        apply_resolution(state, susp, item, outcome)
    end
  end

  def task_done(state, _turn_id, _call_id, _outcome), do: state

  @doc "Handles TTL expiry timer firing."
  @spec expired_timeout(State.t(), reference()) :: State.t()
  def expired_timeout(
        %State{phase: %Suspended{suspension: %Suspension{timer: ref} = susp}} = state,
        ref
      ) do
    state
    |> put_suspension(%{susp | timer: nil})
    |> check_expiry(:live)
    |> IdleStop.arm()
  end

  def expired_timeout(state, _ref), do: state

  @doc "Unloads a suspended session cleanly without cancelling its durable suspension in Store."
  @spec prepare_stop(State.t(), GenServer.from()) :: State.t()
  def prepare_stop(%State{phase: %Suspended{suspension: %Suspension{} = susp}} = state, from) do
    cancel_timer(susp.timer)
    {_revoked_ids, releasing?, state} = Runs.revoke(state, susp.turn_id)

    if releasing? do
      cleanup = %{turn_id: susp.turn_id, scope: :all, revoked_ids: [], error: nil}
      wait = %Wait{cleanup: cleanup, turn: susp.turn_id, callers: [from]}
      %{state | phase: %Flow.Waiting{wait: wait, provider: :none}}
    else
      GenServer.reply(from, :ok)
      put_suspension(state, %{susp | timer: nil, resolving: %{}})
    end
  end

  @doc "Aborts a durably suspended turn cleanly, cancelling all remaining parked items and asks."
  @spec abort(State.t(), GenServer.from()) :: State.t()
  def abort(%State{phase: %Suspended{suspension: %Suspension{} = susp}} = state, from) do
    cancel_timer(susp.timer)
    {revoked_ids, releasing?, state} = Runs.revoke(state, susp.turn_id)
    state = persist_status(state, susp, :cancelled)

    state =
      Enum.reduce(susp.items, state, fn item, acc ->
        acc =
          if is_binary(item.ask_id) and not is_map_key(susp.resolving, item.call_id),
            do: emit(acc, susp.turn_id, :ask_end, %{ask_id: item.ask_id, outcome: :ended}),
            else: acc

        record_item_result(acc, susp.turn_id, item, Helyx.Session.aborted_result())
      end)

    if releasing? do
      cleanup = %{turn_id: susp.turn_id, scope: :all, revoked_ids: revoked_ids, error: nil}

      wait = %Wait{
        cleanup: cleanup,
        turn: susp.turn_id,
        running: %{data: %{outcome: :aborted}, started_ms: System.monotonic_time(:millisecond)},
        callers: [from]
      }

      %{state | phase: %Flow.Waiting{wait: wait, provider: :none}}
    else
      state = emit(state, susp.turn_id, :turn_end, %{outcome: :aborted})
      GenServer.reply(from, :ok)
      TurnLoop.settle(%{state | phase: %Flow.Idle{provider: :none}})
    end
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
       expires_at: Suspension.expires_at(spec.ttl_ms, now)
     }}
  end

  defp persist_parked(state, %Turn{parked: parked} = turn, item) do
    susp = %Suspension{
      turn_id: turn.id,
      message_id: item.message_id,
      model: turn.model,
      modes: turn.tool_modes || turn.modes,
      start: turn.start || 0,
      items: parked ++ [item]
    }

    state = persist_status(state, susp, :suspended)

    if state.save == :stopped,
      do: {:error, Runs.persistence_refusal()},
      else: {:ok, state}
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

  # -- Delivery & Resumption --

  defp check_token_input(token),
    do: if(Suspension.valid_token?(token), do: :ok, else: {:error, :unknown_token})

  defp deliver_to_suspended(state, token, normalized) do
    state = check_expiry(state, :live)

    case state.phase do
      %Suspended{suspension: %Suspension{} = susp} ->
        deliver_matching_token(state, susp, token, normalized)

      _expired ->
        {{:error, :expired}, state}
    end
  end

  defp deliver_matching_token(state, susp, token, normalized) do
    case find_waiting_by_token(susp, token) do
      nil ->
        {{:error, :unknown_token}, state}

      %Item{} = item ->
        state =
          if is_binary(item.ask_id),
            do: emit(state, susp.turn_id, :ask_end, %{ask_id: item.ask_id, outcome: :ended}),
            else: state

        start_resolution(state, susp, item, {:result, normalized})
    end
  end

  defp find_waiting_by_token(%Suspension{items: items, resolving: resolving}, token) do
    Enum.find(items, fn %Item{kind: kind, token: t, call_id: cid} ->
      kind == :tool and t == token and not is_map_key(resolving, cid)
    end)
  end

  defp find_waiting_by_ask(%Suspension{items: items, resolving: resolving}, ask_id) do
    Enum.find(items, fn %Item{ask_id: id, call_id: cid} ->
      id == ask_id and not is_map_key(resolving, cid)
    end)
  end

  defp start_resolution(state, %Suspension{} = susp, %Item{} = item, delivery) do
    {state, snapshot} = Calls.sync_plugins(state)
    susp = %{susp | resolving: Map.put(susp.resolving, item.call_id, item)}
    state = put_suspension(state, susp)

    state =
      state
      |> Runs.start_resume_suspended(susp, item, delivery, snapshot)
      |> arm_timer()
      |> IdleStop.arm()

    {:ok, state}
  end

  defp apply_resolution(state, susp, item, {kind, spec})
       when kind in [:suspend_tool, :suspend_hook] do
    other_items = Enum.reject(susp.items, &(&1.call_id == item.call_id))
    call = %ToolCall{id: item.call_id, name: item.tool, arguments: item.arguments}

    case make_item(
           kind,
           spec,
           call,
           item.message_id,
           item.position,
           item.execution_id,
           other_items
         ) do
      {:ok, next_item} -> persist_resuspended(state, susp, item, next_item)
      {:error, reason} -> finish_item(state, susp, item, {:error, reason})
    end
  end

  defp apply_resolution(state, susp, item, result),
    do: finish_item(state, susp, item, result)

  defp persist_resuspended(state, susp, item, next_item) do
    next_items = replace_item(susp.items, item.call_id, next_item)
    next_susp = %{susp | items: next_items}
    state = state |> put_suspension(next_susp) |> persist_status(next_susp, :suspended)

    if state.save == :stopped do
      finish_item(state, next_susp, next_item, {:error, Runs.persistence_refusal()})
    else
      state =
        if is_binary(next_item.ask_id),
          do: emit(state, susp.turn_id, :ask, Suspension.item_ask(next_item)),
          else: state

      state |> arm_timer() |> IdleStop.arm()
    end
  end

  defp finish_item(state, susp, item, result) do
    state = record_item_result(state, susp.turn_id, item, result)
    remaining = Enum.reject(susp.items, &(&1.call_id == item.call_id))
    susp = %{susp | items: remaining}

    cond do
      remaining != [] ->
        state
        |> put_suspension(susp)
        |> persist_status(susp, :suspended)
        |> arm_timer()
        |> IdleStop.arm()

      map_size(susp.resolving) > 0 ->
        state |> put_suspension(susp) |> arm_timer() |> IdleStop.arm()

      true ->
        cancel_timer(susp.timer)
        state = persist_status(state, susp, :resumed)
        resume_turn(state, susp)
    end
  end

  defp resume_turn(state, %Suspension{} = susp) do
    strictest = Input.strictest_modes(susp.modes, State.modes(state))

    with {:ok, info} <- Helyx.Core.resolve_provider(state.core, state.model.provider),
         true <- ProviderBehaviour.suspendable?(info.module) do
      turn =
        Turn.new(
          id: susp.turn_id,
          model: state.model,
          provider: info.module,
          modes: strictest,
          tool_modes: strictest
        )
        |> Turn.open(susp.start)

      TurnLoop.resume_suspended(state, turn)
    else
      _other ->
        err = "cannot resume suspended turn with provider #{state.model.provider}"
        state = emit(state, susp.turn_id, :turn_end, %{outcome: :error, error: err})
        TurnLoop.settle(%{state | phase: %Flow.Idle{provider: :none}})
    end
  end

  # -- Expiry --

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

  defp apply_expiry(state, susp, expired, kept, mode) do
    state =
      Enum.reduce(expired, state, fn item, acc ->
        acc =
          if is_binary(item.ask_id) and mode == :live,
            do: emit(acc, susp.turn_id, :ask_end, %{ask_id: item.ask_id, outcome: :ended}),
            else: acc

        record_item_result(acc, susp.turn_id, item, {:error, @expired_tool_error})
      end)

    susp = %{susp | items: kept}

    if kept == [] and map_size(susp.resolving) == 0 do
      cancel_timer(susp.timer)
      state = persist_status(state, susp, :expired)

      state =
        if mode == :live,
          do:
            emit(state, susp.turn_id, :turn_end, %{outcome: :error, error: @expired_turn_error}),
          else: state

      %{state | phase: %Flow.Idle{provider: :none}}
    else
      state
      |> put_suspension(susp)
      |> persist_status(susp, :suspended)
      |> arm_timer()
    end
  end

  defp arm_timer(%State{phase: %Suspended{suspension: %Suspension{} = susp}} = state) do
    cancel_timer(susp.timer)
    now = System.system_time(:millisecond)

    case Suspension.next_expiry_ms(susp, now) do
      :none ->
        put_suspension(state, %{susp | timer: nil})

      :expired ->
        ref = :erlang.start_timer(1, self(), :suspension_expiry)
        put_suspension(state, %{susp | timer: ref})

      ms ->
        # Cap single Erlang timer chunk to 24h; re-arms cleanly on wake.
        chunk = min(ms, 86_400_000)
        ref = :erlang.start_timer(chunk, self(), :suspension_expiry)
        put_suspension(state, %{susp | timer: ref})
    end
  end

  defp arm_timer(state), do: state

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: :erlang.cancel_timer(ref)

  defp replace_item(items, call_id, replacement) do
    Enum.map(items, fn
      %Item{call_id: ^call_id} -> replacement
      other -> other
    end)
  end

  defp record_item_result(state, turn_id, %Item{} = item, result) do
    call = %ToolCall{id: item.call_id, name: item.tool, arguments: item.arguments}
    Records.record_suspended_result(state, turn_id, call, item.execution_id, result)
  end

  defp persist_status(state, susp, status),
    do: Records.suspension(state, Suspension.encode_entry(susp, status))

  defp put_suspension(%State{phase: %Suspended{} = phase} = state, susp),
    do: %{state | phase: %{phase | suspension: susp}}
end
