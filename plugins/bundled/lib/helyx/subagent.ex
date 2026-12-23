defmodule Helyx.Subagent do
  @moduledoc false

  alias Helyx.{Event, Message, Session}

  @doc false
  @spec run(map(), String.t() | nil, [String.t()] | {:exclude, [String.t()]}, String.t()) ::
          {:ok, String.t()} | {:error, String.t() | {:start, term()}}
  def run(context, cwd, tools, prompt) do
    tools_opt =
      case tools do
        {:exclude, excluded} ->
          [exclude_tools: excluded]

        list when is_list(list) ->
          parent_tools = Map.get(context, :tools)

          scoped =
            if is_list(parent_tools), do: Enum.filter(list, &(&1 in parent_tools)), else: list

          [tools: scoped]
      end

    opts =
      ([
         model: context.model,
         cwd: cwd,
         provider_opts: context.provider_opts,
         model_context: context.model_context,
         parent: %{session_id: context.session_id, call_id: context.call_id},
         permission_mode: context.permission_mode,
         interaction_mode: context.interaction_mode
       ] ++ tools_opt)
      |> maybe_put(:max_output_tokens, context.max_output_tokens)
      |> maybe_put(:providers, context.providers)

    core = context.core
    parent = Session.pid(%Session{id: context.session_id, core: core})
    {owner, monitor} = start_owner(core, opts, parent)

    receive do
      {^owner, {:ok, {child, _pid}}} ->
        handle = {child, owner}
        :ok = Helyx.Tool.hold(handle)
        result = ask(child, prompt)
        if report(owner, monitor) == :ok, do: :ok = Helyx.Tool.unhold([handle])
        result

      {^owner, {:error, reason}} ->
        {:error, {:start, reason}}

      {:DOWN, ^monitor, :process, ^owner, reason} ->
        {:error, {:start, reason}}
    end
  end

  @doc false
  @spec release([{Session.t(), pid()}], integer()) :: [{Session.t(), pid()}]
  def release(children, deadline) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    reports =
      Task.async_stream(children, fn {_child, owner} -> report(owner, Process.monitor(owner)) end,
        max_concurrency: length(children),
        timeout: timeout,
        on_timeout: :kill_task
      )

    for {report, child} <- Enum.zip(reports, children), report != {:ok, :ok}, do: child
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  # Spawn a separate owner process to start and stop the child so a kill between start and hold cannot leak it.
  defp start_owner(core, opts, parent) do
    task = self()

    {:ok, owner} =
      Task.Supervisor.start_child(Helyx.Core.task_supervisor(core), fn ->
        watch = {task, Process.monitor(task), Process.monitor(parent)}

        result =
          with {:ok, child} <- Helyx.Sessions.start(core, opts),
               do: {:ok, {child, Session.pid(child)}}

        send(task, {self(), result})
        with {:ok, {_child, pid}} when is_pid(pid) <- result, do: own(pid, watch, nil)
      end)

    {owner, Process.monitor(owner)}
  end

  # Stop by pid (not id) at most once, caching the stop report for both the task and release/2.
  defp own(pid, {task, task_ref, parent_ref} = watch, report) do
    receive do
      {:report, from, ref} ->
        report = report || Helyx.Sessions.stop(pid)
        send(from, {ref, report})
        if from == task, do: own(pid, watch, report)

      {:DOWN, ^task_ref, :process, ^task, :normal} when report != nil ->
        :ok

      {:DOWN, ^task_ref, :process, ^task, _reason} ->
        own(pid, watch, report || Helyx.Sessions.stop(pid))

      {:DOWN, ^parent_ref, :process, _parent, _reason} ->
        report || Helyx.Sessions.stop(pid)
    end
  end

  defp report(owner, monitor) do
    send(owner, {:report, self(), monitor})

    receive do
      {^monitor, report} ->
        Process.demonitor(monitor, [:flush])
        report

      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        :gone
    end
  end

  # Product origin prevents skill/command expansion on model-authored prompts.
  defp ask(child, prompt) do
    with {:ok, _snapshot, ref} <- Session.subscribe(child, attends: false),
         :ok <- Session.prompt(child, prompt, origin: %{kind: :product, id: child.id}) do
      await(child, ref, nil)
    else
      {:error, :session_not_found} -> {:error, "the session ended"}
      {:error, reason} -> {:error, "the prompt was not sent: #{reason}"}
    end
  end

  defp await(child, ref, last) do
    receive do
      {:helyx_event, %Event{} = event} ->
        :ok = Session.ack(child, event)

        case event do
          %Event{type: :message_end, data: %{message: %Message{role: :assistant} = message}} ->
            await(child, ref, message)

          %Event{type: :turn_end, data: %{outcome: :done}} ->
            {:ok, if(last, do: Message.text(last), else: "")}

          %Event{type: :turn_end, data: %{outcome: :error, error: error}} ->
            {:error, "the turn failed: " <> error}

          %Event{type: :turn_end, data: %{outcome: :aborted}} ->
            {:error, "the turn was aborted"}

          _event ->
            await(child, ref, last)
        end

      {:helyx_end, ^ref, :slow} ->
        {:error, "its events were not read in time"}

      {:DOWN, ^ref, :process, _pid, reason} ->
        {:error, "the session ended (#{Session.end_reason(reason)})"}
    end
  end
end
