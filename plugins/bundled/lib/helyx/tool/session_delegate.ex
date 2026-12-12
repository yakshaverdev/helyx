defmodule Helyx.Tool.SessionDelegate do
  @moduledoc """
  The coordinator tool `session_delegate`: starts a session that Hub owns,
  for the user of the calling session, sends it a task, and returns at once.
  Like `session_create`, the session is a thread of the calling session,
  the caps of the user hold (`Helyx.Hub.start_session/3`), and `worktree`
  starts it in a new git worktree.

  Unlike `session_create`, the folder defaults to the folder of the calling
  session, the mode is optional, `model` can name a `provider/model`, and
  with `notify_parent` (the default) a watcher
  (`Helyx.Coordinator.DelegateWatcher`) wakes the calling session with the
  outcome of the task when its turn ends, when it waits on an ask, or when
  it stops. The parent gets the outcome as a follow-up: a new turn when it
  is idle, a queued turn after the running one when it is busy. See
  `docs/features/coordinator.md`.
  """

  @behaviour Helyx.Tool

  alias Helyx.{Coordinator, ModelRef, Session, Worktree}
  alias Helyx.Coordinator.DelegateWatcher
  alias Helyx.Tool.Args

  @max_title_bytes 120

  @impl true
  def name, do: "session_delegate"

  @impl true
  def concurrent?, do: true

  @impl true
  def description do
    "Delegate a task to a new background session and return at once. Optionally run it " <>
      "on another provider/model, in another folder, or in a new git worktree on the " <>
      "branch helyx/<branch>. By default this session is woken with the outcome of the " <>
      "task when it ends or waits on an ask, so end your turn and do not poll it. " <>
      "Call it once per task to run several tasks at once."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "prompt" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => Session.max_text_bytes(),
          "description" => "The task for the delegated session"
        },
        "title" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => @max_title_bytes,
          "description" => "A short name of the task, at most #{@max_title_bytes} bytes"
        },
        "model" => %{
          "type" => "string",
          "description" => "The model as provider/model; the mode's or this session's by default"
        },
        "mode" => %{
          "type" => "string",
          "description" => "The mode of the session; none by default"
        },
        "folder" => %{
          "type" => "string",
          "description" => "The absolute path of the working folder; this session's by default"
        },
        "worktree" => %{
          "type" => "object",
          "description" => "Start the session in a new git worktree of the folder",
          "properties" => %{
            "branch" => %{
              "type" => "string",
              "description" =>
                "The name after helyx/, at most 64 bytes of lowercase letters, " <>
                  "digits, '.', '_', '/', and '-'"
            },
            "base" => %{
              "type" => "string",
              "description" => "The commit that the worktree starts at; HEAD by default"
            }
          },
          "required" => ["branch"],
          "additionalProperties" => false
        },
        "notify_parent" => %{
          "type" => "boolean",
          "default" => true,
          "description" => "Wake this session with the outcome of the task (the default)"
        }
      },
      "required" => ["prompt"]
    }
  end

  @impl true
  def run(args, cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         folder = args["folder"] || cwd,
         :ok <- folder(folder),
         {:ok, model} <- model(args["model"]),
         {:ok, env} <- Coordinator.setup(),
         {:ok, mode_opts} <- mode(args["mode"]),
         {:ok, worktree} <- worktree(args["worktree"], folder) do
      opts = %{
        cwd: if(worktree, do: Worktree.cwd(worktree), else: folder),
        model: model || mode_opts[:model] || env.context.model,
        mode_opts: mode_opts,
        title: args["title"],
        prompt: args["prompt"],
        notify?: args["notify_parent"]
      }

      delegate(env, opts, worktree)
    else
      {:error, text} -> {:error, "session_delegate: " <> text}
    end
  end

  @impl true
  defdelegate release(handles, mode, deadline), to: Helyx.Watchdog.Group

  defp folder(folder) do
    if is_binary(folder) and Path.type(folder) == :absolute and File.dir?(folder),
      do: :ok,
      else: {:error, "the folder must be the absolute path of a folder that exists"}
  end

  defp model(nil), do: {:ok, nil}

  defp model(ref) do
    case ModelRef.parse(ref) do
      {:ok, parsed} -> {:ok, ModelRef.to_string(parsed)}
      {:error, _} -> {:error, "the model must be provider/model, not #{inspect(ref)}"}
    end
  end

  defp mode(nil), do: {:ok, []}
  defp mode(name), do: Coordinator.mode(name)

  defp worktree(nil, _folder), do: {:ok, nil}

  defp worktree(worktree, folder),
    do: Worktree.create(folder, worktree["branch"], worktree["base"])

  # Run the launch unlinked so aborting this tool call cannot leave an unwatched or unrecorded session.
  defp delegate(env, opts, worktree) do
    task =
      Task.Supervisor.async_nolink(Helyx.Core.task_supervisor(env.core), fn ->
        launch(env, opts)
      end)

    case Task.await(task, :infinity) do
      {:ok, session} -> {:ok, result(session, opts, worktree)}
      {:error, text} -> {:error, error(text, worktree)}
    end
  end

  defp launch(env, opts) do
    with {:ok, session} <- start(env, opts),
         {:ok, watcher} <- watch(env, session, opts) do
      prompt(env, session, watcher, opts.prompt)
    end
  end

  defp start(env, opts) do
    start_opts = [
      cwd: opts.cwd,
      model: opts.model,
      model_context: opts.mode_opts[:model_context],
      tools: opts.mode_opts[:tools],
      thread_of: env.context.session_id
    ]

    case Helyx.Hub.start_session(env.hub, env.user, start_opts) do
      {:ok, session} -> {:ok, session}
      {:error, reason} -> {:error, "the session did not start: " <> Coordinator.text(reason)}
    end
  end

  defp watch(_env, _session, %{notify?: false}), do: {:ok, nil}

  defp watch(env, session, opts) do
    watch = %DelegateWatcher{
      hub: env.hub,
      user: env.user,
      core: env.core,
      parent_id: env.context.session_id,
      child_id: session.id,
      title: opts.title
    }

    case DelegateWatcher.start(watch) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, reason} ->
        _ = Helyx.Sessions.stop(session)

        {:error,
         "the watch of the session #{session.id} did not start, so it was stopped: " <>
           Coordinator.text(reason)}
    end
  end

  defp prompt(env, session, watcher, text) do
    params = %{"session" => session.id, "text" => text}

    with :ok <- Helyx.Hub.authorize(env.hub, env.user, "prompt", params),
         :ok <- Session.prompt(session, text, Coordinator.origin(env)) do
      {:ok, session}
    else
      {:error, reason} ->
        if watcher, do: DelegateWatcher.cancel(watcher)
        _ = Helyx.Sessions.stop(session)

        {:error,
         "the prompt was not sent, so the session #{session.id} was stopped: " <>
           Coordinator.text(reason)}
    end
  end

  defp result(session, opts, worktree) do
    hint =
      if opts.notify?,
        do:
          "The parent session will be woken automatically when this delegated task " <>
            "completes; do not poll it.",
        else: "No wake-up is set; follow the task with session_wait and session_read."

    %{
      "session_id" => session.id,
      "title" => opts.title,
      "cwd" => opts.cwd,
      "model" => opts.model,
      "status" => "running",
      "notify_parent" => opts.notify?,
      "hint" => hint
    }
    |> branch(worktree)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> JSON.encode!()
  end

  defp branch(map, nil), do: map
  defp branch(map, worktree), do: Map.merge(map, %{"branch" => worktree.branch})

  defp error(text, nil), do: "session_delegate: " <> text

  defp error(text, worktree) do
    "session_delegate: " <>
      text <> "; the worktree #{worktree.path} on the branch #{worktree.branch} stays"
  end
end
