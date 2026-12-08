defmodule Helyx.Provider.Codex.Program do
  @moduledoc false

  import Helyx.Provider.Codex.Wire, only: [rpc: 3]

  alias Helyx.HarnessIO
  alias Helyx.Provider.Codex.State

  # The string values of `SandboxMode` and `AskForApproval` in the schema
  # of codex 0.163.0 (research note, "Sandbox and approval values").
  @sandboxes ~w(read-only workspace-write danger-full-access)
  @approval_policies ~w(untrusted on-request never)

  # Codex runs its own native tools, settings, and prompt (ADR 0016).
  # The stored id holds the digest of these args.
  @args ~w(app-server)

  # The options of `init/3`: those of `HarnessIO.options/1`, and the trust
  # of the thread from `codex_sandbox` and `codex_approval_policy`. The
  # reviewer `user` sends each approval request to Helyx, not to one that
  # the user's config names (docs/features/long-lived-harness.md, "Sandbox
  # and approvals").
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

  # The resume id of a fresh thread; none for an ephemeral thread, which
  # has nothing to resume (docs/features/harness-no-state.md).
  def resume_events(%State{persist?: false}, _cut), do: []
  def resume_events(state, cut), do: [{:resume_id, stored_id(state.thread), cut}]

  # The program, with its `initialize` sent.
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

  # A thread with no stored state is ephemeral. It is never resumed, so
  # `thread/resume` never gets the option.
  defp params(state) do
    params = Map.merge(state.trust, %{model: state.model, cwd: state.cwd})
    if state.persist?, do: params, else: Map.put(params, :ephemeral, true)
  end
end
