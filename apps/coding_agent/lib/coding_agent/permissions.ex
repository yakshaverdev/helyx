defmodule CodingAgent.Permissions do
  @moduledoc false
  @behaviour Helyx.Hook

  @reads ~w(read grep find question todo tool_search skill session_read session_wait schedule_list subscription_list device_list request_secret)
  @edits ~w(edit write)

  @impl true
  def limit(point), do: Helyx.Hook.Approval.limit(point)

  @impl true
  def limit(point, config), do: Helyx.Hook.Approval.limit(point, config)

  @impl true
  def before_tool(call) do
    ctx = Helyx.Tool.context()
    default = mode_default(call, ctx.permission_mode)

    case Helyx.PluginConfig.get(ctx.core, :approval_hook) do
      nil ->
        if default == :allow,
          do: :allow,
          else: Helyx.Hook.Approval.decide(call, [default: :ask], ctx.core)

      env when is_list(env) ->
        config = if Keyword.keyword?(env), do: Keyword.put_new(env, :default, default), else: env
        Helyx.Hook.Approval.decide(call, config, ctx.core)

      invalid ->
        Helyx.Hook.Approval.decide(call, invalid, ctx.core)
    end
  end

  # Provider permission requests have already passed the provider's own
  # mode checks. Never classify them by an untrusted tool name.
  defp mode_default(_call, :full_access), do: :allow
  defp mode_default(%{provider: nil, tool: tool}, _mode) when tool in @reads, do: :allow

  defp mode_default(%{provider: nil, tool: tool}, mode)
       when mode in [:auto_accept_edits, :auto] and tool in @edits,
       do: :allow

  defp mode_default(_call, _mode), do: :ask
end
