defmodule Helyx.Tool.SessionRead do
  @moduledoc """
  The coordinator tool `session_read`: the transcript of a running session
  that the user of the calling session may read, newest messages first to
  fit, or with a `question` the answer of a child session that reads it,
  as the agent tool runs a child (`Helyx.Subagent`). The read takes the
  check of the wire `history` (`Helyx.Hub.authorize/4`). See
  `docs/features/coordinator.md` for the bounds.
  """

  @behaviour Helyx.Tool

  alias Helyx.{Coordinator, Message, Session}
  alias Helyx.Tool.Args

  @tail 1_000
  @child_bytes 262_144
  @max_question_bytes 16_384
  @left_out "[earlier messages left out]\n\n"

  @impl true
  def name, do: "session_read"

  @impl true
  def concurrent?, do: true

  @impl true
  def description do
    "Read the transcript of a running session, newest messages kept. With a question, a " <>
      "helper agent reads the transcript and gives only its answer to the question."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "description" => "The id of the session"},
        "question" => %{
          "type" => "string",
          "maxLength" => @max_question_bytes,
          "default" => "",
          "description" => "Optional: what to find out from the transcript"
        }
      },
      "required" => ["id"]
    }
  end

  @impl true
  def run(args, cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         :ok <- checked(args["id"]),
         {:ok, env} <- Coordinator.setup(),
         :ok <- authorized(env, args["id"]),
         {:ok, text} <- read(Coordinator.session(env, args["id"]), budget(args["question"])) do
      answer(env, text, args["question"], cwd)
    else
      {:error, text} when is_binary(text) -> {:error, "session_read: " <> text}
    end
  end

  @impl true
  def release(children, _mode, deadline), do: Helyx.Subagent.release(children, deadline)

  defp checked(id) do
    if Coordinator.id?(id),
      do: :ok,
      else: {:error, "the id must be a session id"}
  end

  defp authorized(env, id) do
    case Helyx.Hub.authorize(env.hub, env.user, "history", %{"session" => id}) do
      :ok -> :ok
      {:error, reason} -> {:error, Coordinator.text(reason)}
    end
  end

  defp budget(""), do: Message.max_result_bytes()
  defp budget(_question), do: @child_bytes

  # Subscribe in a short-lived Task so the subscription drops immediately and doesn't flood our mailbox.
  defp read(session, budget) do
    task =
      Task.async(fn ->
        case Session.subscribe(session, tail: @tail, attends: false) do
          {:ok, snapshot, _ref} -> {:ok, render(session.id, snapshot, budget)}
          {:error, :session_not_found} -> read_saved(session, budget)
          {:error, reason} -> {:error, Coordinator.text(reason)}
        end
      end)

    Task.await(task, :infinity)
  end

  defp read_saved(%Session{core: core, id: id}, budget) do
    with dir when is_binary(dir) <- Helyx.Core.config(core, :sessions_dir),
         {:ok, resumed} <- Helyx.Store.load_session(Helyx.Core.store(core), id) do
      {:ok, render_body(id, resumed.messages, false, false, budget)}
    else
      {:error, reason} -> {:error, Coordinator.text(reason)}
      _missing -> {:error, Coordinator.text(:session_not_found)}
    end
  end

  defp answer(_env, text, "", _cwd), do: {:ok, text}

  defp answer(env, text, question, cwd) do
    prompt =
      "Answer the question from the transcript of a session below. Give only the answer.\n\n" <>
        "Question: " <> question <> "\n\nTranscript:\n\n" <> text

    tools_spec =
      if env.context.tools_restricted?,
        do: [],
        else: {:exclude, env.context.tools}

    case Helyx.Subagent.run(env.context, cwd, tools_spec, prompt) do
      {:error, {:start, reason}} ->
        {:error, "session_read: the helper agent did not start: " <> Coordinator.text(reason)}

      {:error, text} ->
        {:error, "session_read: " <> text}

      ok ->
        ok
    end
  end

  @doc false
  def render(id, snapshot, budget) do
    render_body(id, snapshot.messages, snapshot.turn != nil, snapshot.older > 0, budget)
  end

  defp render_body(id, messages, turn?, older?, budget) do
    state = if turn?, do: "a turn runs", else: "no turn runs"
    head = "session #{id}, #{state}\n\n"
    room = budget - byte_size(head) - byte_size(@left_out)
    {parts, cut?} = newest(Enum.reverse(messages), room, [])
    left_out = if cut? or older?, do: @left_out, else: ""
    IO.iodata_to_binary([head, left_out | parts])
  end

  defp newest([], _room, acc), do: {acc, false}

  defp newest([message | rest], room, acc) do
    part = part(message) <> "\n\n"

    if byte_size(part) <= room,
      do: newest(rest, room - byte_size(part), [part | acc]),
      else: {[Helyx.Text.cap(part, room, :tail) | acc], true}
  end

  defp part(%Message{role: :user} = m), do: "user: " <> Message.text(m)

  defp part(%Message{role: :assistant, content: content} = m) do
    calls = for %Message.ToolCall{name: name} <- content, do: " [tool call: #{name}]"
    IO.iodata_to_binary(["assistant: ", Message.text(m) | calls])
  end

  defp part(%Message{role: :tool_result} = m),
    do: "tool result (#{m.tool_name}): " <> Message.text(m)
end
