defmodule Helyx.Session.Server.Prepare do
  @moduledoc false

  import Helyx.Session.Server.State, only: [ask: 4]

  alias Helyx.Context
  alias Helyx.Session.Server.{Compaction, Records, State, Summary, TurnLoop, Wait}
  alias Helyx.Session.Server.Flow.{Live, Preparing}
  alias Helyx.Session.Turn

  def start(%State{phase: %Preparing{turn: %Turn{compact: text}}} = state, _trigger)
      when is_binary(text),
      do: TurnLoop.submit(state)

  def start(%State{phase: %{turn: %Turn{id: turn_id} = turn}} = state, trigger) do
    %State{plugins: plugins, deadline_ms: %{prepare: ms}} = state

    context = %Context{messages: state.transcript, tools: state.registry.specs}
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

    prepare = fn ->
      # Read deadline before arming kill_after so the kill fires at or after the plugin deadline.
      deadline = System.monotonic_time(:millisecond) + ms
      {:ok, tref} = :timer.kill_after(ms)
      opts = [{:deadline, deadline} | opts]

      result =
        Helyx.Session.Stream.prepare(plugins.model_context, plugins.compaction, context, opts)

      :timer.cancel(tref)
      {:prepared, base(result, context.messages)}
    end

    sup = Helyx.Core.task_supervisor(state.core)

    %Task{pid: pid, ref: ref} =
      Task.Supervisor.async_nolink(sup, Helyx.Reason, :task, ["prepare task crashed", prepare])

    put_in(state.phase.turn.prepare, {ref, pid, context.messages})
  end

  # Send :base instead of copying unchanged transcript messages back from the prepare Task.
  defp base({:ok, %Context{messages: messages} = built}, messages),
    do: {:ok, %{built | messages: :base}}

  defp base(result, _messages), do: result

  def prepared(
        %State{phase: %{turn: %Turn{prepare: {_ref, _pid, messages}}}} = state,
        {:ok, %Context{messages: :base} = context}
      ),
      do: prepared(state, {:ok, %{context | messages: messages}})

  def prepared(%State{phase: %{turn: %Turn{} = turn} = phase} = state, {:summarize, plan}),
    do: Summary.start(%{state | phase: %{phase | turn: %{turn | prepare: nil}}}, plan)

  def prepared(%State{phase: %{turn: %Turn{compact: text} = turn} = phase} = state, result)
      when is_binary(text) do
    state = %{state | phase: %{phase | turn: %{turn | prepare: nil}}}

    case result do
      {:ok, _context} -> TurnLoop.progress(Compaction.unsupported(state))
      {:error, reason} -> TurnLoop.fail_turn(reason, state)
    end
  end

  def prepared(%State{phase: %Preparing{turn: %Turn{} = turn} = phase} = state, result) do
    state = %{state | phase: %{phase | turn: %{turn | prepare: nil}}}

    case result do
      {:ok, context} ->
        state = Records.system_prompt(state, context.system)

        TurnLoop.submit(%{
          state
          | phase: %{state.phase | turn: %{state.phase.turn | context: context}}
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
        {:ok, context} -> {{:ok, context}, Records.system_prompt(state, context.system)}
        error -> {error, state}
      end

    from = ask(state, pid, {:context, turn.id, result}, :reply)
    turn = %{turn | prepare: nil}
    %{state | phase: %Live{turn: turn, provider: phase.provider, pending: from}}
  end

  def summarized(%State{phase: %{turn: %Turn{compact: :reported}}} = state),
    do: TurnLoop.progress(Wait.finish(state, {:done, :end_turn, %{}}))

  def summarized(state), do: start(state, nil)

  def down_reason(:killed), do: :context_timeout
  def down_reason(reason), do: {:task_exit, reason}
end
