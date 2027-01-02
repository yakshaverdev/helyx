defmodule Helyx.Session.Server.Wait do
  @moduledoc false

  require Logger

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 4]

  alias Helyx.Session.{ProviderRequest, Runs, Turn}
  alias Helyx.Session.Server.{Approvals, Asks, Flow, Records, Settle, State, Steering}
  alias Helyx.Session.Server.Flow.Provider
  alias Helyx.Session.Server.{Summary, Suspended, ToolRuns, TurnInactivity}

  defstruct [
    :cleanup,
    :reply,
    :turn,
    :running,
    :settle,
    :suspended,
    callers: [],
    stop_callers: [],
    reply_value: :ok
  ]

  @type cleanup :: %{
          turn_id: String.t(),
          scope: :foreground | :all,
          revoked_ids: [String.t()],
          error: {:error, String.t()} | nil
        }

  @type t :: %__MODULE__{
          cleanup: cleanup() | nil,
          reply: reference() | nil,
          turn: String.t() | nil,
          running:
            %{
              data: map(),
              started_ms: integer()
            }
            | nil,
          settle: {:due, Helyx.Hook.settle(), map()} | :revoke | reference() | nil,
          suspended: Flow.Suspended.t() | nil,
          callers: [GenServer.from()],
          stop_callers: [GenServer.from()],
          reply_value: :ok | {:error, term()}
        }

  @spec finish(
          State.t(),
          {:done, Helyx.Message.stop_reason(), map()} | :aborted | {:error, term()}
        ) ::
          State.t()
  def finish(state, outcome), do: finish(state, outcome, state.phase.provider)

  @spec finish(
          State.t(),
          {:done, Helyx.Message.stop_reason(), map()} | :aborted | {:error, term()},
          Flow.provider()
        ) :: State.t()
  def finish(%State{phase: %{turn: turn} = phase} = state, outcome, provider) do
    TurnInactivity.cancel(turn)
    outcome = with {:error, reason} <- outcome, do: {:error, error_text(reason)}
    kill_prepare(turn)

    {state, effective_outcome, reply_value} =
      state
      |> Asks.finish()
      |> Summary.stop()
      |> cancel_parked(turn, outcome)

    state = Records.finish(state, effective_outcome)
    done? = match?({:done, _stop, _usage}, effective_outcome)
    state = Steering.end_turn(state, turn.id, done?) |> maybe_end_provider(turn, provider)

    running? = turn.tool_queue.running != %{}
    data = end_data(effective_outcome)
    chains? = turn.approval_chains.running != %{}
    wait = if outcome == :aborted, do: interrupt(state, phase, provider), else: %__MODULE__{}

    {cleanup, revoked_ids, state} = end_runs(state, turn.id, done?, running? or chains?)
    {running, state} = maybe_emit_turn_end(state, turn, data, running?, cleanup)

    wait = %{
      wait
      | cleanup: cleanup,
        turn: turn.id,
        running: running,
        reply_value: reply_value
    }

    state = %{state | phase: %Flow.Waiting{wait: wait, provider: provider}}
    state = if revoked_ids == [], do: state, else: Steering.revoked(state, revoked_ids)

    Settle.finish(state, turn, effective_outcome)
  end

  defp cancel_parked(state, %Turn{parked: []}, outcome), do: {state, outcome, :ok}

  defp cancel_parked(state, %Turn{} = turn, outcome) do
    state = Suspended.cancel_turn_parked(state, turn)

    if state.save == :stopped,
      do: {state, {:error, Runs.persistence_refusal()}, {:error, :persistence_failed}},
      else: {state, outcome, :ok}
  end

  defp maybe_end_provider(state, turn, %Provider{status: :up}),
    do: state |> Approvals.end_turn(turn) |> ToolRuns.end_turn(turn)

  defp maybe_end_provider(state, _turn, _provider), do: state

  defp maybe_emit_turn_end(state, turn, data, true, cleanup) when cleanup != nil,
    do: {%{data: data, started_ms: turn.started_ms}, state}

  defp maybe_emit_turn_end(state, turn, data, _running?, _cleanup),
    do: {nil, emit(state, turn.id, :turn_end, data)}

  defp end_runs(state, turn_id, false, _busy?) do
    {ids, releasing?, state} = Runs.revoke(state, turn_id)

    if releasing?,
      do: {%{turn_id: turn_id, scope: :all, revoked_ids: ids, error: nil}, [], state},
      else: {nil, ids, state}
  end

  defp end_runs(state, turn_id, true, true) do
    {releasing?, state} = Runs.cancel(state, turn_id)

    if releasing?,
      do: {%{turn_id: turn_id, scope: :foreground, revoked_ids: [], error: nil}, [], state},
      else: {nil, [], state}
  end

  defp end_runs(state, _turn_id, true, false), do: {nil, [], state}

  @spec revoke_in_wait(State.t()) :: State.t()
  def revoke_in_wait(
        %State{phase: %Flow.Waiting{wait: %__MODULE__{turn: turn_id} = wait} = phase} = state
      ) do
    {ids, releasing?, state} = Runs.revoke(state, turn_id)

    if releasing? do
      cleanup = %{turn_id: turn_id, scope: :all, revoked_ids: ids, error: nil}
      %{state | phase: %{phase | wait: %{wait | cleanup: cleanup}}}
    else
      if ids == [], do: state, else: Steering.revoked(state, ids)
    end
  end

  # Keep turn visible in snapshots while turn_end waits for release cleanup.
  @spec snapshot_turn(:idle | t()) :: Helyx.Session.Snapshot.turn() | nil
  def snapshot_turn(%__MODULE__{suspended: %Flow.Suspended{suspension: susp}}),
    do: %{id: susp.turn_id, suspended: true, partial: nil, elapsed_ms: 0}

  def snapshot_turn(%__MODULE__{turn: id, running: %{started_ms: started}}),
    do: %{id: id, partial: nil, elapsed_ms: Turn.elapsed_ms(started)}

  def snapshot_turn(_phase), do: nil

  defp end_data({:done, _stop_reason, _usage}), do: %{outcome: :done}
  defp end_data(:aborted), do: %{outcome: :aborted}
  defp end_data({:error, text}), do: %{outcome: :error, error: text}

  defp interrupt(state, %Flow.Sending{turn: %Turn{id: id}}, %Provider{status: :up, pid: pid}),
    do: %__MODULE__{reply: ask(state, pid, {:interrupt, id}, :reply)}

  defp interrupt(state, %Flow.Live{turn: %Turn{id: id}}, %Provider{status: :up, pid: pid}),
    do: %__MODULE__{reply: ask(state, pid, {:interrupt, id}, :reply)}

  defp interrupt(_state, _phase, _provider), do: %__MODULE__{}

  defp kill_prepare(%Turn{prepare: nil}), do: :ok
  defp kill_prepare(%Turn{prepare: {_ref, pid, _messages}}), do: Process.exit(pid, :kill)

  # Mark provider dying when reply triggers stop so Wait holds until :provider_down.
  @spec answered(State.t(), atom(), term()) :: State.t()
  def answered(%State{phase: %Flow.Waiting{wait: wait} = phase} = state, kind, reply) do
    state = %{state | phase: %{phase | wait: %{wait | reply: nil}}}

    if ProviderRequest.stop_after(kind, reply),
      do: %{state | phase: %{state.phase | provider: Flow.dying(state.phase.provider)}},
      else: state
  end

  @spec cleanup_done(State.t()) :: State.t()
  def cleanup_done(
        %State{phase: %Flow.Waiting{wait: %__MODULE__{cleanup: cleanup} = wait} = phase} = state
      ) do
    state = if wait.running, do: emit(state, wait.turn, :turn_end, wait.running.data), else: state

    state =
      if cleanup.revoked_ids == [],
        do: state,
        else: Steering.revoked(state, cleanup.revoked_ids)

    state = cleanup_notice(cleanup.error, state)
    %{state | phase: %{phase | wait: %{wait | cleanup: nil, running: nil}}}
  end

  defp cleanup_notice(nil, state), do: state

  defp cleanup_notice({:error, reason}, state) do
    Logger.warning("abort cleanup failed: " <> reason)
    text = "abort cleanup failed: a process or resource of the turn may still be held"
    emit(state, nil, :notice, %{text: text})
  end

  defp error_text(reason) do
    Helyx.Reason.log("turn failed", reason)
    Helyx.Reason.text(reason)
  end

  @spec abort(State.t(), GenServer.from()) :: State.t()
  def abort(%State{phase: %Flow.Waiting{wait: wait} = phase} = state, from) do
    wait = %{wait | callers: [from | wait.callers]}

    %{state | pending_compact: nil, phase: %{phase | wait: wait}}
    |> Steering.abort()
    |> Settle.abort()
  end

  @spec prepare_stop(State.t(), GenServer.from()) :: State.t()
  def prepare_stop(%State{phase: %Flow.Waiting{wait: wait} = phase} = state, from) do
    wait = %{wait | stop_callers: [from | wait.stop_callers]}

    %{state | pending_compact: nil, phase: %{phase | wait: wait}}
    |> Steering.abort()
    |> Settle.abort()
  end
end
