defmodule Helyx.Session.Server.Records do
  @moduledoc false

  require Logger

  import Helyx.Session.Server.Events, only: [emit: 3, emit: 4]

  alias Helyx.{Message, ModelRef, Session, Store}
  alias Helyx.Session.{HookEntry, Id, Progress, Transcript, Turn}
  alias Helyx.Session.Server.{Approvals, Asks, Executions, Settle, State, UIBlocks}

  # Retry only confirmed :noproc exits (Store restarting; call never reached it).
  @noproc_waits [20, 50, 100]

  def append_user(state, %Message{role: :user, id: id} = user) do
    state =
      case state.phase do
        %{turn: %Turn{} = turn} = phase when is_binary(id) ->
          %{state | phase: %{phase | turn: %{turn | last_user_id: id}}}

        _other ->
          state
      end

    append_message(state, user)
    |> emit(:message_start, %{message: user})
    |> emit(:message_end, %{message: user})
  end

  def delta(state, {:tool_call, call, bytes}), do: add(state, {:tool_call, call}, bytes)
  def delta(state, {_kind, text} = event), do: add(state, event, byte_size(text))

  defp add(state, event, bytes) do
    state = start_assistant_message(state)
    turn = state.phase.turn

    case Turn.add_block(turn, event, bytes) do
      {:ok, turn} ->
        {:ok,
         emit(%{state | phase: %{state.phase | turn: turn}}, :message_update, Map.new([event]))}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  def end_assistant(state, stop_reason, usage) do
    state = close_assistant(state, stop_reason, usage)
    %{state | phase: %{state.phase | turn: Turn.close_partial(state.phase.turn)}}
  end

  def tool_result(state, call_id, result, explicit_exec_id \\ nil) do
    state =
      state
      |> Progress.clear_call(call_id)
      |> close_if(&match?(%Message.ToolCall{id: ^call_id}, &1))

    with {msg_id, open} <- Transcript.open_call_entries(state.transcript),
         {call, place} <- Enum.find(open, fn {call, _place} -> call.id == call_id end),
         {:ok, exec_id, state} <-
           Executions.accept_result(state, call_id, explicit_exec_id, msg_id, place) do
      record_result(call, exec_id, result, state, UIBlocks.result_blocks(state, call_id))
    else
      _other -> state
    end
  end

  def take_steer(%State{phase: %{turn: %Turn{partial: nil}}} = state, user),
    do: state |> abort_open_calls() |> append_user(user)

  def take_steer(%State{phase: %{turn: %Turn{partial: partial}}} = state, user) do
    stop = if Enum.any?(partial, &match?(%Message.ToolCall{}, &1)), do: :tool_use, else: :end_turn
    take_steer(end_assistant(state, stop, nil), user)
  end

  def finish(state, outcome), do: state |> close_last(outcome) |> abort_open_calls()

  defp close_last(
         %State{phase: %{turn: %Turn{compact: compact, partial: nil}}} = state,
         {:done, _, _}
       )
       when compact != nil,
       do: state

  defp close_last(state, {:done, stop_reason, usage}),
    do: close_assistant(state, stop_reason, usage)

  defp close_last(state, :aborted), do: close_cut(state, :aborted, :aborted)
  defp close_last(state, {:error, text}), do: close_cut(state, :error, text)

  defp close_cut(state, stop, reason) do
    case close_if(state, &match?(%Message.ToolCall{}, &1)) do
      %State{phase: %{turn: %Turn{partial: nil}}} = state ->
        state

      # Opened by an over-bound event with no blocks: emit message_end but do not persist.
      %State{phase: %{turn: %Turn{partial: []} = turn}} = state ->
        message = Turn.assistant_message(turn, stop_reason: stop)
        emit(state, :message_end, %{message: message, error: reason})

      state ->
        close_assistant(state, stop, nil, %{error: reason})
    end
  end

  def set_model(%State{} = state, %ModelRef{} = ref, provider) do
    model = ModelRef.to_string(ref)
    state = persist(state, &Store.append_model_change(&1, model))
    emit(%{state | model: ref, provider: provider}, nil, :model_change, %{model: model})
  end

  def tools_change(%State{} = state, turn_id, activated) do
    state = persist(state, &Store.append_tools_change(&1, activated))
    emit(state, turn_id, :tools_change, %{activated: activated})
  end

  # Only the first resume_id after provider start can report lost=true; clear resumed after.
  def resume_id(
        %State{phase: %{provider: %{model: model, resumed: resumed}} = phase} = state,
        turn_id,
        id,
        cut
      ) do
    provider = model.provider
    state = persist(state, &Store.append_resume_id(&1, provider, id))

    ids =
      Map.put(state.resume_ids, provider, {id, Transcript.assistant_count(state.transcript), nil})

    data = %{provider: provider, resume_id: id, lost: resumed != nil, cut: cut}

    state = %{
      state
      | resume_ids: ids,
        phase: %{phase | provider: %{phase.provider | resumed: nil}}
    }

    emit(state, turn_id, :resume_id, data)
  end

  def compaction(%State{phase: %{turn: %Turn{compact: compact} = turn}} = state, before, after_) do
    trigger = if compact, do: :manual, else: :auto
    provider = turn.model.provider
    append = &Store.append_compaction(&1, provider, trigger, before, after_, &2)
    state = persist_compaction(state, append, after_)
    count = Transcript.assistant_count(state.transcript)
    state = %{state | resume_ids: Transcript.compacted(state.resume_ids, provider, count)}
    state = if compact, do: put_in(state.phase.turn.compact, :reported), else: state
    emit(state, :compaction, %{trigger: trigger, tokens_before: before, tokens_after: after_})
  end

  def summary(%State{phase: %{turn: %Turn{compact: compact}}} = state, summary) do
    state = persist_compaction(state, &Store.append_summary(&1, summary, &2), nil)
    state = if compact, do: put_in(state.phase.turn.compact, :reported), else: state
    trigger = if compact, do: :manual, else: :auto
    data = %{trigger: trigger, tokens_before: summary.tokens_before, tokens_after: nil}
    emit(%{state | summary: summary}, :compaction, data)
  end

  def system_prompt(state, system),
    do: persist(state, &Store.append_system_prompt(&1, system))

  def tool_execution(state, entry) when is_map(entry),
    do: persist(state, &Store.append_tool_execution(&1, entry))

  def park_suspended_call(%State{} = state, susp, item),
    do: persist_suspension_call(state, &Store.park_suspended_call(&1, susp, item))

  def replace_suspended_call(%State{} = state, item),
    do: persist_suspension_call(state, &Store.replace_suspended_call(&1, item))

  defp persist_suspension_call(state, write, waits \\ @noproc_waits)

  defp persist_suspension_call(%State{save: {:saving, handle}} = state, write, waits) do
    case write.(handle) do
      {:ok, handle} -> {:ok, %{state | save: {:saving, handle}}}
      {:error, :duplicate_token} -> {:error, :duplicate_token, state}
      {:error, reason} -> {:error, :persistence_failed, stop_on_error(state, reason)}
    end
  catch
    :exit, {:noproc, {GenServer, :call, _}} when waits != [] ->
      [wait_ms | rest] = waits
      Process.sleep(wait_ms)
      persist_suspension_call(state, write, rest)

    :exit, reason ->
      {:error, :persistence_failed,
       stop_saving(state, "the session store could not be written", exit_summary(reason))}
  end

  defp persist_suspension_call(state, _write, _waits), do: {:error, :persistence_failed, state}

  def accept_suspended_call(state, call_id, delivery),
    do: persist(state, &Store.accept_suspended_call(&1, call_id, delivery))

  def update_suspended_modes(state, modes),
    do: persist(state, &Store.update_suspended_modes(&1, modes))

  def mark_suspended_executing(state, call_id),
    do: persist(state, &Store.mark_suspended_executing(&1, call_id))

  def clear_suspension(state),
    do: persist(state, &Store.clear_suspension(&1))

  @doc false
  def complete_suspended_calls(state, turn_id, result_specs, call_ids, clear?, any_delivered?)
      when is_list(result_specs) and is_list(call_ids) do
    messages =
      Enum.map(result_specs, fn {call, exec_id, result, ui_blocks} ->
        {result, blocks} =
          case result do
            {status, content, b} when status in [:ok, :error] -> {{status, content}, b}
            other -> {other, ui_blocks}
          end

        %{
          Message.tool_result(call, result)
          | id: Id.new(),
            execution_id: exec_id,
            ui_blocks: blocks
        }
      end)

    state =
      persist(
        state,
        &Store.complete_suspended_calls(&1, messages, call_ids, clear?, any_delivered?)
      )

    state = %{state | transcript: state.transcript ++ messages}

    Enum.reduce(messages, state, fn message, acc ->
      emit(acc, turn_id, :tool_execution_end, %{message: message})
    end)
  end

  defp stop_on_error(state, reason),
    do: stop_saving(state, stop_cause(reason), Helyx.Reason.text(reason))

  defp persist_compaction(state, append, tokens_after) do
    last_id = with %Message{id: id} <- List.last(state.transcript), do: id
    state = persist(state, &append.(&1, last_id))
    %{state | compacted: last_id && {last_id, tokens_after}}
  end

  def hook(state, turn_id, record) do
    entry = HookEntry.entry(turn_id, record)
    state = persist(state, &Store.append_hook(&1, entry))

    case {entry, state.phase} do
      {%{"point" => "after_tool", "answer" => "failed", "reason" => reason},
       %{turn: %Turn{id: ^turn_id}}} ->
        text =
          "the hook #{inspect(record.hook)} failed after the call #{record.call_id}: #{reason}"

        emit(state, :notice, %{text: text})

      {%{"point" => "before_settle", "answer" => "failed", "reason" => reason}, _phase} ->
        if Settle.current?(state, turn_id) do
          text = "the hook #{inspect(record.hook)} failed before the session settled: #{reason}"
          emit(state, nil, :notice, %{text: text})
        else
          state
        end

      _recorded ->
        state
    end
  end

  defp start_assistant_message(%State{phase: %{turn: %Turn{partial: nil} = turn} = phase} = state) do
    state = %{state | phase: %{phase | turn: %{turn | partial: [], message_id: Id.new()}}}
    emit(state, :message_start, %{message: Turn.assistant_message(state.phase.turn, [])})
  end

  defp start_assistant_message(state), do: state

  defp close_assistant(state, stop_reason, usage, data \\ %{}) do
    state = state |> abort_open_calls() |> start_assistant_message()
    assistant = Turn.assistant_message(state.phase.turn, stop_reason: stop_reason, usage: usage)
    state = Executions.bind_assistant(state, assistant)
    data = Map.put(data, :message, assistant)
    emit(append_message(state, assistant), :message_end, data)
  end

  defp close_if(%State{phase: %{turn: %Turn{partial: [_ | _] = partial}}} = state, block?) do
    if Enum.any?(partial, block?), do: end_assistant(state, :tool_use, nil), else: state
  end

  defp close_if(state, _block?), do: state

  defp record_result(call, exec_id, result, state, blocks \\ []) do
    message = %{
      Message.tool_result(call, result)
      | id: Id.new(),
        execution_id: exec_id,
        ui_blocks: blocks
    }

    state
    |> UIBlocks.call_end(call.id)
    |> Asks.result_joined(call.id)
    |> append_message(message)
    |> Approvals.drop(call.id)
    |> emit(:tool_execution_end, %{message: message})
  end

  defp abort_open_calls(%State{} = state) do
    case Transcript.open_call_entries(state.transcript) do
      {msg_id, open} ->
        Enum.reduce(open, state, fn {call, place}, acc ->
          {exec_id, acc} = Executions.consume_abort(acc, call.id, msg_id, place)
          record_result(call, exec_id, Session.aborted_result(), acc)
        end)

      nil ->
        state
    end
  end

  defp append_message(%State{} = state, %Message{} = message) do
    state = persist(state, &Store.append_message(&1, message))
    %{state | transcript: state.transcript ++ [message]}
  end

  defp persist(state, append, waits \\ @noproc_waits)

  defp persist(%State{save: {:saving, handle}} = state, append, waits) do
    case append.(handle) do
      {:ok, handle} ->
        %{state | save: {:saving, handle}}

      {:error, reason} ->
        stop_saving(state, stop_cause(reason), Helyx.Reason.text(reason))
    end
  catch
    :exit, {:noproc, {GenServer, :call, _}} when waits != [] ->
      [wait_ms | rest] = waits
      Process.sleep(wait_ms)
      persist(state, append, rest)

    :exit, reason ->
      stop_saving(state, "the session store could not be written", exit_summary(reason))
  end

  defp persist(state, _append, _waits), do: state

  # Never log GenServer.call arguments (they carry prompt/message payloads).
  defp exit_summary({reason, {GenServer, :call, _}}), do: exit_summary(reason)
  defp exit_summary({tag, _}) when is_atom(tag), do: inspect(tag)
  defp exit_summary(reason) when is_atom(reason), do: inspect(reason)
  defp exit_summary(_reason), do: "exit"

  defp stop_cause(:not_found), do: "the session was removed from the store"
  defp stop_cause(_reason), do: "the session store could not be written"

  # Disable persistence for the rest of the session after a store write failure.
  defp stop_saving(%State{} = state, cause, detail) do
    Logger.warning("#{cause}, persistence off: #{detail}")
    text = cause <> "; the rest of this session is not saved"
    state = %{state | save: :stopped}
    emit(state, turn_id(state.phase), :notice, %{text: text})
  end

  defp turn_id(%{turn: %Turn{id: id}}), do: id
  defp turn_id(_phase), do: nil
end
