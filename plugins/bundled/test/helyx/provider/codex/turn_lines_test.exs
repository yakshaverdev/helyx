defmodule Helyx.Provider.Codex.TurnLinesTest do
  # Turn lines and turn/start answers with a wrong shape or at a wrong time.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.HarnessDriver

  alias Helyx.{HarnessIO, ProviderError}
  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  defp setup_turn(bin, n, :in_turn, lines), do: fresh(bin, n, tid(), lines)

  defp setup_turn(bin, n, mode, lines) do
    method = if mode == :interrupt, do: "turn/interrupt", else: "turn/start"
    fresh(bin, n, tid(), [])
    on(bin, n, method, lines)
  end

  defp with_codex(work, fun) do
    {:ok, state} = connect(work)

    try do
      fun.(state)
    after
      HarnessIO.finish(state)
    end
  end

  defp pump_stop(work, mode \\ :in_turn) do
    with_codex(work, fn state ->
      {turn, actions, state} = turn_on(state)
      {ref, state} = if mode == :interrupt, do: interrupt(state), else: {turn, state}
      {actions, _state} = pump(Codex, state, actions, fn _ -> false end)
      {ref, actions}
    end)
  end

  defp interrupt(state) do
    {from, [], state} = ask(state, {:interrupt, "t1"})
    {from, state}
  end

  test "malformed turn and interrupt frames stop the provider without replying",
       %{bin: bin, work: work} do
    item = %{turnId: "turn1", item: %{type: "agentMessage", id: "msg_1", text: ""}}

    bad_item =
      j(%{
        id: nil,
        method: "item/started",
        params: %{threadId: tid(), item: command("exec-1", %{status: "inProgress"})}
      })

    cases = [
      {"error and result", :raw,
       [j(%{id: "@", error: %{message: "boom"}, result: %{turn: %{id: "turn1"}}})], "turn/start"},
      {"non-string turn/start id", :raw, [j(%{id: "@", result: %{turn: %{id: 7}}})],
       "turn/start"},
      {"nil turn/started id", :raw, [note(tid(), "turn/started", %{turn: %{id: nil}})],
       "turn/started"},
      {"item fields on turn/started", :in_turn, [note(tid(), "turn/started", item)],
       "turn/started"},
      {"item fields on turn/completed", :in_turn,
       [note(tid(), "turn/completed", Map.put(item, :turn, %{id: "turn1", items: []}))],
       "turn/completed"},
      {"non-object interrupt error", :interrupt, [j(%{id: "@", error: "boom"})],
       "turn/interrupt"},
      {"item/started with request id", :interrupt,
       [bad_item, j(%{id: "@", result: %{}}), turn_end(tid(), "interrupted")], "item/started"}
    ]

    for {{label, mode, lines, method}, n} <- Enum.with_index(cases, 1) do
      setup_turn(bin, n, mode, lines)
      {ref, actions} = pump_stop(work, mode)
      assert List.last(actions) == {:stop, {:malformed, method}}, label
      if mode != :in_turn, do: refute(Enum.any?(actions, &match?({:reply, ^ref, _}, &1)), label)
    end
  end

  test "an answer with an id that is not due is dropped: the thread stays, and the turn ends",
       %{bin: bin, work: work} do
    # `initialize` is id 1 and `thread/start` id 2, both answered; 99 was
    # never sent.
    late = [
      j(%{id: 2, result: %{thread: thread("other")}}),
      j(%{id: 1, result: %{}}),
      j(%{id: 99, error: %{code: -1, message: "boom"}}),
      turn_end("other", "completed")
    ]

    fresh(bin, 1, tid(), late ++ reply(tid(), "Hi."))

    with_codex(work, fn state ->
      {turn, _, state} = turn_on(state)
      {actions, state} = pump(Codex, state, [], &turn_ended?/1)
      assert {:reply, turn, :ok} in actions
      assert {:event, "t1", {:done, _}} = List.last(actions)
      assert state.thread == tid()
      assert state.due == %{}
    end)
  end

  test "unexpected turn/started or premature turn/completed stops the provider",
       %{bin: bin, work: work} do
    setup_turn(bin, 1, :raw, [turn_end(tid(), "completed")])

    assert {_turn, [{:event, "t1", {:resume_id, _, 0}}, {:stop, :turn_not_asked}]} =
             pump_stop(work)

    other = note(tid(), "turn/started", %{turn: %{id: "turn9", status: "inProgress"}})
    lines_file(bin, "other", [other])
    fresh(bin, 2, tid(), reply(tid(), "ok"), ~s{sleep 0.2; cat "$d/other"\n})

    with_codex(work, fn state ->
      {_turn, _, state} = turn_on(state)
      {actions, state} = pump(Codex, state, [], &turn_ended?/1)
      assert {:event, "t1", {:done, _}} = List.last(actions)
      assert {[{:stop, :turn_not_asked}], _state} = pump(Codex, state, [], fn _ -> false end)
    end)
  end

  # With no `message` the text is Helyx's; an empty one is no text.
  test "error answers to turn/start reply with the expected error shape",
       %{bin: bin, work: work} do
    cases = [
      {"with message", %{code: -1, message: "busy"},
       %ProviderError{provider: "codex", kind: "turn/start", text: "busy"}},
      {"without message", %{code: -1},
       %ProviderError{provider: "codex", kind: "turn/start", text: "unexpected response"}},
      {"empty message", %{code: -1, message: ""}, {:codex, "turn/start", ""}}
    ]

    for {{label, error, reason}, n} <- Enum.with_index(cases, 1) do
      setup_turn(bin, n, :raw, [j(%{id: "@", error: error})])

      {turn, actions} =
        with_codex(work, fn state ->
          {turn, _, state} = turn_on(state)
          {actions, _state} = pump(Codex, state, [], replied?(turn))
          {turn, actions}
        end)

      assert Enum.filter(actions, &match?({:reply, ^turn, _}, &1)) ==
               [{:reply, turn, {:error, reason}}],
             label
    end
  end

  @tag :slow
  test "a turn or item line with no string threadId stops the provider process",
       %{bin: bin, work: work} do
    params = %{turn: %{id: "turn1", status: "completed"}, turnId: "turn1", item: search()}

    lines =
      for method <- ~w(turn/completed item/started item/completed turn/started),
          params <- [params, Map.put(params, :threadId, 7), nil],
          do: {method, j(%{method: method, params: params})}

    for {{method, line}, n} <- Enum.with_index(lines, 1) do
      fresh(bin, n, tid(), [line])
      {_turn, actions} = pump_stop(work)
      assert List.last(actions) == {:stop, {:malformed, method}}, "#{method} ##{n}"
    end
  end
end
