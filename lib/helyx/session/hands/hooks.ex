defmodule Helyx.Session.Hands.Hooks do
  @moduledoc false

  alias Helyx.Session.Hands
  alias Helyx.Session.Hands.{End, Entry, Outcome, Release, Run, State}

  def start(state, from, pid, request) do
    case State.chain_call(state, pid) do
      nil -> state
      {turn_id, call_id} -> start(state, from, request, turn_id, call_id)
    end
  end

  defp start(state, from, request, turn_id, call_id) do
    run = Map.merge(request, %{from: from, turn_id: turn_id, call_id: call_id})

    cond do
      state.unconfirmed != [] ->
        answer(state, run, {:failed, Outcome.unreleased()})

      Helyx.Core.plugin_disabled?(state.core, request.module) ->
        answer(state, run, {:failed, "the hook plugin is disabled"})

      true ->
        {task, state} =
          Hands.spawn_task(state, {:hook, call_id, run}, turn_id, request.module, fn ->
            # Arm kill timer inside the Task so the limit holds even if hands is busy releasing.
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

  def deliver(state, ref, result) do
    %Entry{task: task, kind: {:hook, _call_id, run}} = Map.fetch!(state.tasks, ref)
    result = limit(result, run)
    mode = if result == :limit, do: :cancel, else: :deliver
    {left, state} = End.finish(state, [ref], mode, state.release_ms, false)
    outcome = if Release.error(left), do: unreleased(), else: outcome(result, run)
    run = Map.put(run, :pid, task.pid)
    answer(state, run, outcome)
  end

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

  # Send hook record before replying so the session closes any open ask before the next hook runs.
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

  defp call_id({:settle, _ref}), do: nil
  defp call_id(call_id), do: call_id

  defp recorded?(:after_tool, {:answer, :keep}), do: false
  defp recorded?(:before_settle, {:answer, :settle}), do: false
  defp recorded?(_point, _outcome), do: true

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

    case Map.get(state.hooks, :before_tool, []) do
      [] ->
        send(
          state.session,
          {:approval_result, turn_id, call.id, {:deny, "no approval hook is active"}}
        )

        state

      hooks ->
        extra = %{
          core: state.core,
          tools: Hands.filter_tools(Map.keys(state.tools), context),
          tool: call.name,
          call_id: call.id
        }

        context = context |> Map.merge(extra) |> Map.delete(:turn_tools)

        {_task, state} =
          Hands.spawn_task(state, {:approval, call.id}, turn_id, nil, fn ->
            Process.put(:helyx_call, context)
            Chain.approve(call, cwd, turn_id, hooks, provider)
          end)

        state
    end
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
    hooks = Map.get(state.hooks, :before_settle, [])

    extra = %{
      core: state.core,
      tools: Hands.filter_tools(Hands.Sources.names(state), context),
      tool: nil,
      call_id: nil,
      source: nil
    }

    context = context |> Map.merge(extra) |> Map.delete(:turn_tools)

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
