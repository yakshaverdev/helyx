defmodule Helyx.Session.Server.Settle do
  @moduledoc false

  import Helyx.Session.Server.Events, only: [emit: 4]

  alias Helyx.Message
  alias Helyx.Session.{Runs, Turn}
  alias Helyx.Session.Server.Flow.Waiting
  alias Helyx.Session.Server.{State, Steering, TurnLoop, Wait}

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

      put_wait(state, settle: {:due, input, State.tool_context(state, turn)})
    else
      state
    end
  end

  def finish(state, _turn, _aborted_or_failed), do: state

  @spec start(State.t()) :: State.t()
  def start(%State{phase: %Waiting{wait: %Wait{settle: {:due, input, context}} = wait}} = state) do
    ref = make_ref()

    state
    |> put_wait(settle: ref)
    |> Runs.start_settle(ref, wait.turn, input, context)
  end

  @spec revoke(State.t()) :: State.t()
  def revoke(%State{phase: %Waiting{wait: %Wait{settle: :revoke}}} = state),
    do: state |> put_wait(settle: nil) |> Wait.revoke_in_wait() |> TurnLoop.progress()

  @spec answer(State.t(), reference(), term()) :: State.t()
  def answer(%State{phase: %Waiting{wait: %Wait{settle: ref}}} = state, ref, answer),
    do: TurnLoop.progress(continue(put_wait(state, settle: nil), answer))

  def answer(state, _ref, _answer), do: state

  defp continue(state, :settle), do: state

  defp continue(%State{queue: %{hook_turns: turns}} = state, {:continue, module, _text})
       when turns >= @max_turns do
    text =
      "the hook #{inspect(module)} asked for one more turn past the limit of " <>
        "#{@max_turns} turns in a row that hooks start; the session settled"

    emit(state, nil, :notice, %{text: text})
  end

  defp continue(state, {:continue, module, text}),
    do: Steering.continue(state, Message.user(text, Message.hook_origin(module)))

  # Aborting during settle revokes the ended turn's background runs (or defers revoke if cleanup is busy).
  @spec abort(State.t()) :: State.t()
  def abort(%State{phase: %Waiting{wait: %Wait{settle: ref}}} = state)
      when is_reference(ref),
      do: state |> put_wait(settle: nil) |> Wait.revoke_in_wait()

  def abort(%State{phase: %Waiting{wait: %Wait{settle: {:due, _, _}, cleanup: nil}}} = state),
    do: state |> put_wait(settle: nil) |> Wait.revoke_in_wait()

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
