defmodule Helyx.Provider.Codex.SandboxTest do
  # The options `codex_sandbox` and `codex_approval_policy`
  # (docs/features/long-lived-harness.md, "Sandbox and approvals").
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  defp run_turn(work, opts) do
    {:ok, state} = connect(work, opts)
    {_from, actions, state} = turn_on(state)
    {_actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    close(state)
  end

  defp trust(req), do: Map.take(req["params"], ~w(sandbox approvalPolicy approvalsReviewer))

  test "thread start and resume send default or configured trust options",
       %{bin: bin, work: work} do
    want = &%{"sandbox" => &1, "approvalPolicy" => &2, "approvalsReviewer" => "user"}

    start_cases = [
      {"defaults", [], "danger-full-access", "never"},
      {"custom start", [codex_sandbox: "read-only", codex_approval_policy: "on-request"],
       "read-only", "on-request"}
    ]

    for {{label, opts, sandbox, policy}, n} <- Enum.with_index(start_cases, 1) do
      fresh(bin, n, tid(), reply(tid(), "one"))
      run_turn(work, opts)
      assert trust(request(bin, n, "thread/start")) == want.(sandbox, policy), label
    end

    initialize(bin, 3)
    on(bin, 3, "thread/resume", [j(%{id: "@", result: %{thread: thread(tid())}})])
    on(bin, 3, "turn/start", turn(tid(), reply(tid(), "back")))

    run_turn(work,
      resume_id: stored(tid()),
      codex_sandbox: "read-only",
      codex_approval_policy: "untrusted"
    )

    assert trust(request(bin, 3, "thread/resume")) == want.("read-only", "untrusted")
  end

  test "schema strings are accepted, other values fail init, and Claude Code ignores both",
       %{work: work} do
    for sandbox <- ~w(read-only workspace-write danger-full-access),
        policy <- ~w(untrusted on-request never) do
      opts = [codex_sandbox: sandbox, codex_approval_policy: policy]
      assert {:ok, options} = Codex.Program.options(opts, [])
      expected = %{sandbox: sandbox, approvalPolicy: policy, approvalsReviewer: "user"}
      assert options[:trust] == expected, inspect({sandbox, policy})
    end

    granular = %{"granular" => %{"mcp_elicitations" => false, "rules" => false}}

    for bad <- [nil, :read_only, "READ-ONLY", "read-only ", "", granular],
        key <- [:codex_sandbox, :codex_approval_policy] do
      assert connect(work, [{key, bad}]) == {:error, {:invalid_option, key}}, inspect({key, bad})
    end

    claude_opts = [cwd: work, codex_sandbox: "bogus", codex_approval_policy: :bogus]
    assert {:ok, _state} = Helyx.Provider.ClaudeCode.init("haiku", [], claude_opts)
  end
end
