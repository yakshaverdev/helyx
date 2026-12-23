defmodule Helyx.Tool.SessionCreate do
  @moduledoc """
  The coordinator tool `session_create`: starts an independent session
  that Hub owns, for the user of the calling session, in a folder with a
  mode of the product, and sends it a first prompt. The session is not a
  child: it has no parent link in Core, and its record names the calling
  session as a thread (`docs/features/coordinator.md`). It outlives the
  call. The start goes through `Helyx.Hub.start_session/3`, so the caps of
  the user hold.

  The optional `worktree` argument starts the session in a new git worktree
  on its own branch, and a checked-in setup script runs there first. See
  `docs/features/coordinator.md` and `docs/features/worktree-sessions.md`.
  """

  @behaviour Helyx.Tool

  alias Helyx.{Coordinator, Session}
  alias Helyx.Tool.Args

  @impl true
  def name, do: "session_create"

  @impl true
  def concurrent?, do: true

  @impl true
  def description do
    "Start a new session in a folder with a mode, and send it a first prompt. " <>
      "The session runs on its own after this call; use session_wait and session_read " <>
      "to follow it. Returns the id of the session. " <>
      "With worktree, the session runs in a new git worktree on the branch helyx/<branch>."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "mode" => %{"type" => "string", "description" => "The mode of the session"},
        "folder" => %{
          "type" => "string",
          "description" => "The absolute path of the working folder of the session"
        },
        "prompt" => %{
          "type" => "string",
          "maxLength" => Session.max_text_bytes(),
          "description" => "The first prompt; empty sends none"
        },
        "worktree" => %{
          "type" => "object",
          "description" => "Start the session in a new git worktree of this folder",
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
        }
      },
      "required" => ["mode", "folder", "prompt"]
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         :ok <- Coordinator.folder(args["folder"]),
         {:ok, env} <- Coordinator.setup(),
         {:ok, mode_opts} <- Coordinator.mode(args["mode"]),
         {:ok, prepared} <-
           Coordinator.prepare_start(env, args["folder"], mode_opts, worktree: args["worktree"]) do
      create_session(args, env, prepared)
    else
      {:error, text} -> {:error, "session_create: " <> text}
    end
  end

  @impl true
  defdelegate release(handles, mode, deadline), to: Helyx.Watchdog.Group

  defp create_session(args, env, prepared) do
    case start(env, prepared.start_opts) do
      {:ok, session} ->
        started = started(session, prepared.cwd, args["mode"], prepared.worktree)
        sent(env, session, args["prompt"], started, prepared.worktree)

      {:error, text} ->
        {:error, error(text, prepared.worktree)}
    end
  end

  defp start(env, start_opts) do
    # Run `Hub.start_session/3` unlinked so aborting this tool call cannot leave an unrecorded session.
    task =
      Task.Supervisor.async_nolink(Helyx.Core.task_supervisor(env.core), fn ->
        Coordinator.start_session(env, start_opts)
      end)

    Task.await(task, :infinity)
  end

  defp started(session, cwd, mode, nil) do
    "session #{session.id} started in #{cwd} with the mode #{mode}"
  end

  defp started(session, cwd, mode, worktree) do
    "session #{session.id} started in #{cwd} with the mode #{mode} in the worktree " <>
      "#{worktree.path} on the branch #{worktree.branch}" <>
      if(worktree.setup, do: " (setup ran)", else: "")
  end

  defp error(text, worktree), do: Coordinator.worktree_error("session_create: ", text, worktree)

  defp sent(_env, _session, "", started, _worktree), do: {:ok, started <> "."}

  defp sent(env, session, prompt, started, worktree) do
    params = %{"session" => session.id, "text" => prompt}

    with :ok <- Helyx.Hub.authorize(env.hub, env.user, "prompt", params, token: env.token),
         :ok <- Session.prompt(session, prompt, Coordinator.send_opts(env)) do
      {:ok, started <> ", and it got the prompt."}
    else
      {:error, reason} ->
        _ = Helyx.Sessions.stop(session)

        {:error,
         error(
           "the prompt was not sent, so the session #{session.id} was stopped: " <>
             Coordinator.text(reason),
           worktree
         )}
    end
  end
end
