defmodule Helyx.Session.Server.Records do
  @moduledoc false

  require Logger

  import Helyx.Session.Server.Events, only: [emit: 3, emit: 4]

  alias Helyx.{Message, ModelRef, Session, Store}
  alias Helyx.Session.{HookEntry, Id, Transcript, Turn}
  alias Helyx.Session.Server.{Approvals, Asks, Settle, State, UIBlocks}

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

  def tool_result(state, call_id, result) do
    state = close_if(state, &match?(%Message.ToolCall{id: ^call_id}, &1))

    case Enum.find(Transcript.open_calls(state.transcript), &(&1.id == call_id)) do
      nil -> state
      call -> record_result(call, result, state, UIBlocks.result_blocks(state, call_id))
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
    data = Map.put(data, :message, assistant)
    emit(append_message(state, assistant), :message_end, data)
  end

  defp close_if(%State{phase: %{turn: %Turn{partial: [_ | _] = partial}}} = state, block?) do
    if Enum.any?(partial, block?), do: end_assistant(state, :tool_use, nil), else: state
  end

  defp close_if(state, _block?), do: state

  defp record_result(call, result, state, blocks \\ []) do
    message = %{Message.tool_result(call, result) | id: Id.new(), ui_blocks: blocks}

    state
    |> UIBlocks.call_end(call.id)
    |> Asks.result_joined(call.id)
    |> append_message(message)
    |> Approvals.drop(call.id)
    |> emit(:tool_execution_end, %{message: message})
  end

  defp abort_open_calls(%State{} = state) do
    Enum.reduce(
      Transcript.open_calls(state.transcript),
      state,
      &record_result(&1, Session.aborted_result(), &2)
    )
  end

  defp append_message(%State{} = state, %Message{} = message) do
    state = persist(state, &Store.append_message(&1, message), message.id)
    %{state | transcript: state.transcript ++ [message]}
  end

  defp persist(state, append, msg_id \\ nil)

  defp persist(%State{save: {:saving, handle}} = state, append, msg_id) do
    case append.(handle) do
      {:ok, handle} ->
        %{state | save: {:saving, handle}}

      {:error, reason} ->
        stop_saving(state, "the session store could not be written", Helyx.Reason.text(reason))
    end
  catch
    :exit, reason ->
      retry_after_exit(state, handle, append, msg_id, reason)
  end

  defp persist(%State{save: {:stopped, from, handle}} = state, append, msg_id) do
    case recover(state, from, handle, append, msg_id) do
      {:ok, fresh} ->
        Logger.info("session store recovered; persistence resumed")
        %{state | save: {:saving, fresh}}

      {:error, _reason} ->
        %{state | save: {:stopped, from}}
    end
  catch
    :exit, _reason ->
      state
  end

  defp persist(state, _append, _msg_id), do: state

  defp retry_after_exit(state, handle, append, msg_id, exit_reason) do
    from = length(state.transcript)

    case recover(state, from, handle, append, msg_id) do
      {:ok, fresh} ->
        %{state | save: {:saving, fresh}}

      {:error, reason} ->
        stop_saving(state, "the session store could not be written", Helyx.Reason.text(reason))
    end
  catch
    :exit, _retry_reason ->
      suspend_saving(
        state,
        handle,
        "the session store could not be written",
        Helyx.Reason.text(exit_reason)
      )
  end

  defp recover(%State{} = state, from, %Store{} = handle, append, msg_id) do
    with {:ok, fresh, replay_from} <- ensure_session(state, handle, from),
         missed = Enum.drop(state.transcript, replay_from),
         {:ok, stored_ids} <- stored_message_ids(fresh, missed, msg_id),
         {:ok, fresh} <- replay_missed(fresh, missed, stored_ids) do
      maybe_append(fresh, append, msg_id, stored_ids)
    end
  end

  defp ensure_session(%State{} = state, %Store{} = handle, from) do
    store = Helyx.Core.store(state.core)
    model = ModelRef.to_string(state.model)

    case Store.create_session(store, state.id, state.cwd, model, state.parent) do
      {:ok, fresh} -> {:ok, fresh, 0}
      {:error, {:create_failed, :eexist}} -> {:ok, %{handle | store: store}, from}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stored_message_ids(_handle, [], nil), do: {:ok, MapSet.new()}

  defp stored_message_ids(%Store{store: store, session_id: id}, _missed, _msg_id) do
    with {:ok, entries} <- Store.list_entries(store, session_id: id) do
      ids =
        for %{type: "message", payload: %{"id" => msg_id}} <- entries,
            is_binary(msg_id),
            into: MapSet.new(),
            do: msg_id

      {:ok, ids}
    end
  end

  defp replay_missed(handle, missed, stored_ids) do
    Enum.reduce_while(missed, {:ok, handle}, fn msg, {:ok, acc} ->
      replay_message(acc, msg, stored_ids)
    end)
  end

  defp replay_message(handle, msg, stored_ids) do
    if is_binary(msg.id) and MapSet.member?(stored_ids, msg.id) do
      {:cont, {:ok, handle}}
    else
      case Store.append_message(handle, msg) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, _} = error -> {:halt, error}
      end
    end
  end

  defp maybe_append(handle, append, msg_id, stored_ids) do
    if is_binary(msg_id) and MapSet.member?(stored_ids, msg_id) do
      {:ok, handle}
    else
      append.(handle)
    end
  end

  # Disable persistence for the rest of the session after a permanent store write failure.
  defp stop_saving(%State{save: {:saving, _file}} = state, cause, detail) do
    Logger.warning("#{cause}, persistence off: #{detail}")
    text = cause <> "; the rest of this session is not saved"
    state = %{state | save: {:stopped, length(state.transcript)}}
    emit(state, turn_id(state.phase), :notice, %{text: text})
  end

  # Pause persistence after a Store process exit, keeping the handle so later appends can recover.
  defp suspend_saving(%State{save: {:saving, _file}} = state, handle, cause, detail) do
    Logger.warning("#{cause}, persistence paused until store recovers: #{detail}")
    text = cause <> "; the rest of this session is not saved"
    state = %{state | save: {:stopped, length(state.transcript), handle}}
    emit(state, turn_id(state.phase), :notice, %{text: text})
  end

  def turn_entries(%State{phase: %{turn: %Turn{start: start}}} = state) do
    unsaved =
      case state.save do
        {:saving, _file} -> nil
        {:stopped, from} -> from
        {:stopped, from, _handle} -> from
        :never -> 0
      end

    state.transcript
    |> Enum.drop(start)
    |> Enum.with_index(start)
    |> Enum.map(fn {message, i} ->
      %{message: message, persisted: unsaved == nil or i < unsaved}
    end)
  end

  defp turn_id(%{turn: %Turn{id: id}}), do: id
  defp turn_id(_phase), do: nil
end
