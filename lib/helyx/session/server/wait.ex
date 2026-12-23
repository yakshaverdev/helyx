defmodule Helyx.Session.Server.Wait do
  @moduledoc false

  require Logger

  import Helyx.Session.Server.State, only: [ask: 4]
  import Helyx.Session.Server.Events, only: [emit: 3, emit: 4]

  alias Helyx.Session.{Hands, ProviderRequest, Turn}
  alias Helyx.Session.Server.{Approvals, Asks, Flow, Records, Settle, State, Steering}
  alias Helyx.Session.Server.{Summary, ToolRuns, TurnInactivity}

  defstruct [
    :hands,
    :reply,
    :turn,
    :running,
    :settle,
    :work_limits,
    grants: MapSet.new(),
    callers: []
  ]

  @type t :: %__MODULE__{
          hands: :gen_server.request_id() | nil,
          reply: reference() | nil,
          turn: String.t() | nil,
          running:
            %{
              data: map(),
              started_ms: integer(),
              ui_blocks: [Helyx.Session.Server.UIBlocks.entry()]
            }
            | nil,
          settle: {:due, Helyx.Hook.settle(), map()} | :revoke | reference() | nil,
          work_limits: Helyx.Session.Limits.t() | nil,
          grants: MapSet.t(String.t()),
          callers: [GenServer.from()]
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
          Flow.provider(),
          boolean()
        ) :: State.t()
  def finish(state, outcome, provider, keep_queue? \\ false)

  def finish(%State{phase: %{turn: turn} = phase} = state, outcome, provider, keep_queue?) do
    TurnInactivity.cancel(turn)
    outcome = with {:error, reason} <- outcome, do: {:error, error_text(reason)}
    kill_prepare(turn)
    state = state |> Asks.finish() |> Summary.stop() |> Records.finish(outcome)
    done? = match?({:done, _stop, _usage}, outcome)
    state = Steering.end_turn(state, turn.id, done? or keep_queue?)

    state =
      if match?(%Flow.Up{}, provider),
        do: state |> Approvals.end_turn(turn) |> ToolRuns.end_turn(turn),
        else: state

    Helyx.Session.Sync.push_turn(state)
    running? = turn.tool_queue.running != %{}
    data = end_data(outcome)
    state = if running?, do: state, else: emit(state, :turn_end, data)
    chains? = turn.approval_chains.running != %{}

    hands = end_hands(state.hands, turn.id, done?, running? or chains?)

    wait = if outcome == :aborted, do: interrupt(state, phase, provider), else: %__MODULE__{}

    running =
      if running?,
        do: %{data: data, started_ms: turn.started_ms, ui_blocks: state.phase.turn.ui_blocks}

    wait = %{
      wait
      | hands: hands,
        turn: turn.id,
        running: running,
        work_limits: turn.work_limits,
        grants: turn.grants
    }

    Settle.finish(%{state | phase: %Flow.Waiting{wait: wait, provider: provider}}, turn, outcome)
  end

  defp end_hands(hands, turn_id, false, _busy?), do: Hands.request_revoke(hands, turn_id)
  defp end_hands(hands, turn_id, true, true), do: Hands.request_cancel(hands, turn_id)
  defp end_hands(_hands, _turn_id, true, false), do: nil

  # Keep turn visible in snapshots while turn_end waits for hands cleanup.
  @spec snapshot_turn(:idle | t()) :: Helyx.Session.Snapshot.turn() | nil
  def snapshot_turn(%__MODULE__{turn: id, running: %{started_ms: started}}),
    do: %{id: id, partial: nil, elapsed_ms: Turn.elapsed_ms(started)}

  def snapshot_turn(_phase), do: nil

  defp end_data({:done, _stop_reason, _usage}), do: %{outcome: :done}
  defp end_data(:aborted), do: %{outcome: :aborted}
  defp end_data({:error, text}), do: %{outcome: :error, error: text}

  defp interrupt(state, %Flow.Sending{turn: %Turn{id: id}}, %Flow.Up{pid: pid}),
    do: %__MODULE__{reply: ask(state, pid, {:interrupt, id}, :reply)}

  defp interrupt(state, %Flow.Live{turn: %Turn{id: id}}, %Flow.Up{pid: pid}),
    do: %__MODULE__{reply: ask(state, pid, {:interrupt, id}, :reply)}

  defp interrupt(_state, _phase, _provider), do: %__MODULE__{}

  defp kill_prepare(%Turn{prepare: nil}), do: :ok
  defp kill_prepare(%Turn{prepare: {_ref, pid, _messages}}), do: Process.exit(pid, :kill)

  # Mark provider Dying when reply triggers stop so Wait holds until :provider_down.
  @spec answered(State.t(), atom(), term()) :: State.t()
  def answered(%State{phase: %Flow.Waiting{wait: wait} = phase} = state, kind, reply) do
    state = %{state | phase: %{phase | wait: %{wait | reply: nil}}}

    if ProviderRequest.stop_after(kind, reply),
      do: %{state | phase: %{state.phase | provider: Flow.dying(state.phase.provider)}},
      else: state
  end

  def cleanup(
        %State{phase: %Flow.Waiting{wait: %__MODULE__{hands: request} = wait} = phase} = state,
        message
      ) do
    {:reply, result} = :gen_server.check_response(message, request)
    state = if wait.running, do: emit(state, wait.turn, :turn_end, wait.running.data), else: state
    state = revoke(result, state)
    %{cleanup_notice(result, state) | phase: %{phase | wait: %{wait | hands: nil, running: nil}}}
  end

  defp revoke({:revoked, ids, _error}, state), do: Steering.revoked(state, ids)
  defp revoke(_result, state), do: state

  defp cleanup_notice(:ok, state), do: state
  defp cleanup_notice({:revoked, _ids, nil}, state), do: state
  defp cleanup_notice({:revoked, _ids, error}, state), do: cleanup_notice(error, state)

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
end
