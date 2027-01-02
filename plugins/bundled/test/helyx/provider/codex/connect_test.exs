defmodule Helyx.Provider.Codex.ConnectTest do
  # The handshake that connects to the program, the open of the thread at
  # the first request, and the close.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake
  import Helyx.Test.HarnessDriver

  alias Helyx.{HarnessIO, Message, ProviderError}
  alias Helyx.Provider.Codex

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  defp open_failure(_bin, _n, "initialize", work), do: connect(work)

  defp open_failure(bin, n, method, work) do
    initialize(bin, n)
    opts = if method == "thread/resume", do: [resume_id: stored(tid())], else: []
    {:ok, state} = connect(work, opts)

    try do
      {_from, actions, state} = turn_on(state)
      {actions, _} = pump(Codex, state, actions, &match?({:stop, _}, List.last(&1)))
      List.last(actions)
    after
      HarnessIO.stop(state)
    end
  end

  test "handshake opens thread on first turn, idle_close exits :ok, and resume drops non-due ids",
       %{bin: bin, work: work} do
    # 1. Fresh connect ends at initialize; first turn opens thread; idle_close exits :ok.
    fresh(bin, 1, tid(), reply(tid(), "Hi."))
    {:ok, state} = connect(work)
    assert state.thread == nil

    context = %Helyx.Context{system: ["Be brief."], messages: [Message.user("go")]}
    {turn, actions, state} = ask(state, {:turn, "t1", context})
    {actions, state} = pump(Codex, state, actions, &turn_ended?/1)
    assert {:reply, turn, :ok} in actions

    {from, [], state} = ask(state, :idle_close)
    assert {[{:reply, ^from, :ok}], _} = pump(Codex, state, [], replied?(from))

    assert ["initialize", "initialized", "thread/start" | _] =
             Enum.map(stdin(bin, 1), & &1["method"])

    assert File.read!(Path.join(bin, "args.1")) == "app-server\n"
    params = request(bin, 1, "thread/start")["params"]
    assert Map.take(params, ~w(baseInstructions dynamicTools)) == %{}

    # 2. The resume is id 2: a `thread/start` answer that was never asked for
    # does not switch the thread.
    initialize(bin, 2)
    extra = [j(%{id: 3, result: %{thread: thread(fresh_tid())}}), j(%{id: 1, result: %{}})]
    on(bin, 2, "thread/resume", extra ++ [j(%{id: "@", result: %{thread: thread(tid())}})])

    assert {:ok, state} = connect(work, resume_id: stored(tid()))
    {_, _, state} = turn_on(state)
    state = settle(Codex, state, &(&1.thread != nil))
    assert {state.thread, state.fresh?} == {tid(), false}
    close(state)
    assert request(bin, 2, "thread/start") == nil
  end

  test "RPC errors and early exits fail the connect or the first turn", %{bin: bin, work: work} do
    rpc_err = fn msg -> [j(%{id: "@", error: %{code: -1, message: msg}})] end
    err = fn kind, text -> %ProviderError{provider: "codex", kind: kind, text: text} end

    cases = [
      {"initialize", rpc_err.("no"), "", {:error, err.("initialize", "no")}},
      {"thread/start", rpc_err.("bad model"), "", {:stop, err.("thread/start", "bad model")}},
      {"initialize", [], "exit 3\n", {:error, {:codex_exit, 3}}},
      {"thread/start", [], "exit 3\n", {:stop, {:codex_exit, 3}}}
    ]

    for {{method, lines, tail, expected}, n} <- Enum.with_index(cases, 1) do
      on(bin, n, method, lines, tail)
      assert open_failure(bin, n, method, work) == expected, "#{method} ##{n}"
    end
  end

  @tag :slow
  test "a handshake answer with the wrong shape fails the connect or the first turn",
       %{bin: bin, work: work} do
    thread = %{thread: thread(tid())}
    lost = "no rollout found for thread id "
    lost_err = %{code: -32_600, message: lost <> tid()}

    cases = [
      {"thread/resume", %{error: lost_err, result: thread}},
      {"thread/resume", %{error: %{code: -1, message: "boom"}}},
      {"thread/resume", %{error: %{lost_err | message: "no rollout found"}}},
      {"thread/resume", %{error: %{lost_err | code: -1}}},
      {"thread/resume", %{error: %{lost_err | message: lost <> fresh_tid()}}},
      {"thread/resume", %{result: %{thread: thread(fresh_tid())}}},
      {"thread/resume", %{result: %{}}},
      {"thread/start", %{error: %{message: "x"}, result: thread}},
      {"thread/start", %{result: %{thread: %{id: 7}}}},
      {"initialize", %{result: "ok"}}
    ]

    for {{method, answer}, n} <- Enum.with_index(cases, 1) do
      on(bin, n, method, [j(Map.put(answer, :id, "@"))])
      tag = if method == "initialize", do: :error, else: :stop
      assert open_failure(bin, n, method, work) == {tag, {:malformed, method}}, "#{method} ##{n}"
    end
  end
end
