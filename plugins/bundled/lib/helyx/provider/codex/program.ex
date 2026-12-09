defmodule Helyx.Provider.Codex.Program do
  @moduledoc false

  import Helyx.Provider.Codex.Wire, only: [rpc: 3]

  alias Helyx.HarnessIO
  alias Helyx.Provider.Codex.State

  @sandboxes ~w(read-only workspace-write danger-full-access)
  @approval_policies ~w(untrusted on-request never)
  @args ~w(app-server)

  # `approvalsReviewer: "user"` routes approvals to Helyx rather than user-configured reviewers.
  def options(opts) do
    with {:ok, options} <- HarnessIO.options(opts),
         {:ok, sandbox} <- pick(opts, :codex_sandbox, "danger-full-access", @sandboxes),
         {:ok, policy} <- pick(opts, :codex_approval_policy, "never", @approval_policies) do
      trust = %{sandbox: sandbox, approvalPolicy: policy, approvalsReviewer: "user"}
      {:ok, [trust: trust] ++ options}
    end
  end

  defp pick(opts, key, default, values) do
    value = Keyword.get(opts, key, default)
    if value in values, do: {:ok, value}, else: {:error, {:invalid_option, key}}
  end

  def resumable(stored), do: HarnessIO.resumable(stored, @args)

  def stored_id(thread), do: HarnessIO.session_id(thread, @args)

  def resume_events(%State{persist?: false}, _cut), do: []
  def resume_events(state, cut), do: [{:resume_id, stored_id(state.thread), cut}]

  def launch(state) do
    state = HarnessIO.launch(state.exe, @args, state.cwd, state)

    if state.stream.port,
      do: rpc(state, "initialize", %{clientInfo: %{name: "helyx", version: "0"}}),
      else: state
  end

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
