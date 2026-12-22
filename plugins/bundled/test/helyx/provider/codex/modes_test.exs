defmodule Helyx.Provider.Codex.ModesTest do
  # The permission and interaction modes (docs/features/harness-modes.md).
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  defp trust(mode, opts \\ []) do
    {:ok, options} = Codex.Program.options([permission_mode: mode] ++ opts, [])
    options[:trust]
  end

  defp run_turn(work, opts) do
    {:ok, state} = connect(work, opts)
    {_from, actions, state} = turn_on(state)
    {_actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    close(state)
  end

  test "each permission mode has its approval policy, sandbox, and reviewer" do
    modes = [
      {:supervised, "untrusted", "read-only", "user"},
      {:auto_accept_edits, "on-request", "workspace-write", "user"},
      {:auto, "on-request", "workspace-write", "auto_review"},
      {:full_access, "never", "danger-full-access", "user"}
    ]

    for {mode, policy, sandbox, reviewer} <- modes do
      expected = %{approvalPolicy: policy, sandbox: sandbox, approvalsReviewer: reviewer}
      assert trust(mode) == expected, inspect(mode)
    end

    assert trust(:supervised, codex_sandbox: "danger-full-access").sandbox == "danger-full-access"
  end

  test "resume sends mode trust and turns send effort and plan collaboration settings",
       %{bin: bin, work: work} do
    initialize(bin, 1)
    on(bin, 1, "thread/resume", [j(%{id: "@", result: %{thread: thread(tid())}})])
    on(bin, 1, "turn/start", turn(tid(), reply(tid(), "back")))
    run_turn(work, resume_id: stored(tid()), permission_mode: :auto)

    assert %{
             "sandbox" => "workspace-write",
             "approvalPolicy" => "on-request",
             "approvalsReviewer" => "auto_review"
           } = request(bin, 1, "thread/resume")["params"]

    refute Map.has_key?(request(bin, 1, "turn/start")["params"], "collaborationMode")
    refute Map.has_key?(request(bin, 1, "initialize")["params"], "capabilities")

    exp = %{"capabilities" => %{"experimentalApi" => true}}
    plan = &%{"collaborationMode" => %{"mode" => "plan", "settings" => &1}}

    cases = [
      {"no effort", [], %{}, %{}},
      {"effort", [effort: "high"], %{}, %{"effort" => "high"}},
      {"plan without effort", [interaction_mode: :plan], exp, plan.(%{"model" => "m"})},
      {"plan with effort", [interaction_mode: :plan, effort: "low"], exp,
       plan.(%{"model" => "m", "reasoning_effort" => "low"})}
    ]

    for {{label, opts, caps, turn_opts}, n} <- Enum.with_index(cases, 2) do
      fresh(bin, n, tid(), reply(tid(), "ok"))
      run_turn(work, opts)
      init_caps = Map.take(request(bin, n, "initialize")["params"], ["capabilities"])
      actual = Map.take(request(bin, n, "turn/start")["params"], ~w(effort collaborationMode))
      assert init_caps == caps, label
      assert actual == turn_opts, label
    end
  end

  test "an open approval is cancelled before the interrupt; a later answer writes nothing",
       %{bin: bin, work: work} do
    approval =
      j(%{
        id: 7,
        method: "item/commandExecution/requestApproval",
        params: %{threadId: tid(), turnId: "turn1", itemId: "call_1"}
      })

    fresh(bin, 1, tid(), [started(tid(), command("call_1", %{status: "inProgress"})), approval])
    {:ok, state} = connect(work, permission_mode: :supervised)
    {_from, actions, state} = turn_on(state)
    approval? = &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
    {_actions, state} = pump(Codex, state, actions, approval?)

    {_from, _actions, state} = ask(state, {:interrupt, "t1"})
    {from, [{:reply, from, :ok}], state} = ask(state, {:approval, "t1", "7", :allow})
    close(state)

    replies = for %{"id" => id} = l <- stdin(bin, 1), not is_map_key(l, "method"), do: {id, l}
    assert [{7, %{"result" => %{"decision" => "cancel"}}}] = replies
  end
end
