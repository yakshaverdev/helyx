defmodule Helyx.Tool.Agent do
  @moduledoc """
  Runs a task in a child session and gives its final text back: a subagent.
  The child is a normal session of the same Core, with the model of the
  parent's turn, its working folder, its `:provider_opts`, its ModelContext
  plugin, its tools but this one, `question`, and `tool_search`, and a fresh
  context. Its id
  derives from its link to the parent call, so it is out of the session list.

  The result is the text of the child's last assistant message; a failed or
  ended child turn gives an error result. `release/3` takes the stop report of
  the child, and a child whose report is not `:ok` stays held. The design and
  the bounds are in `docs/features/agent-tool.md`.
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
