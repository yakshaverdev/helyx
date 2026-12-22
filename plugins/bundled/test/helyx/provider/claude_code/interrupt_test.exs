defmodule Helyx.Provider.ClaudeCode.InterruptTest do
  # The interrupt request of a turn, and its answers.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.HarnessDriver

  alias Helyx.Provider.ClaudeCode
  alias Helyx.Provider.ClaudeCode.Turn
  alias Helyx.ProviderError

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  test "answers :ok across response/result orders, cancellation, and ended turns",
       %{bin: bin, work: work} do
    orders = [
      {"control response then result", [interrupted(), aborted()], :error},
      {"result then control response", [result("done"), interrupted()], :done}
    ]

    for {{label, ctl, forbidden}, n} <- Enum.with_index(orders, 1) do
      assert {:ok, actions} = interrupt_closed(run_ctl(bin, work, n, ctl))
      refute Enum.any?(actions, &match?({:event, _, {^forbidden, _}}, &1)), label
    end

    # Cancelled queued turn: capabilities are known before start, as in a later turn.
    turn(bin, 3, 1, [lifecycle("queued"), init()])
    script(bin, "ctl.3", [interrupted([], ["@U@"])])
    assert {:ok, _actions} = interrupt_closed(running(work, & &1.init?))
    assert [%{"type" => "user"}, %{"type" => "control_request"}] = stdin(bin, 3)

    # Already-ended turn answers :ok immediately and writes nothing.
    turn(bin, 4, 1, reply("ok"))
    state = running(work, &match?(%Turn{phase: :idle}, &1.turn))
    assert {from, [{:reply, from, :ok}], state} = request(state, {:interrupt, "t1"})
    closed(state)
    assert [%{"type" => "user"}] = stdin(bin, 4)
  end

  test "defers writing across late init, replay, and pre-write completion",
       %{bin: bin, work: work} do
    # Waits for the init line after the start of the turn.
    turn(bin, 1, 1, [lifecycle("started")], "(sleep 0.3; out out.late.1) &\n")
    File.write!(Path.join(bin, "out.late.1"), init() <> "\n")
    script(bin, "ctl.1", [interrupted(), aborted()])
    state = running(work, &match?(%Turn{phase: :started}, &1.turn))
    refute state.init?
    assert {:ok, _actions} = interrupt_closed(state)

    # After a replay, waits for the start of the turn's line; a failed replay result precedes it.
    go = gate_turn(bin, 2, [init()], [replay_failed(), lifecycle("started"), init()])
    script(bin, "ctl.2", [interrupted(), aborted()])
    ctx = %Helyx.Context{messages: replay_history()}
    {_from, _actions, state} = request(harness(work), {:turn, "t1", ctx})
    state = settle(ClaudeCode, state, & &1.init?)
    assert {from, [], state} = request(state, {:interrupt, "t1"})
    assert {:pending, _from, _seen} = state.turn.interrupt
    assert :ok = release_interrupt(go, from, state)
    assert %{"type" => "control_request"} = List.last(stdin(bin, 2))

    # Turn ends before the interrupt is written: answers :ok and writes nothing.
    go = gate_turn(bin, 3, [lifecycle("started")], [result("done")])
    state = running(work, &match?(%Turn{phase: :started}, &1.turn))
    assert {from, [], state} = request(state, {:interrupt, "t1"})
    assert :ok = release_interrupt(go, from, state)
    assert [%{"type" => "user"}] = stdin(bin, 3)
  end

  test "handles invalid still_queued, non-list cancelled, and error control responses",
       %{bin: bin, work: work} do
    # Only an exact `[]` confirms that no queued work remains.
    assert {{:error, :still_queued}, _} =
             interrupt_closed(run_ctl(bin, work, 1, [interrupted(["q1"])]))

    c = %{cancelled: []}
    bad = [c, Map.put(c, :still_queued, nil), Map.put(c, :still_queued, "none"), nil]

    for {body, n} <- Enum.with_index(bad, 2) do
      ctl = [ctl_resp(%{subtype: "success", response: body}), aborted()]
      res = interrupt_closed(run_ctl(bin, work, n, ctl))
      assert match?({{:error, :still_queued}, _}, res), inspect(body)
    end

    # A `cancelled` that is not a list is a contract break: the callback
    # raises, so the provider process stops.
    for {cancelled, n} <- Enum.with_index([nil, "@U@", %{"@U@" => true}, 1], 6) do
      state = run_ctl(bin, work, n, [interrupted([], cancelled), aborted()])
      assert_raise ArgumentError, fn -> interrupt_closed(state) end
    end

    # Error control responses cap UTF-8 error text at 2,000 bytes or fall back to empty term.
    long = String.duplicate("é", 1_500)
    state = run_ctl(bin, work, 10, [ctl_resp(%{subtype: "error", error: long})])

    assert {{:error, %ProviderError{kind: :interrupt, text: text}}, _actions} =
             interrupt_closed(state)

    assert byte_size(text) == 2_000 and String.valid?(text)
    state = run_ctl(bin, work, 11, [ctl_resp(%{subtype: "error"})])
    assert {{:error, {:interrupt, ""}}, _actions} = interrupt_closed(state)
  end

  defp interrupt_closed(state) do
    {from, [], state} = request(state, {:interrupt, "t1"})

    try do
      {actions, state} = pump(ClaudeCode, state, [], replied?(from))
      {:reply, ^from, answer} = List.last(actions)
      closed(state)
      {answer, actions}
    rescue
      e ->
        closed(state)
        reraise e, __STACKTRACE__
    end
  end

  defp started?(state), do: match?(%Turn{phase: :started}, state.turn) and state.init?

  defp run_ctl(bin, work, n, ctl) do
    turn(bin, n, 1, begin())
    script(bin, "ctl.#{n}", ctl)
    running(work, &started?/1)
  end

  defp ctl_resp(fields),
    do: j(%{type: "control_response", response: Map.put(fields, :request_id, "@R@")})

  defp gate_turn(bin, n, head, rest) do
    go = Path.join(bin, "go.#{n}")
    File.write!(Path.join(bin, "out.rest.#{n}"), Enum.map(rest, &[&1, "\n"]))
    turn(bin, n, 1, head, ~s(while [ ! -e "#{go}" ]; do sleep 0.05; done; out out.rest.#{n}\n))
    go
  end

  defp release_interrupt(go, from, state) do
    File.write!(go, "")
    {actions, state} = pump(ClaudeCode, state, [], replied?(from))
    closed(state)
    assert {:reply, ^from, reply} = List.last(actions)
    reply
  end
end
