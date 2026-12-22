defmodule Helyx.Session.Server.Settle do
  @moduledoc false

  import Helyx.Session.Server.Events, only: [emit: 4]

  alias Helyx.Message
  alias Helyx.Session.Hands
  alias Helyx.Session.Server.Flow.Waiting
  alias Helyx.Session.Server.{State, Steering, TurnLoop, Wait}
  alias Helyx.Session.Turn

  @max_turns 8

  @spec finish(State.t(), Turn.t(), term()) :: State.t()
  def finish(state, turn, {:done, stop_reason, _usage}) do
    if turn.compact == nil and is_map_key(Helyx.Core.hooks(state.core), :before_settle) do
      input = %{
        session_id: state.id,
        turn_id: turn.id,
        last_user_id: turn.last_user_id || turn.id,
        stop_reason: stop_reason,
        cwd: state.cwd
      }

      put_wait(state,
        settle: {:due, input, State.tool_context(state, turn)},
        work_limits: turn.work_limits,
        grants: turn.grants
      )
    else
      state
    end
  end

  def finish(state, _turn, _aborted_or_failed), do: state

  @spec start(State.t()) :: State.t()
  def start(%State{phase: %Waiting{wait: %Wait{settle: {:due, input, context}} = wait}} = state) do
    ref = Hands.Settle.request(state.hands, wait.turn, input, context)
    put_wait(state, settle: ref)
  end

  @spec revoke(State.t()) :: State.t()
  def revoke(%State{phase: %Waiting{wait: %Wait{settle: :revoke} = wait}} = state),
    do: put_wait(state, settle: nil, hands: Hands.request_revoke(state.hands, wait.turn))

  @spec answer(State.t(), reference(), term()) :: State.t()
  def answer(
        %State{
          phase: %Waiting{wait: %Wait{settle: ref, work_limits: work_limits, grants: grants}}
        } = state,
        ref,
        answer
      ),
      do:
        TurnLoop.progress(
          continue(
            put_wait(state, settle: nil, work_limits: nil, grants: MapSet.new()),
            answer,
            work_limits,
            grants
          )
        )

  def answer(state, _ref, _answer), do: state

  defp continue(state, :settle, _work_limits, _grants), do: state

  defp continue(
         %State{queue: %{hook_turns: turns}} = state,
         {:continue, module, _text},
         _limits,
         _grants
       )
       when turns >= @max_turns do
    text =
      "the hook #{inspect(module)} asked for one more turn past the limit of " <>
        "#{@max_turns} turns in a row that hooks start; the session settled"

    emit(state, nil, :notice, %{text: text})
  end

  defp continue(state, {:continue, module, text}, work_limits, grants),
    do:
      Steering.continue(
        state,
        Message.user(text, Message.hook_origin(module)),
        work_limits,
        grants
      )

  # Aborting during settle revokes the ended turn's background runs (or defers revoke if hands is busy).
  @spec abort(State.t()) :: State.t()
  def abort(%State{phase: %Waiting{wait: %Wait{settle: ref} = wait}} = state)
      when is_reference(ref),
      do: put_wait(state, settle: nil, hands: Hands.request_revoke(state.hands, wait.turn))

  def abort(
        %State{phase: %Waiting{wait: %Wait{settle: {:due, _, _}, hands: nil} = wait}} = state
      ),
      do: put_wait(state, settle: nil, hands: Hands.request_revoke(state.hands, wait.turn))

  def abort(%State{phase: %Waiting{wait: %Wait{settle: {:due, _, _}}}} = state),
    do: put_wait(state, settle: :revoke)

  def abort(%State{phase: %Waiting{}} = state), do: state

  @spec current?(State.t(), String.t()) :: boolean()
  def current?(%State{phase: %Waiting{wait: %Wait{turn: turn_id, settle: ref}}}, turn_id),
    do: is_reference(ref)

  def current?(_state, _turn_id), do: false

  defp put_wait(%State{phase: %Waiting{wait: wait} = phase} = state, fields),
    do: %{state | phase: %{phase | wait: struct!(wait, fields)}}
end
