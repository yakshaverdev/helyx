defmodule Helyx.Session.Hands.Hooks do
  @moduledoc false
  # The hook Tasks of `Helyx.Session.Hands` (docs/features/hooks.md): the start
  # of a hook for the call Task that runs its chain, its limit, its release, the
  # answer to the call Task, and the record to the session. The run of a hook is
  # in the kind of its entry in the state (`Helyx.Session.Hands.Entry`). The
  # answer of a hook is `{:answer, answer}` or `{:failed, how}`.

  alias Helyx.Session.Hands
  alias Helyx.Session.Hands.{End, Entry, Outcome, Release, Run, State}

  # Once a handle is unconfirmed, a hook start is refused: a failed hook. A
  # request of a Task that a cancel killed after it sent it finds no Task and
  # gets no answer.
  def start(state, from, pid, request) do
    case State.chain_call(state, pid) do
      nil -> state
      {turn_id, call_id} -> start(state, from, request, turn_id, call_id)
    end
  end

  defp start(state, from, request, turn_id, call_id) do
    run = Map.merge(request, %{from: from, turn_id: turn_id, call_id: call_id})

    if state.unconfirmed != [] do
      answer(state, run, {:failed, Outcome.unreleased()})
    else
      {task, state} =
        Hands.spawn_task(state, {:hook, call_id, run}, turn_id, request.module, fn ->
          # The kill is armed at the OTP timer server as the Task's first act,
          # so the limit holds while the hands are busy with a release; a reply
          # that came before the kill counts.
          {:ok, _tref} = :timer.kill_after(request.ms)
          Helyx.Session.Ask.await_go()
          Process.put(:helyx_call, request.context)
          Run.hook(request.module, request.point, request.input)
        end)

      run = Map.put(run, :started_ms, System.monotonic_time(:millisecond))
      entry = Map.fetch!(state.tasks, task.ref)
      State.put(state, task.ref, %{entry | kind: {:hook, call_id, run}})
    end
  end

  # The end of a hook Task, however it ended: its handles are released first,
  # so the chain goes on only after the release.
  def deliver(state, ref, result) do
    %Entry{task: task, kind: {:hook, _call_id, run}} = Map.fetch!(state.tasks, ref)
    result = limit(result, run)
    mode = if result == :limit, do: :cancel, else: :deliver
    {left, state} = End.finish(state, [ref], mode, state.release_ms, false)
    outcome = if Release.error(left), do: unreleased(), else: outcome(result, run)
    run = Map.put(run, :pid, task.pid)
    answer(state, run, outcome)
  end

  # A kill at or after the limit is the armed kill.
  defp limit({:exit, :killed} = result, run) do
    if System.monotonic_time(:millisecond) - run.started_ms >= run.ms, do: :limit, else: result
  end

  defp limit(result, _run), do: result

  defp outcome({:exit, reason}, _run) do
    Helyx.Reason.log("hook crashed", reason)
    {:failed, "it crashed: " <> Helyx.Reason.text(reason)}
  end

  defp outcome(:limit, run), do: {:failed, "it ran past its limit of #{run.ms} ms"}
  defp outcome(answer, _run), do: answer

  defp unreleased, do: {:failed, "a resource of the hook could not be released"}

  # The record goes to the session before the call Task gets the answer, and so
  # before the record of the next hook: the session ends an ask of the ended
  # hook Task `pid` there. A refused start has no Task.
  defp answer(state, run, outcome) do
    if recorded?(run.point, outcome) do
      record = %{
        point: run.point,
        call_id: call_id(run.call_id),
        hook: run.module,
        outcome: outcome,
        call: run.record,
        pid: Map.get(run, :pid)
      }

      send(state.session, {:hook_answer, run.turn_id, record})
    end

    GenServer.reply(run.from, outcome)
    state
  end

  # A `before_settle` hook has no call, and its entry no call id.
  defp call_id({:settle, _ref}), do: nil
  defp call_id(call_id), do: call_id

  # Every answer of a `before_tool` hook; a keep and a settle change nothing
  # (ADR 0013 §6).
  defp recorded?(:after_tool, {:answer, :keep}), do: false
  defp recorded?(:before_settle, {:answer, :settle}), do: false
  defp recorded?(_point, _outcome), do: true

  # The call Task of `call_id` ended while its hook ran: the hook is killed and
  # its handles released with `:cancel` before the call delivers. Its caller is
  # gone: no answer.
  def orphans(state, turn_id, call_id) do
    refs =
      for {ref, %Entry{turn_id: ^turn_id, kind: {:hook, ^call_id, _run}}} <- state.tasks, do: ref

    {_left, state} = End.finish(state, refs, :cancel, state.release_ms, true)
    state
  end
