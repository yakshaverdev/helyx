defmodule Helyx.Session.Server.Prepare do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]

  import Helyx.Session.Server.Events, only: [emit: 3]

  alias Helyx.Context
  alias Helyx.Session.Recall
  alias Helyx.Session.Server.{Compaction, Records, State, Summary, TurnLoop, Wait}
  alias Helyx.Session.Server.Flow.{Live, Preparing}
  alias Helyx.Session.Turn

  @recall_failed "memory recall failed; the turn goes on without recall"

  def start(%State{phase: %Preparing{turn: %Turn{compact: text}}} = state, _trigger)
      when is_binary(text),
      do: TurnLoop.submit(state)

  def start(%State{phase: %{turn: %Turn{id: turn_id} = turn}} = state, trigger) do
    %State{plugins: plugins, deadline_ms: %{prepare: ms}} = state

    context = %Context{messages: state.transcript, tools: State.turn_specs(state, turn)}
    trigger = if Helyx.Provider.Loop.loop?(turn.provider), do: trigger

    session_dir =
      case state.save do
        {:saving, %Helyx.Store{dir: dir}} -> dir
        _not_saved -> nil
      end

    opts =
      [turn_id: turn_id, model: turn.model, summary: state.summary, trigger: trigger] ++
        [session_dir: session_dir] ++
        [instructions: if(is_binary(turn.compact), do: turn.compact, else: "")] ++
        State.base_opts(state)

    memory = if turn.compact == nil, do: plugins.memory
    recall_ms = Helyx.Core.recall_ms(state.core)
    recall_opts = [turn_id: turn_id, instance_id: state.instance_id, recall_ms: recall_ms]
    recall_opts = recall_opts ++ State.base_opts(state)

    prepare = fn ->
      # Read deadline before arming kill_after so the kill fires at or after the plugin deadline.
      deadline = System.monotonic_time(:millisecond) + ms
      {:ok, tref} = :timer.kill_after(ms)
      opts = [{:deadline, deadline} | opts]

      result =
        Helyx.Session.Stream.prepare(plugins.model_context, plugins.compaction, context, opts)

      result =
        with {:ok, built} <- result,
             left = deadline - System.monotonic_time(:millisecond),
             {:ok, recall} <- Recall.run(memory, context.messages, recall_opts, left),
             do: {:ok, built, recall}

      :timer.cancel(tref)
      {:prepared, base(result, context.messages)}
    end

    sup = Helyx.Core.task_supervisor(state.core)

    %Task{pid: pid, ref: ref} =
      Task.Supervisor.async_nolink(sup, Helyx.Reason, :task, ["prepare task crashed", prepare])

    put_in(state.phase.turn.prepare, {ref, pid, context.messages})
  end

  # Send :base instead of copying unchanged transcript messages back from the prepare Task.
  defp base({:ok, %Context{messages: messages} = built, recall}, messages),
    do: {:ok, %{built | messages: :base}, recall}

  defp base(result, _messages), do: result

  def prepared(
        %State{phase: %{turn: %Turn{prepare: {_ref, _pid, messages}}}} = state,
        {:ok, %Context{messages: :base} = context, recall}
      ),
      do: prepared(state, {:ok, %{context | messages: messages}, recall})

  def prepared(%State{phase: %{turn: %Turn{} = turn} = phase} = state, {:summarize, plan}),
    do: Summary.start(%{state | phase: %{phase | turn: %{turn | prepare: nil}}}, plan)

  def prepared(%State{phase: %{turn: %Turn{compact: text} = turn} = phase} = state, result)
      when is_binary(text) do
    state = %{state | phase: %{phase | turn: %{turn | prepare: nil}}}

    case result do
      {:ok, _context, _recall} -> TurnLoop.progress(Compaction.unsupported(state))
      {:error, reason} -> TurnLoop.fail_turn(reason, state)
    end
  end

  def prepared(%State{phase: %Preparing{turn: %Turn{} = turn} = phase} = state, result) do
    state = %{state | phase: %{phase | turn: %{turn | prepare: nil}}}

    case result do
      {:ok, context, recall} ->
        state = Records.system_prompt(state, context.system)
        {recall, state} = recall_notice(state, recall)

        TurnLoop.submit(%{
          state
          | phase: %{state.phase | turn: %{state.phase.turn | context: context, recall: recall}}
        })

      {:error, reason} ->
        TurnLoop.fail_turn(reason, state)
    end
  end

  def prepared(
        %State{phase: %Live{turn: %Turn{} = turn, provider: %{pid: pid}} = phase} = state,
        result
      ) do
    {result, state} =
      case result do
        {:ok, context, recall} ->
          state = Records.system_prompt(state, context.system)
          {recall, state} = recall_notice(state, recall)
          {{:ok, %{context | messages: context.messages ++ List.wrap(recall)}}, state}

        error ->
          {error, state}
      end

    from = ask(state, pid, {:context, turn.id, result}, :reply)
    turn = %{turn | prepare: nil}
    %{state | phase: %Live{turn: turn, provider: phase.provider, pending: from}}
  end

  defp recall_notice(%State{phase: %{turn: %Turn{recall_failed: false}}} = state, :failed),
    do:
      {nil, put_in(emit(state, :notice, %{text: @recall_failed}).phase.turn.recall_failed, true)}

  defp recall_notice(state, :failed), do: {nil, state}
  defp recall_notice(state, recall), do: {recall, state}

  def summarized(%State{phase: %{turn: %Turn{compact: :reported}}} = state),
    do: TurnLoop.progress(Wait.finish(state, {:done, :end_turn, %{}}))

  def summarized(state), do: start(state, nil)

  def down_reason(:killed), do: :context_timeout
  def down_reason(reason), do: {:task_exit, reason}
end
