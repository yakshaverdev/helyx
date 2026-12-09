defmodule Helyx.Provider.Codex.Check do
  @moduledoc false
  # Validates state-mutating Codex JSON-RPC frames before dispatch; malformed frames stop the provider.

  alias Helyx.{HarnessIO, Message}
  alias Helyx.Provider.Codex.Items

  @lost "no rollout found for thread id "

  @ended %{
    "commandExecution" => ~w(completed failed declined),
    "fileChange" => ~w(completed failed declined),
    "mcpToolCall" => ~w(completed failed),
    "collabAgentToolCall" => ~w(completed failed interrupted)
  }
  @turn_lines ~w(turn/started turn/completed item/started item/completed)
  @turn_ends ~w(completed failed interrupted)
  @agent_kinds ~w(started interacted interrupted completed)

  def malformed(%{"id" => _, "method" => method}, _state) when method in @turn_lines,
    do: method

  def malformed(%{"id" => _, "method" => _}, _state), do: nil

  def malformed(%{"id" => id} = answer, %{due: due} = state) when is_map_key(due, id),
    do: if(answer?(due[id], answer, state), do: nil, else: due[id])

  def malformed(%{"method" => method, "params" => %{"threadId" => thread} = params}, state)
      when method in @turn_lines and thread == state.thread and is_binary(thread),
      do: if(line?(method, params), do: nil, else: method)

  def malformed(%{"method" => method, "params" => %{"threadId" => thread}}, _state)
      when method in @turn_lines and is_binary(thread),
      do: nil

  def malformed(%{"method" => method}, _state) when method in @turn_lines, do: method

  def malformed(_object, _state), do: nil

  defp answer?(_method, %{"error" => _, "result" => _}, _state), do: false

  defp answer?("thread/resume", %{"error" => %{"code" => -32_600, "message" => message}}, state),
    do: message == @lost <> state.resume

  defp answer?("thread/resume", %{"result" => %{"thread" => %{"id" => thread}}}, state),
    do: thread == state.resume

  defp answer?("thread/resume", _answer, _state), do: false

  # Require Codex to confirm `ephemeral: true` when `persist?: false`.
  defp answer?("thread/start", %{"result" => %{"thread" => %{"id" => thread} = t}}, state)
       when is_binary(thread) and thread != "",
       do: storable?(thread) and (state.persist? or t["ephemeral"] == true)

  defp answer?("turn/start", %{"result" => %{"turn" => %{"id" => turn}}}, _state),
    do: is_binary(turn)

  defp answer?(method, %{"result" => _}, _state) when method in ["thread/start", "turn/start"],
    do: false

  defp answer?(_method, %{"error" => error}, _state), do: is_map(error)
  defp answer?(_method, %{"result" => result}, _state), do: is_map(result)
  defp answer?(_method, _answer, _state), do: false

  defp line?("turn/started", %{"turn" => %{"id" => turn}}), do: is_binary(turn)

  defp line?("turn/completed", %{"turn" => %{"id" => turn, "status" => status}}),
    do: is_binary(turn) and status in @turn_ends

  defp line?(method, %{
         "turnId" => turn,
         "item" => %{"type" => "subAgentActivity", "id" => id, "agentThreadId" => child} = item
       })
       when method in ["item/started", "item/completed"] and is_binary(turn) and is_binary(id) and
              is_binary(child),
       do: item["kind"] in @agent_kinds

  defp line?(_method, %{"item" => %{"type" => "subAgentActivity"}}), do: false

  defp line?(method, %{"turnId" => turn, "item" => %{"type" => type, "id" => id} = item})
       when method in ["item/started", "item/completed"] and is_binary(turn) and is_binary(type) and
              is_binary(id),
       do: method == "item/started" or not Items.tool_item?(type) or ended?(item)

  defp line?(_method, _params), do: false

  defp ended?(%{"type" => type, "status" => status}) when is_map_key(@ended, type),
    do: status in @ended[type]

  defp ended?(%{"type" => "imageGeneration", "status" => status}),
    do: is_binary(status) and status != "inProgress"

  defp ended?(%{"type" => type}) when is_map_key(@ended, type) or type == "imageGeneration",
    do: false

  defp ended?(_item), do: true

  defp storable?(thread), do: Message.resume_id?(HarnessIO.session_id(thread, []))
end
