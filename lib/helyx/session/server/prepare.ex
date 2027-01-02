defmodule Helyx.Session.Server.Prepare do
  @moduledoc false

  require Logger

  import Helyx.Session.Server.State, only: [ask: 4]

  alias Helyx.Context
  alias Helyx.Session.Server.{Calls, Compaction, Records, State, Summary, TurnLoop, Wait}
  alias Helyx.Session.Server.Flow.{Live, Preparing}
  alias Helyx.Session.{Stream, Turn}

  def start(%State{phase: %Preparing{turn: %Turn{compact: text}}} = state, _trigger)
      when is_binary(text),
      do: TurnLoop.submit(state)

  def start(%State{phase: %{turn: %Turn{id: turn_id} = turn}} = state, trigger) do
    {state, snap} = Calls.sync_plugins(state)

    if Code.ensure_loaded?(turn.provider) do
      start_prepared_task(state, snap, turn, turn_id, trigger)
    else
      TurnLoop.fail_turn({:unknown_provider, turn.model.provider}, state)
    end
  end

  defp start_prepared_task(state, snap, turn, turn_id, trigger) do
    %State{plugins: plugins, deadline_ms: %{prepare: ms}} = state

    stage = :atomics.new(1, signed: false)

    prepare_meta =
      {snap.generation, plugins.model_context, plugins.compaction, snap.product_plugins, stage}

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

    prod = snap.product_plugins

    prepare = fn ->
      # Read deadline before arming kill_after so the kill fires at or after the plugin deadline.
      deadline = System.monotonic_time(:millisecond) + ms
      {:ok, tref} = :timer.kill_after(ms)
      opts = [{:deadline, deadline} | opts]

      result =
        run_prepare(plugins.model_context, plugins.compaction, prod, stage, context, opts)

      :timer.cancel(tref)
      {:prepared, base(result, context.messages)}
    end

    sup = Helyx.Core.task_supervisor(state.core)

    %Task{pid: pid, ref: ref} =
      Task.Supervisor.async_nolink(sup, Helyx.Reason, :task, ["prepare task crashed", prepare])

    state
    |> put_in(
      [Access.key(:phase), Access.key(:turn), Access.key(:prepare)],
      {ref, pid, context.messages}
    )
    |> put_in([Access.key(:phase), Access.key(:turn), Access.key(:prepare_meta)], prepare_meta)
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
    do:
      Summary.start(
        %{state | phase: %{phase | turn: %{turn | prepare: nil, prepare_meta: nil}}},
        plan
      )

  def prepared(%State{phase: %{turn: %Turn{compact: text} = turn} = phase} = state, result)
      when is_binary(text) do
    meta = turn.prepare_meta
    state = %{state | phase: %{phase | turn: %{turn | prepare: nil, prepare_meta: nil}}}

    case result do
      {:ok, _context} ->
        TurnLoop.progress(Compaction.unsupported(state))

      {:product_failed, mod, kind, raw_reason} ->
        {state, safe_reason} = handle_product_failure(state, meta, mod, kind, raw_reason)
        TurnLoop.fail_turn(safe_reason, state)

      {:error, reason} ->
        {state, safe_reason} = handle_prepare_error(state, meta, reason)
        TurnLoop.fail_turn(safe_reason, state)
    end
  end

  def prepared(%State{phase: %Preparing{turn: %Turn{} = turn} = phase} = state, result) do
    meta = turn.prepare_meta
    state = %{state | phase: %{phase | turn: %{turn | prepare: nil, prepare_meta: nil}}}

    case result do
      {:ok, context} ->
        state = Records.system_prompt(state, Context.system_text(context))

        TurnLoop.submit(%{
          state
          | phase: %{state.phase | turn: %{state.phase.turn | context: context}}
        })

      {:product_failed, mod, kind, raw_reason} ->
        {state, safe_reason} = handle_product_failure(state, meta, mod, kind, raw_reason)
        TurnLoop.fail_turn(safe_reason, state)

      {:error, reason} ->
        {state, safe_reason} = handle_prepare_error(state, meta, reason)
        TurnLoop.fail_turn(safe_reason, state)
    end
  end

  def prepared(
        %State{phase: %Live{turn: %Turn{} = turn, provider: %{pid: pid}} = phase} = state,
        result
      ) do
    meta = turn.prepare_meta

    {result, state} =
      case result do
        {:ok, context} ->
          {{:ok, context}, Records.system_prompt(state, Context.system_text(context))}

        {:product_failed, mod, kind, raw_reason} ->
          {state, safe_reason} = handle_product_failure(state, meta, mod, kind, raw_reason)
          {{:error, safe_reason}, state}

        {:error, reason} ->
          {state, safe_reason} = handle_prepare_error(state, meta, reason)
          {{:error, safe_reason}, state}

        error ->
          {error, state}
      end

    from = ask(state, pid, {:context, turn.id, result}, :reply)
    turn = %{turn | prepare: nil, prepare_meta: nil}
    %{state | phase: %Live{turn: turn, provider: phase.provider, pending: from}}
  end

  def summarized(%State{phase: %{turn: %Turn{compact: :reported}}} = state),
    do: TurnLoop.progress(Wait.finish(state, {:done, :end_turn, %{}}))

  def summarized(state), do: start(state, nil)

  def down_reason(:killed), do: :context_timeout
  def down_reason(reason), do: {:task_exit, reason}

  # Wrap product ModelContext / Compaction callbacks at the call boundary so attribution
  # is exact (never inferred from stacktraces) and exits/exceptions never log raw call args.
  defp run_prepare(model_context, compaction, prod, stage, context, opts) do
    :atomics.put(stage, 1, 1)

    result =
      with {:ok, built} <- run_model_context(model_context, prod, context, opts) do
        :atomics.put(stage, 1, 2)
        run_compaction(compaction, prod, built, context.messages, opts)
      end

    :atomics.put(stage, 1, 0)
    result
  end

  defp run_model_context(nil, _prod, context, _opts), do: {:ok, context}

  defp run_model_context(mc, prod, context, opts) do
    if mc in prod,
      do: run_product_model_context(mc, context, opts),
      else: Stream.prepare(mc, nil, context, opts)
  end

  defp run_product_model_context(mc, context, opts) do
    case Stream.prepare(mc, nil, context, opts) do
      {:ok, built} -> {:ok, built}
      {:error, reason} -> {:product_failed, mc, :error, reason}
    end
  catch
    kind, reason -> {:product_failed, mc, kind, reason}
  end

  defp run_compaction(nil, _prod, built, _original_messages, _opts), do: {:ok, built}

  defp run_compaction(comp, prod, built, original_messages, opts) do
    if comp in prod,
      do: run_product_compaction(comp, built, original_messages, opts),
      else: Stream.prepare_compaction(comp, built, original_messages, opts)
  end

  defp run_product_compaction(comp, built, original_messages, opts) do
    case Stream.prepare_compaction(comp, built, original_messages, opts) do
      {:error, {:bad_context, :compaction} = reason} ->
        {:product_failed, comp, :error, reason}

      other ->
        other
    end
  catch
    kind, reason -> {:product_failed, comp, kind, reason}
  end

  defp handle_product_failure(
         %State{core: core} = state,
         {gen, _mc, _comp, _prod, _stage},
         mod,
         kind,
         raw
       ) do
    Logger.warning("product plugin #{inspect(mod)} failed during prepare (#{kind})")
    report_reason = sanitize_report_reason(kind, raw)
    snap = Helyx.Core.PluginState.snapshot!(core)

    state =
      if snap.generation == gen and snap.product_enabled do
        Helyx.Core.PluginState.report_product_failure(core, gen, mod, report_reason)
        Calls.refresh_plugins(state)
      else
        Calls.refresh_plugins_if_stale(state)
      end

    {state, "product plugin #{inspect(mod)} failed (entering safe mode)"}
  end

  defp handle_product_failure(state, _meta, mod, kind, _raw) do
    Logger.warning("product plugin #{inspect(mod)} failed during prepare (#{kind})")
    {state, "product plugin #{inspect(mod)} failed (entering safe mode)"}
  end

  defp handle_prepare_error(
         %State{} = state,
         {_gen, mc, comp, prod, stage} = meta,
         :context_timeout
       ) do
    active =
      case :atomics.get(stage, 1) do
        1 -> mc
        2 -> comp
        _ -> nil
      end

    if active != nil and active in prod,
      do: handle_product_failure(state, meta, active, :timeout, :context_timeout),
      else: {state, :context_timeout}
  end

  defp handle_prepare_error(state, _meta, reason), do: {state, reason}

  defp sanitize_report_reason(:error, reason), do: reason
  defp sanitize_report_reason(:timeout, reason), do: reason
  defp sanitize_report_reason(:exit, {tag, _detail}) when is_atom(tag), do: {:exit, tag}
  defp sanitize_report_reason(:exit, tag) when is_atom(tag), do: {:exit, tag}
  defp sanitize_report_reason(:exit, _other), do: :exit
  defp sanitize_report_reason(:throw, _other), do: :throw
end
