defmodule Helyx.Provider.Codex.Program do
  @moduledoc false

  import Helyx.Provider.Codex.Wire, only: [rpc: 3]

  alias Helyx.HarnessIO
  alias Helyx.Provider.Codex.State

  @sandboxes ~w(read-only workspace-write danger-full-access)
  @sandbox_rank %{"read-only" => 0, "workspace-write" => 1, "danger-full-access" => 2}
  @approval_policies ~w(untrusted on-request never)
  @policy_rank %{"untrusted" => 0, "on-request" => 1, "never" => 2}
  @args ~w(app-server)

  # {approvalPolicy, sandbox, approvalsReviewer} of each permission mode (t3code `CR:515-587`).
  @modes %{
    supervised: {"untrusted", "read-only", "user"},
    auto_accept_edits: {"on-request", "workspace-write", "user"},
    auto: {"on-request", "workspace-write", "auto_review"},
    full_access: {"never", "danger-full-access", "user"}
  }

  # `approvalsReviewer: "user"` routes approvals to Helyx rather than user-configured reviewers;
  # `codex_sandbox` and `codex_approval_policy` can narrow the permission mode, never broaden it.
  def options(opts, tools) do
    {policy, sandbox, reviewer} =
      Map.fetch!(@modes, Keyword.get(opts, :permission_mode, :full_access))

    with {:ok, options} <- HarnessIO.options(opts),
         {:ok, sandbox} <- pick(opts, :codex_sandbox, sandbox, @sandboxes, @sandbox_rank),
         {:ok, policy} <-
           pick(opts, :codex_approval_policy, policy, @approval_policies, @policy_rank) do
      trust = %{sandbox: sandbox, approvalPolicy: policy, approvalsReviewer: reviewer}
      plan? = opts[:interaction_mode] == :plan
      {:ok, [trust: trust, plan?: plan?, effort: opts[:effort]] ++ mcp(opts, tools, options)}
    end
  end

  # The `/mcp` server of the Helyx tools, with its token in the environment of the program.
  defp mcp(opts, tools, options) do
    case Helyx.MCPServer.grant(opts[:core], tools) do
      {:ok, url, token} ->
        env = Helyx.MCPServer.token_env()
        key = "mcp_servers." <> Helyx.MCPServer.server()

        args = [
          "-c",
          "#{key}.url=#{JSON.encode!(url)}",
          "-c",
          "#{key}.bearer_token_env_var=#{env}"
        ]

        stream = options[:stream]

        [args: args, stream: %{stream | env: stream.env ++ [{env, token}]}] ++
          Keyword.delete(options, :stream)

      :none ->
        options
    end
  end

  defp pick(opts, key, default, values, ranks) do
    value = Keyword.get(opts, key, default)

    if value in values do
      strictest =
        if Map.fetch!(ranks, value) <= Map.fetch!(ranks, default), do: value, else: default

      {:ok, strictest}
    else
      {:error, {:invalid_option, key}}
    end
  end

  def resumable(stored), do: HarnessIO.resumable(stored, @args)

  def stored_id(thread), do: HarnessIO.session_id(thread, @args)

  def resume_events(%State{persist?: false}, _cut), do: []
  def resume_events(state, cut), do: [{:resume_id, stored_id(state.thread), cut}]

  # Plan mode is a `collaborationMode` of `turn/start`, an experimental field.
  def launch(state) do
    state = HarnessIO.launch(state.exe, @args ++ state.args, state.cwd, state)
    params = %{clientInfo: %{name: "helyx", version: "0"}}

    params =
      if state.plan?, do: Map.put(params, :capabilities, %{experimentalApi: true}), else: params

    if state.stream.port,
      do: rpc(state, "initialize", params),
      else: state
  end

  # The modes and effort of each `turn/start`. A `collaborationMode` takes precedence over
  # `effort`, so plan mode carries the effort in its settings.
  def turn_params(%State{plan?: true} = state) do
    settings = effort(%{model: state.model}, :reasoning_effort, state.effort)
    %{collaborationMode: %{mode: "plan", settings: settings}}
  end

  def turn_params(state), do: effort(%{}, :effort, state.effort)

  defp effort(params, _key, nil), do: params
  defp effort(params, key, effort), do: Map.put(params, key, effort)

  def open_thread(%State{resume: nil} = state),
    do: rpc(state, "thread/start", params(state))

  def open_thread(state),
    do:
      rpc(
        state,
        "thread/resume",
        Map.merge(params(state), %{threadId: state.resume, excludeTurns: true})
      )

  defp params(state) do
    params = Map.merge(state.trust, %{model: state.model, cwd: state.cwd})
    if state.persist?, do: params, else: Map.put(params, :ephemeral, true)
  end
end