end

defmodule Helyx.Session.Hands.Approval do
  @moduledoc false

  alias Helyx.Message.ToolCall
  alias Helyx.Session.Hands
  alias Helyx.Session.Hands.Chain

  @spec request(pid(), String.t(), ToolCall.t(), map(), String.t()) :: :ok
  def request(hands, turn_id, %ToolCall{} = call, context, provider),
    do: GenServer.cast(hands, {:approve, turn_id, call, context, provider})

  def start(state, {:approve, turn_id, call, context, provider}) do
    cwd = state.cwd
    hooks = Map.get(state.hooks, :before_tool, [])
    extra = %{core: state.core, tools: Map.keys(state.tools), tool: call.name, call_id: call.id}
    context = Map.merge(context, extra)

    {_task, state} =
      Hands.spawn_task(state, {:approval, call.id}, turn_id, nil, fn ->
        Process.put(:helyx_call, context)
        Chain.approve(call, cwd, turn_id, hooks, provider)
      end)

    state
  end
end

defmodule Helyx.Session.Hands.Settle do
  @moduledoc false

  alias Helyx.Session.Hands
  alias Helyx.Session.Hands.Chain

  @spec request(pid(), String.t(), Helyx.Hook.settle(), map()) :: reference()
  def request(hands, turn_id, input, context) do
    ref = make_ref()
    GenServer.cast(hands, {:settle, ref, turn_id, input, context})
    ref
  end

  def start(state, {:settle, ref, turn_id, input, context}) do
    hooks = Map.fetch!(state.hooks, :before_settle)

    extra = %{
      core: state.core,
      tools: Hands.Sources.names(state),
      tool: nil,
      call_id: nil,
      source: nil
    }

    context = Map.merge(context, extra)

    {_task, state} =
      Hands.spawn_task(state, {:settle, ref}, turn_id, nil, fn ->
        Process.put(:helyx_call, context)
        Chain.settle(hooks, input)
      end)

    state
  end
end

defmodule Helyx.Session.Hands.Release do
  @moduledoc false

  def run(by_tool, mode, ms, core) do
    deadline = System.monotonic_time(:millisecond) + ms
    supervisor = Helyx.Core.task_supervisor(core)

    tasks =
      for {tool, handles} <- by_tool, handles != [] do
        release = fn -> tool.release(handles, mode, deadline) end

        {tool, handles,
         Task.Supervisor.async(supervisor, Helyx.Reason, :task, ["tool release crashed", release])}
      end

    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    results =
      Task.yield_many(Enum.map(tasks, &elem(&1, 2)), timeout: timeout, on_timeout: :kill_task)

    for {{tool, handles, _task}, {_task2, result}} <- Enum.zip(tasks, results),
        left = still_held(result, handles),
        left != [],
        into: %{},
        do: {tool, left}
  end

  defp still_held({:ok, left}, handles) when is_list(left) do
    if List.improper?(left) or left -- handles != [], do: handles, else: left
  end

  defp still_held(_failed, handles), do: handles

  def add(a, b), do: Map.merge(a, b, fn _tool, x, y -> x ++ y end)

  def error(left) when left == %{}, do: nil

  def error(left) do
    Helyx.Reason.log_term("a resource could not be released", left)
    {:error, "a resource of the call could not be released"}
  end
end
