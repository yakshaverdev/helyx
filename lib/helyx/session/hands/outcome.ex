defmodule Helyx.Session.Hands.Outcome do
  @moduledoc false

  alias Helyx.Session.Background
  alias Helyx.Session.Hands.Entry

  def of(%Entry{kind: {:call, call_id}, turn_id: turn_id}, result),
    do: tool_result(turn_id, call_id, result)

  def of(%Entry{kind: {:placed, call_id, _place}, turn_id: turn_id}, result),
    do: tool_result(turn_id, call_id, result)

  def of(%Entry{kind: {:run, id}}, result),
    do: {:background_end, Background.end_message(id, checked(result))}

  def of(%Entry{kind: {:settle, ref}}, answer), do: {:settle_answer, ref, answer}

  def of(%Entry{kind: {:approval, call_id}, turn_id: turn_id}, result),
    do: {:approval_result, turn_id, call_id, decision(result)}

  def of(%Entry{kind: :provider, task: task}, result),
    do: {:provider_down, task.pid, down_reason(result)}

  def tool_result(turn_id, call_id, result),
    do: {:tool_result, turn_id, call_id, checked(result)}

  def refusal, do: unreleased() <> "; the call was not run"

  def unreleased, do: "a resource from an earlier call could not be released"

  # :killed comes from the armed request/connect timeout; ProviderProcess exits {:shutdown, reason}.
  defp down_reason({:exit, :killed}), do: :provider_timeout
  defp down_reason({:exit, {:shutdown, reason}}), do: reason
  defp down_reason({:exit, reason}), do: {:task_exit, reason}
  defp down_reason({:error, _text} = error), do: error

  defp decision(:allow), do: :allow
  defp decision({:deny, text}), do: {:deny, Helyx.Message.cut_result(text)}

  defp decision({:exit, reason}) do
    Helyx.Reason.log("approval chain crashed", reason)
    decision({:deny, "the approval chain crashed: " <> Helyx.Reason.text(reason)})
  end

  defp checked({:exit, reason}) do
    Helyx.Reason.log("tool crashed", reason)
    checked({:error, "tool crashed: " <> Helyx.Reason.text(reason)})
  end

  defp checked({:started, result, pid}), do: {:started, checked(result), pid}

  defp checked({status, text}), do: {status, Helyx.Message.cut_result(text)}

  defp checked({status, text, blocks}), do: {status, Helyx.Message.cut_result(text), blocks}
end
