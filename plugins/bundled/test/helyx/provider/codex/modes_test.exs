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

  test "each permission mode has its approval policy, sandbox, and reviewer" do
    assert trust(:supervised) ==
             %{approvalPolicy: "untrusted", sandbox: "read-only", approvalsReviewer: "user"}

    assert trust(:auto_accept_edits) ==
             %{
               approvalPolicy: "on-request",
               sandbox: "workspace-write",
               approvalsReviewer: "user"
             }

    assert trust(:auto) == %{
             approvalPolicy: "on-request",
             sandbox: "workspace-write",
             approvalsReviewer: "auto_review"
           }

    assert trust(:full_access) ==
             %{approvalPolicy: "never", sandbox: "danger-full-access", approvalsReviewer: "user"}

    assert trust(:supervised, codex_sandbox: "danger-full-access").sandbox == "danger-full-access"
  end

  test "a resume sends the trust of the mode", %{bin: bin, work: work} do
    initialize(bin, 1)
    on(bin, 1, "thread/resume", [j(%{id: "@", result: %{thread: thread(tid())}})])
    on(bin, 1, "turn/start", turn(tid(), reply(tid(), "back")))

    {:ok, state} = connect(work, resume_id: stored(tid()), permission_mode: :auto)
    {_from, actions, state} = turn_on(state)
    {_actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    close(state)

    assert %{
             "sandbox" => "workspace-write",
             "approvalPolicy" => "on-request",
             "approvalsReviewer" => "auto_review"
           } = request(bin, 1, "thread/resume")["params"]

    refute Map.has_key?(request(bin, 1, "turn/start")["params"], "collaborationMode")
    refute Map.has_key?(request(bin, 1, "initialize")["params"], "capabilities")
  end

  test "plan mode asks for the experimental API and sends the plan mode on each turn",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), reply(tid(), "a plan"))

    {:ok, state} = connect(work, interaction_mode: :plan)
    {_from, actions, state} = turn_on(state)
    {_actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    close(state)

    assert %{"capabilities" => %{"experimentalApi" => true}} =
             request(bin, 1, "initialize")["params"]

    assert %{"mode" => "plan", "settings" => %{"model" => "m"}} =
             request(bin, 1, "turn/start")["params"]["collaborationMode"]
  end

  test "the session's effort is the effort of each turn; without one no effort is sent",
       %{bin: bin, work: work} do
    for {n, opts} <- [{1, [effort: "high"]}, {2, []}] do
      fresh(bin, n, tid(), reply(tid(), "ok"))
      {:ok, state} = connect(work, opts)
      {_from, actions, state} = turn_on(state)
      {_actions, state} = pump(Codex, state, actions, &turn_ended?/1)
      close(state)
    end

    assert request(bin, 1, "turn/start")["params"]["effort"] == "high"
    refute Map.has_key?(request(bin, 2, "turn/start")["params"], "effort")
  end

  test "plan mode carries the effort in its settings", %{bin: bin, work: work} do
    fresh(bin, 1, tid(), reply(tid(), "a plan"))

    {:ok, state} = connect(work, interaction_mode: :plan, effort: "low")
    {_from, actions, state} = turn_on(state)
    {_actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    close(state)

    assert %{"mode" => "plan", "settings" => %{"model" => "m", "reasoning_effort" => "low"}} =
             request(bin, 1, "turn/start")["params"]["collaborationMode"]
  end

  test "an open approval is cancelled before the interrupt; a later answer writes nothing",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), [
      started(tid(), command("call_1", %{status: "inProgress"})),
      j(%{
        id: 7,
        method: "item/commandExecution/requestApproval",
        params: %{threadId: tid(), turnId: "turn1", itemId: "call_1"}
      })
    ])

    {:ok, state} = connect(work, permission_mode: :supervised)
    {_from, actions, state} = turn_on(state)

    {_actions, state} =
      pump(
        Codex,
        state,
        actions,
        &Enum.any?(&1, fn a -> match?({:event, _, {:approval, _, _}}, a) end)
      )

    {_from, _actions, state} = ask(state, {:interrupt, "t1"})
    {from, [{:reply, from, :ok}], state} = ask(state, {:approval, "t1", "7", :allow})
    close(state)

    assert [{7, %{"result" => %{"decision" => "cancel"}}}] =
             for(
               %{"id" => id} = line <- stdin(bin, 1),
               not is_map_key(line, "method"),
               do: {id, line}
             )
  end
end
