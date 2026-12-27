defmodule Helyx.Tool.Agent do
  @moduledoc """
  Runs a task in a child session (subagent) and returns its final assistant
  text. Inherits the parent turn's Core, model, working directory,
  `:provider_opts`, ModelContext plugin, and tools (excluding coordinator,
  `agent`, `question`, and `tool_search`) with a fresh context. Its id
  derives from the parent call so it stays out of the session list.

  Returns an error if the child turn fails or stops abnormally. `release/3`
  propagates the child stop report so an unconfirmed child stays held.
  """

  @behaviour Helyx.Tool

  alias Helyx.Tool.Args

  @impl true
  def name, do: "agent"

  @impl true
  def concurrent?, do: true

  @impl true
  def description do
    "Give a task to a subagent: a new agent with your tools but this one, your model, " <>
      "your working folder, and no history of this conversation. It returns the subagent's " <>
      "final answer. The prompt must hold the whole task and the context it needs. " <>
      "Calls in one response run at the same time."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "description" => %{"type" => "string", "description" => "A short label of the task"},
        "prompt" => %{"type" => "string", "description" => "The whole task for the subagent"}
      },
      "required" => ["description", "prompt"]
    }
  end

  @impl true
  def run(args, cwd) do
    with {:ok, args} <- Args.check(args, parameters()) do
      context = Helyx.Tool.context()

      # Subagents have no interactive user (`question`), open no tool sources (`tool_search`),
      # and cannot spawn detached sessions or persistent automations.
      excluded = [
        name(),
        "question",
        "tool_search",
        "session_create",
        "session_send",
        "session_wait",
        "session_read",
        "session_delegate",
        "schedule",
        "schedule_list",
        "schedule_delete",
        "subscription_list",
        "subscription_delete"
      ]

      tools_spec =
        if context.tools_restricted?,
          do: context.tools -- excluded,
          else: {:exclude, excluded}

      case Helyx.Subagent.run(context, cwd, tools_spec, args["prompt"]) do
        {:error, {:start, reason}} -> {:error, start_error(reason)}
        result -> result
      end
    end
  end

  @impl true
  def release(children, _mode, deadline), do: Helyx.Subagent.release(children, deadline)

  defp start_error(:too_many_sessions),
    do:
      "agent: the server runs as many sessions as it can; do this task yourself, " <>
        "without the agent tool"

  defp start_error(reason), do: "agent: the session did not start: " <> Helyx.Reason.text(reason)
end
