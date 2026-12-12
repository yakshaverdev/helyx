defmodule CodingAgent.Permissions do
  @moduledoc false
  @behaviour Helyx.Hook

  @reads ~w(read grep find question todo tool_search skill session_read session_wait schedule_list subscription_list device_list device_screenshot request_secret render_html)
  @edits ~w(edit write)

  @impl true
  def limit(point), do: Helyx.Hook.Approval.limit(point)

  @impl true
  def before_tool(call) do
    mode = Helyx.Tool.context().permission_mode
    # Provider permission requests have already passed the provider's own
    # mode checks. Never classify them by an untrusted tool name.
    cond do
      mode == :full_access ->
        :allow

      call.provider == nil and call.tool in @reads ->
        :allow

      call.provider == nil and mode in [:auto_accept_edits, :auto] and call.tool in @edits ->
        :allow

      true ->
        Helyx.Hook.Approval.decide(call, default: :ask)
    end
  end
end
