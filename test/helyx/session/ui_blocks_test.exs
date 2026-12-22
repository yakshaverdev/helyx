defmodule Helyx.Session.UIBlocksTest do
  # UI blocks in a session (docs/features/ui-blocks.md, ADR 0011): in tool
  # results, in `:ui_block` events from tool calls and providers, turn/key/id
  # caps, Task lifecycle windows, hooks, harness approvals, ask envelopes,
  # background runs, and session file persistence.
  use ExUnit.Case, async: true

  import Helyx.Test.Events

  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Test.{Connected, Hook}
  alias Helyx.Test.UIBlocks.{Asker, Background, Result, Show}

  @outside "the tool returned a value outside its contract"
  @load_ms 300
  @own %ToolCall{id: "p1", name: "fileChange", arguments: %{}}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = ctx do
    core = :"core_#{System.unique_integer([:positive])}"

    if ctx[:hooks] do
      start_supervised!({Helyx.Core, name: core, plugins: [Connected, Result, Show, Hook.A]})
      Process.register(self(), Connected.controller(core))
      Hook.proxy(core, self())
    else
      start_supervised!(
        {Helyx.Core,
         name: core, plugins: [Connected, Result, Show, Background, Asker], sessions_dir: dir}
      )

      Process.register(self(), Connected.controller(core))
    end

    %{core: core}
  end

  defp started(core, opts \\ []) do
    {answers, opts} = Keyword.pop(opts, :answers, false)
    {model, opts} = Keyword.pop(opts, :model, "conn/tools")
    {:ok, session} = Session.start(core, [model: model] ++ opts)
    {:ok, _, _} = Session.subscribe(session, answers: answers)
    turn(session)
  end

  defp turn(session) do
    :ok = Session.prompt(session, "go")
    assert_receive {:conn, :turn, proc, {:turn, turn_id, _context}}
    %{session: session, proc: proc, turn_id: turn_id}
  end

  defp events(proc, turn_id, events),
    do: send(proc, {:batch, Enum.map(events, &{:event, turn_id, &1})})

  defp request(%{proc: proc, turn_id: turn_id}, id, name, args) do
    events(proc, turn_id, [
      {:tool_call, %ToolCall{id: id, name: name, arguments: args}},
      {:message_end, :tool_use, nil},
      {:tool_request, id, name, args}
    ])
  end

  defp tool_result(%{proc: proc, turn_id: turn_id}, id) do
    assert_receive {:conn, :tool_result, ^proc, {:tool_result, ^turn_id, ^id, result}}
    result
  end

  defp echo_result(%{proc: proc, turn_id: turn_id} = turn, id) do
    result = tool_result(turn, id)
    events(proc, turn_id, [{:tool_result, id, result}])
    result
  end

  defp finish(%{proc: proc, turn_id: turn_id}) do
    send(proc, {:finish, turn_id})
    collect_until(:turn_end)
  end

  defp collect_n(type, n), do: Enum.flat_map(1..n//1, fn _ -> collect_until(type) end)

  # The test process is the controller, so a proxy holds the gate name (`Helyx.Test.Gate`).
  defp gate do
    test = self()
    gate = :"gate_#{System.unique_integer([:positive])}"

    spawn_link(fn ->
      Process.register(self(), gate)
      send(test, :registered)
      forward_waits(test)
    end)

    assert_receive :registered
    Atom.to_string(gate)
  end

  defp forward_waits(test) do
    receive do: ({:waiting, run} -> send(test, {:waiting, run}))
    forward_waits(test)
  end

  defp ui(call_id, key, block), do: %{call_id: call_id, key: key, block: block}

  # Provider events precede the pong, so the snapshot call arrives after them.
  defp sync(%{proc: proc, session: session}) do
    send(proc, {:ping, self()})
    assert_receive :pong
    snapshot(session)
  end

  describe "in a tool result" do
    test "blocks reach tool_execution_end and transcript (not provider), preserve errors/empty, and cut oversized blocks",
         %{core: core} do
      turn = started(core)

      request(turn, "c1", "result", %{"mode" => "n.2"})
      assert echo_result(turn, "c1") == {:ok, "r"}
      [%{message: m1}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m1.ui_blocks == [Result.block(1), Result.block(2)]
      assert m1.content == [%Helyx.Message.Text{text: "r"}]

      request(turn, "c2", "result", %{"mode" => "error"})
      assert echo_result(turn, "c2") == {:error, "e"}
      [%{message: m2}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert {m2.is_error, m2.ui_blocks} == {true, [Result.block(1)]}

      request(turn, "c3", "result", %{"mode" => "none"})
      assert echo_result(turn, "c3") == {:ok, "r"}
      [%{message: m3}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m3.ui_blocks == []

      request(turn, "c4", "result", %{"mode" => "huge"})
      echo_result(turn, "c4")
      [%{message: m4}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert [%{"kind" => "table", "text" => text, "cut" => true} = block] = m4.ui_blocks
      assert map_size(block) == 3
      assert byte_size(JSON.encode!(block)) <= Helyx.UIBlock.max_bytes()
      assert text =~ "x"

      finish(turn)
      transcript = :sys.get_state(Session.pid(turn.session)).transcript
      results = for %{role: :tool_result} = r <- transcript, do: {r.id, r.ui_blocks}
      assert results == Enum.map([m1, m2, m3, m4], &{&1.id, &1.ui_blocks})
    end

    @tag :capture_log
    test "enforces 8-block cap (9 rejected) and 100-digit integer limit (101 rejected)",
         %{core: core} do
      turn = started(core)

      request(turn, "c1", "result", %{"mode" => "n.8"})
      assert echo_result(turn, "c1") == {:ok, "r"}
      [%{message: m8}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m8.ui_blocks == Enum.map(1..8, &Result.block/1)

      request(turn, "c2", "result", %{"mode" => "n.9"})
      assert echo_result(turn, "c2") == {:error, @outside}
      [%{message: m9}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert {m9.is_error, Helyx.Message.text(m9), m9.ui_blocks} == {true, @outside, []}

      request(turn, "c3", "result", %{"mode" => "max"})
      assert echo_result(turn, "c3") == {:ok, "r"}
      [%{message: mmax}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert [%{"n" => n}] = mmax.ui_blocks
      assert n == 10 ** 100 - 1

      request(turn, "c4", "result", %{"mode" => "big"})
      assert echo_result(turn, "c4") == {:error, @outside}
      [%{message: mbig}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert {mbig.is_error, mbig.ui_blocks} == {true, []}

      finish(turn)
    end
  end

  describe "from a tool call, with Helyx.Tool.show/2" do
    test "replaces by key, holds snapshot alongside provider blocks, and rejects child/non-running callers",
         %{core: core} do
      turn = started(core)
      gate = gate()
      shows = [["a", "one"], ["b", "two"], ["a", "three"]]
      request(turn, "c1", "show", %{"shows" => shows, "gate" => gate})
      assert_receive {:waiting, run}

      evs = collect_n(:ui_block, 3)

      assert of_type(evs, :ui_block) == [
               ui("c1", "a", Show.block("one")),
               ui("c1", "b", Show.block("two")),
               ui("c1", "a", Show.block("three"))
             ]

      assert Enum.all?(evs, &(&1.turn_id == turn.turn_id))

      # A provider block for nil stays after the call's result.
      events(turn.proc, turn.turn_id, [{:ui_block, nil, "p", Show.block("p")}])
      collect_until(:ui_block)

      assert sync(turn).ui_blocks == [
               ui("c1", "a", Show.block("three")),
               ui("c1", "b", Show.block("two")),
               ui(nil, "p", Show.block("p"))
             ]

      send(run, :go)
      assert echo_result(turn, "c1") == {:ok, ":ok,:ok,:ok"}
      [%{message: m}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m.ui_blocks == []
      assert snapshot(turn.session).ui_blocks == [ui(nil, "p", Show.block("p"))]

      # Child process spawned by tool gets :not_running.
      request(turn, "c2", "show", %{"shows" => [], "child" => [["k", "v"]]})
      assert echo_result(turn, "c2") == {:ok, "{:error, :not_running}"}
      assert of_type(finish(turn), :ui_block) == []
      assert snapshot(turn.session).ui_blocks == []

      # Non-running call gets :not_running.
      Process.put(:helyx_call, %{core: core, session_id: turn.session.id, call_id: "c1"})
      assert Helyx.Tool.show("a", Show.block("x")) == {:error, :not_running}
    end

    test "enforces 8-key cap, 100-digit integer limit, byte cut, and key validation",
         %{core: core} do
      turn = started(core)
      keys = for i <- 1..8, do: ["k#{i}", "v#{i}"]
      request(turn, "c1", "show", %{"shows" => keys ++ [["k1", "again"], ["k9", "v9"]]})
      assert echo_result(turn, "c1") == {:error, "a call shows at most 8 UI blocks"}

      assert of_type(collect_until(:tool_execution_end), :ui_block) ==
               for([key, text] <- keys ++ [["k1", "again"]], do: ui("c1", key, Show.block(text)))

      request(turn, "c2", "show", %{"shows" => [["a", "max"]]})
      assert echo_result(turn, "c2") == {:ok, ":ok"}

      assert of_type(collect_until(:tool_execution_end), :ui_block) == [
               ui("c2", "a", Show.block("max"))
             ]

      request(turn, "c3", "show", %{"shows" => [["a", "big"]]})
      assert echo_result(turn, "c3") == {:error, "show/2 needs a UI block"}
      assert of_type(collect_until(:tool_execution_end), :ui_block) == []

      request(turn, "c4", "show", %{"shows" => [["a", "huge"]]})
      echo_result(turn, "c4")

      assert [%{block: %{"kind" => "table", "cut" => true} = block}] =
               of_type(collect_until(:tool_execution_end), :ui_block)

      assert map_size(block) == 3

      request(turn, "c5", "show", %{"shows" => [[String.duplicate("k", 65), "x"]]})
      assert {:error, "a UI block key is" <> _} = echo_result(turn, "c5")
      finish(turn)
    end

    # Rounds 2–3 of the #878 review: answered calls stop showing blocks.
    test "a call whose result already joined the transcript shows nothing more (in-flight or repeated request)",
         %{core: core} do
      t1 = started(core)
      gate = gate()
      args = %{"shows" => [["a", "one"]], "gate" => gate, "after" => [["b", "two"]]}
      request(t1, "c1", "show", args)
      assert_receive {:waiting, run}
      assert of_type(collect_until(:ui_block), :ui_block) == [ui("c1", "a", Show.block("one"))]

      events(t1.proc, t1.turn_id, [{:tool_result, "c1", {:ok, "early"}}])
      collect_until(:tool_execution_end)
      assert sync(t1).ui_blocks == []

      send(run, :go)
      assert echo_result(t1, "c1") == {:ok, ":ok,{:error, :not_running}"}
      assert sync(t1).ui_blocks == []
      assert of_type(finish(t1), :ui_block) == []

      # Request for an already-answered call (#369) gets no record and shows no block.
      t2 = started(core)
      request(t2, "c1", "result", %{"mode" => "n.1"})
      assert echo_result(t2, "c1") == {:ok, "r"}
      collect_until(:tool_execution_end)

      events(t2.proc, t2.turn_id, [
        {:tool_request, "c1", "show", %{"shows" => [["k", "again"]]}}
      ])

      res = tool_result(t2, "c1")
      assert res == {:ok, "{:error, :not_running}"}
      events(t2.proc, t2.turn_id, [{:tool_result, "c1", res}])
      assert sync(t2).ui_blocks == []
      assert of_type(finish(t2), :ui_block) == []
      assert snapshot(t2.session).ui_blocks == []
    end

    # Rounds 4–7 of the #878 review: early tool_request before tool_call streams.
    test "early request shows blocks before its call streams, keeps result blocks, and drops provider blocks",
         %{core: core} do
      t1 = started(core)
      g1 = gate()

      args1 = %{
        "shows" => [["a", "early"]],
        "gate" => g1,
        "after" => [["b", "late"]],
        "result" => "res"
      }

      events(t1.proc, t1.turn_id, [{:tool_request, "x1", "show", args1}])
      assert_receive {:waiting, run1}
      assert sync(t1).ui_blocks == [ui("x1", "a", Show.block("early"))]

      events(t1.proc, t1.turn_id, [
        {:tool_call, %ToolCall{id: "x1", name: "show", arguments: args1}},
        {:message_end, :tool_use, nil}
      ])

      sync(t1)
      send(run1, :go)
      assert echo_result(t1, "x1") == {:ok, ":ok,:ok"}
      evs1 = collect_until(:tool_execution_end)

      assert of_type(evs1, :ui_block) == [
               ui("x1", "a", Show.block("early")),
               ui("x1", "b", Show.block("late"))
             ]

      [%{message: m1}] = of_type(evs1, :tool_execution_end)
      assert m1.ui_blocks == [Show.block("res")]
      assert snapshot(t1.session).ui_blocks == []
      assert of_type(finish(t1), :ui_block) == []

      # Provider blocks for an early-requested Helyx call are dropped.
      t2 = started(core)
      g2 = gate()
      args2 = %{"shows" => [], "gate" => g2, "after" => [["k", "tool"]]}
      events(t2.proc, t2.turn_id, [{:tool_request, "x1", "show", args2}])
      assert_receive {:waiting, run2}

      events(t2.proc, t2.turn_id, [
        {:tool_call, %ToolCall{id: "x1", name: "show", arguments: args2}},
        {:ui_block, "x1", "k", Show.block("provider")},
        {:ui_block, "x1", "p", Show.block("provider")}
      ])

      assert sync(t2).ui_blocks == []
      send(run2, :go)
      assert echo_result(t2, "x1") == {:ok, ":ok"}

      assert of_type(collect_until(:tool_execution_end), :ui_block) == [
               ui("x1", "k", Show.block("tool"))
             ]

      assert of_type(finish(t2), :ui_block) == []
    end
  end

  describe "the caps of a turn" do
    defp seed_provider_blocks(turn, n, name, args) do
      calls =
        for i <- 1..9, do: {:tool_call, %ToolCall{id: "p#{i}", name: "read", arguments: %{}}}

      blocks =
        for i <- 1..9, k <- 1..8, do: {:ui_block, "p#{i}", "k#{k}", Show.block("p#{i}.#{k}")}

      c1 = {:tool_call, %ToolCall{id: "c1", name: name, arguments: args}}
      events(turn.proc, turn.turn_id, calls ++ [c1] ++ Enum.take(blocks, n))
      collect_n(:ui_block, n)
    end

    defp fill(turn, args, name \\ "show"), do: seed_provider_blocks(turn, 72, name, args)

    test "enforces 72-block turn cap on tool shows and provider blocks, allowing replacements and freed room",
         %{core: core} do
      # 73rd refused to tool and dropped from provider; replace passes; freed room fits.
      t1 = started(core)
      gate = gate()
      args = %{"shows" => [["a", "early"]], "gate" => gate, "after" => [["a", "late"]]}
      fill(t1, args)

      events(t1.proc, t1.turn_id, [
        {:ui_block, nil, "x", Show.block("dropped")},
        {:ui_block, "p9", "k8", Show.block("replaced")},
        {:message_end, :tool_use, nil},
        {:tool_request, "c1", "show", args}
      ])

      assert of_type(collect_until(:ui_block), :ui_block) == [
               ui("p9", "k8", Show.block("replaced"))
             ]

      assert_receive {:waiting, run}
      blocks = sync(t1).ui_blocks
      assert length(blocks) == Helyx.UIBlock.max_turn_blocks()
      assert List.last(blocks) == ui("p9", "k8", Show.block("replaced"))
      refute Enum.any?(blocks, &(&1.call_id in [nil, "c1"]))

      events(t1.proc, t1.turn_id, [{:tool_result, "p1", {:ok, "read"}}])
      collect_until(:tool_execution_end)
      send(run, :go)
      assert echo_result(t1, "c1") == {:ok, "{:error, :too_many_blocks},:ok"}

      assert of_type(collect_until(:tool_execution_end), :ui_block) == [
               ui("c1", "a", Show.block("late"))
             ]

      finish(t1)

      # Tool's block can be 72nd; 73rd is refused.
      t2 = started(core)
      args2 = %{"shows" => [["a", "72nd"], ["b", "73rd"]]}
      fill(t2, args2)
      events(t2.proc, t2.turn_id, [{:tool_result, "p9", {:ok, "read"}}])
      collect_until(:tool_execution_end)
      seven = for k <- 1..7, do: {:ui_block, nil, "n#{k}", Show.block("n#{k}")}
      events(t2.proc, t2.turn_id, seven ++ [{:tool_request, "c1", "show", args2}])

      assert tool_result(t2, "c1") == {:ok, ":ok,{:error, :too_many_blocks}"}
      b2 = snapshot(t2.session).ui_blocks
      assert length(b2) == Helyx.UIBlock.max_turn_blocks()
      assert ui("c1", "a", Show.block("72nd")) in b2
      finish(t2)
    end

    test "counts held and result blocks against the 72-block turn cap (64 fits 8, 65 and 72 keep 0)",
         %{core: core} do
      # 8 held waiting for echo + 64 provider fill 72: next provider block dropped.
      t1 = started(core)
      request(t1, "c1", "result", %{"mode" => "n.8"})
      tool_result(t1, "c1")

      calls =
        for i <- 1..8, do: {:tool_call, %ToolCall{id: "p#{i}", name: "read", arguments: %{}}}

      blocks = for i <- 1..8, k <- 1..8, do: {:ui_block, "p#{i}", "k#{k}", Show.block("b")}
      events(t1.proc, t1.turn_id, calls ++ blocks ++ [{:ui_block, nil, "x", Show.block("x")}])
      collect_n(:ui_block, 64)
      assert length(sync(t1).ui_blocks) == 64
      finish(t1)

      # 64 provider blocks + 8 result blocks -> 8 kept; 65 + 8 -> 0 kept; 72 + 2 -> 0 kept.
      for {n, mode, kept} <- [{64, "n.8", 8}, {65, "n.8", 0}, {72, "n.2", 0}] do
        t = started(core)
        seed_provider_blocks(t, n, "result", %{})

        events(t.proc, t.turn_id, [
          {:message_end, :tool_use, nil},
          {:tool_request, "c1", "result", %{"mode" => mode}}
        ])

        assert echo_result(t, "c1") == {:ok, "r"}
        [%{message: m}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
        assert length(m.ui_blocks) == kept, inspect({n, mode})
        finish(t)
      end
    end
  end

  describe "from the provider" do
    test "emits blocks for open provider calls and nil, clears on result, and drops unknown/Helyx/closed calls",
         %{core: core} do
      t1 = started(core)

      events(t1.proc, t1.turn_id, [
        {:tool_call, %ToolCall{id: "p1", name: "read", arguments: %{}}},
        {:ui_block, "p1", "a", Show.block("max")},
        {:ui_block, nil, "a", Show.block("one")}
      ])

      expected = [ui("p1", "a", Show.block("max")), ui(nil, "a", Show.block("one"))]
      assert of_type(collect_n(:ui_block, 2), :ui_block) == expected
      assert sync(t1).ui_blocks == expected

      events(t1.proc, t1.turn_id, [{:tool_result, "p1", {:ok, "read"}}])
      collect_until(:tool_execution_end)
      assert snapshot(t1.session).ui_blocks == [ui(nil, "a", Show.block("one"))]
      finish(t1)

      # Unknown call, active Helyx call, and answered Helyx call are all dropped.
      t2 = started(core)
      gate = gate()
      request(t2, "c1", "show", %{"shows" => [], "gate" => gate})
      assert_receive {:waiting, run}

      events(t2.proc, t2.turn_id, [
        {:ui_block, "zz", "a", Show.block("unknown")},
        {:ui_block, "c1", "a", Show.block("helyx")},
        {:ui_block, nil, "m", Show.block("marker")}
      ])

      assert of_type(collect_until(:ui_block), :ui_block) == [ui(nil, "m", Show.block("marker"))]

      send(run, :go)
      echo_result(t2, "c1")
      collect_until(:tool_execution_end)

      events(t2.proc, t2.turn_id, [
        {:ui_block, "c1", "a", Show.block("late")},
        {:ui_block, nil, "m2", Show.block("marker")}
      ])

      assert of_type(collect_until(:ui_block), :ui_block) == [ui(nil, "m2", Show.block("marker"))]
      assert [_m1, _m2] = sync(t2).ui_blocks
      finish(t2)
    end

    test "enforces 8-key cap per call and nil, 100-digit integer limit, and malformed block/key checks",
         %{core: core} do
      # 8 keys for nil + 8 for p1 + known-key replace pass; 9th key for p1 stops provider.
      t1 = started(core)
      call = {:tool_call, %ToolCall{id: "p1", name: "read", arguments: %{}}}
      for_id = fn id -> for i <- 1..8, do: {:ui_block, id, "k#{i}", Show.block("v#{i}")} end
      events(t1.proc, t1.turn_id, [call | for_id.(nil) ++ for_id.("p1")])
      assert length(of_type(collect_n(:ui_block, 16), :ui_block)) == 16

      events(t1.proc, t1.turn_id, [{:ui_block, nil, "k1", Show.block("again")}])
      assert of_type(collect_until(:ui_block), :ui_block) == [ui(nil, "k1", Show.block("again"))]

      ref = Process.monitor(t1.proc)
      events(t1.proc, t1.turn_id, [{:ui_block, "p1", "k9", Show.block("v9")}])
      evs1 = collect_until(:turn_end)
      assert of_type(evs1, :ui_block) == []
      assert List.last(evs1).data.error =~ "too_many_ui_block_keys"
      assert_receive {:DOWN, ^ref, :process, _, _}
      assert snapshot(t1.session).ui_blocks == []

      # 9th key for nil fails too.
      t2 = started(core)

      events(
        t2.proc,
        t2.turn_id,
        for(i <- 1..9, do: {:ui_block, nil, "k#{i}", Show.block("v#{i}")})
      )

      evs2 = collect_until(:turn_end)
      assert length(of_type(evs2, :ui_block)) == 8
      assert List.last(evs2).data.error =~ "too_many_ui_block_keys"

      # 100-digit integer passes; 101-digit fails turn and session recovers on next turn.
      t3 = started(core)
      events(t3.proc, t3.turn_id, [{:ui_block, nil, "a", Show.block("max")}])
      assert of_type(collect_until(:ui_block), :ui_block) == [ui(nil, "a", Show.block("max"))]

      events(t3.proc, t3.turn_id, [{:ui_block, nil, "b", Show.block("big")}])
      evs3 = collect_until(:turn_end)
      assert of_type(evs3, :ui_block) == []
      assert List.last(evs3).data.error =~ "{:bad_stream_event, {:ui_block, nil, \"b\""

      recovered = turn(t3.session)
      assert List.last(finish(recovered)).data.outcome == :done

      # Bad key or invalid block fails as malformed stream event.
      for {key, block} <- [{"", Show.block("x")}, {"a", %{"kind" => "A", "text" => ""}}] do
        t = started(core)
        events(t.proc, t.turn_id, [{:ui_block, nil, key, block}])
        assert List.last(collect_until(:turn_end)).data.error =~ "{:bad_stream_event, {:ui_block"
      end
    end
  end

  describe "Task lifecycle windows and Helyx call id ownership" do
    test "early transcript result ends open asks, refuses late asks, and discards late result blocks",
         %{core: core} do
      # Open ask ends when transcript result joins.
      t1 = started(core, answers: true)
      request(t1, "c1", "asker", %{"request" => %{"q" => "now"}})
      [%{ask_id: ask_id}] = of_type(collect_until(:ask), :ask)

      events(t1.proc, t1.turn_id, [{:tool_result, "c1", {:ok, "early"}}])
      evs1 = collect_until(:tool_execution_end)
      assert [:ask_end, :tool_execution_end] = Enum.take(for(e <- evs1, do: e.type), -2)
      assert of_type(evs1, :ask_end) == [%{ask_id: ask_id, outcome: :ended}]
      assert tool_result(t1, "c1") == {:ok, "{:error, :not_running}"}
      assert snapshot(t1.session).asks == []
      finish(t1)

      # Ask after result is refused.
      t2 = started(core, answers: true)
      g2 = gate()
      request(t2, "c1", "asker", %{"request" => %{"q" => "late"}, "gate" => g2})
      assert_receive {:waiting, run2}
      events(t2.proc, t2.turn_id, [{:tool_result, "c1", {:ok, "early"}}])
      collect_until(:tool_execution_end)
      send(run2, :go)
      assert tool_result(t2, "c1") == {:ok, "{:error, :not_running}"}
      assert of_type(finish(t2), :ask) == []

      # Late result from Task whose transcript answer already joined holds no blocks.
      t3 = started(core)
      g3 = gate()
      request(t3, "c1", "show", %{"shows" => [], "gate" => g3, "result" => "late"})
      assert_receive {:waiting, run3}
      events(t3.proc, t3.turn_id, [{:tool_result, "c1", {:ok, "early"}}])
      collect_until(:tool_execution_end)
      send(run3, :go)
      tool_result(t3, "c1")
      assert sync(t3).ui_blocks == []
      assert :sys.get_state(Session.pid(t3.session)).phase.turn.held_results == %{}
      finish(t3)
    end

    test "provider blocks are dropped for ended, queued, queue-rejected, request-first, and cross-turn Helyx calls; second run replaces held blocks",
         %{core: core} do
      # 1. Ended Task before result joins.
      t1 = started(core)
      request(t1, "c1", "result", %{"mode" => "none"})
      res1 = tool_result(t1, "c1")
      wait_until(fn -> :sys.get_state(Session.pid(t1.session)).phase.turn.askers == %{} end)
      events(t1.proc, t1.turn_id, [{:ui_block, "c1", "p", Show.block("provider")}])
      assert sync(t1).ui_blocks == []
      events(t1.proc, t1.turn_id, [{:tool_result, "c1", res1}])
      collect_until(:tool_execution_end)
      assert of_type(finish(t1), :ui_block) == []

      # 2. Request-first ended Task that showed a block, and one that did not.
      t2 = started(core)
      args2 = %{"shows" => [["a", "early"]]}
      events(t2.proc, t2.turn_id, [{:tool_request, "x1", "show", args2}])
      res2 = tool_result(t2, "x1")
      wait_until(fn -> :sys.get_state(Session.pid(t2.session)).phase.turn.askers == %{} end)

      events(t2.proc, t2.turn_id, [
        {:tool_call, %ToolCall{id: "x1", name: "show", arguments: args2}},
        {:ui_block, "x1", "a", Show.block("provider")}
      ])

      assert sync(t2).ui_blocks == [ui("x1", "a", Show.block("early"))]
      events(t2.proc, t2.turn_id, [{:tool_result, "x1", res2}])
      collect_until(:tool_execution_end)

      events(t2.proc, t2.turn_id, [{:tool_request, "x2", "result", %{"mode" => "none"}}])
      res2b = tool_result(t2, "x2")
      wait_until(fn -> :sys.get_state(Session.pid(t2.session)).phase.turn.askers == %{} end)

      events(t2.proc, t2.turn_id, [
        {:tool_call, %ToolCall{id: "x2", name: "result", arguments: %{}}},
        {:ui_block, "x2", "p", Show.block("provider")}
      ])

      assert sync(t2).ui_blocks == []
      events(t2.proc, t2.turn_id, [{:tool_result, "x2", res2b}])
      collect_until(:tool_execution_end)
      assert of_type(finish(t2), :ui_block) == []

      # 3. Queue-rejected invalid request (both call-first and request-first).
      t3 = started(core)

      events(t3.proc, t3.turn_id, [
        {:tool_call, %ToolCall{id: "c1", name: "result", arguments: %{}}},
        {:message_end, :tool_use, nil},
        {:tool_request, "c1", "result", %{"n" => 10 ** 100}},
        {:tool_request, "x1", "result", %{"n" => 10 ** 100}}
      ])

      assert {:error, _} = r3a = tool_result(t3, "c1")
      assert {:error, _} = tool_result(t3, "x1")

      events(t3.proc, t3.turn_id, [
        {:tool_call, %ToolCall{id: "x1", name: "result", arguments: %{}}},
        {:ui_block, "c1", "p", Show.block("provider")},
        {:ui_block, "x1", "p", Show.block("provider")}
      ])

      assert sync(t3).ui_blocks == []
      events(t3.proc, t3.turn_id, [{:tool_result, "c1", r3a}])
      collect_until(:tool_execution_end)
      assert of_type(finish(t3), :ui_block) == []

      # 4. Queued Helyx call drops provider block; second run replaces held blocks (#369).
      t4 = started(core)
      g4 = gate()
      args4 = %{"shows" => [], "gate" => g4}

      events(t4.proc, t4.turn_id, [
        {:tool_call, %ToolCall{id: "c1", name: "show", arguments: args4}},
        {:tool_call, %ToolCall{id: "c2", name: "result", arguments: %{"mode" => "none"}}},
        {:message_end, :tool_use, nil},
        {:tool_request, "c1", "show", args4},
        {:tool_request, "c2", "result", %{"mode" => "none"}},
        {:ui_block, "c2", "p", Show.block("provider")}
      ])

      assert_receive {:waiting, run4}
      assert sync(t4).ui_blocks == []
      send(run4, :go)
      echo_result(t4, "c1")
      echo_result(t4, "c2")
      collect_n(:tool_execution_end, 2)

      request(t4, "c3", "result", %{"mode" => "n.1"})
      first = tool_result(t4, "c3")
      events(t4.proc, t4.turn_id, [{:tool_request, "c3", "result", %{"mode" => "n.2"}}])
      _second = tool_result(t4, "c3")
      events(t4.proc, t4.turn_id, [{:tool_result, "c3", first}])
      [%{message: m4}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m4.ui_blocks == [Result.block(1), Result.block(2)]

      # Reused id after result joins with no blocks.
      events(t4.proc, t4.turn_id, [{:tool_request, "c3", "result", %{"mode" => "n.2"}}])
      reused = tool_result(t4, "c3")

      events(t4.proc, t4.turn_id, [
        {:tool_call, %ToolCall{id: "c3", name: "result", arguments: %{}}},
        {:tool_result, "c3", reused}
      ])

      [%{message: m4b}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m4b.ui_blocks == []
      assert of_type(finish(t4), :ui_block) == []

      # 5. Next turn: stale id from earlier turn cannot show blocks and drops provider blocks.
      t4_next = turn(t4.session)

      events(t4_next.proc, t4_next.turn_id, [
        {:tool_request, "c1", "show", %{"shows" => [["k", "v"]]}}
      ])

      assert tool_result(t4_next, "c1") == {:ok, "{:error, :not_running}"}

      events(t4_next.proc, t4_next.turn_id, [
        {:tool_call, %ToolCall{id: "c1", name: "result", arguments: %{}}},
        {:ui_block, "c1", "p", Show.block("provider")}
      ])

      assert sync(t4_next).ui_blocks == []
      assert of_type(finish(t4_next), :ui_block) == []
    end

    defp request_ids(turn, ids) do
      events(
        turn.proc,
        turn.turn_id,
        for(id <- ids, do: {:tool_request, id, "result", %{"mode" => "none"}})
      )

      for id <- ids, into: %{}, do: {id, tool_result(turn, id)}
    end

    defp shown_call(turn, id) do
      args = %{"shows" => [["k", "v"]], "result" => "res"}
      request(turn, id, "show", args)
      result = echo_result(turn, id)
      [%{message: m}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      {result, m}
    end

    test "enforces 256-id and 65,536-byte Helyx call id caps per turn", %{core: core} do
      # 256th id still shows its block.
      t1 = started(core)
      request_ids(t1, for(i <- 1..255, do: "r#{i}"))
      assert {{:ok, ":ok"}, m256} = shown_call(t1, "r256")
      assert m256.ui_blocks == [Show.block("res")]
      finish(t1)

      # 257th runs without blocks; named provider blocks dropped while nil still shows; existing id reruns (#369).
      t2 = started(core)
      assert map_size(request_ids(t2, for(i <- 1..256, do: "r#{i}"))) == 256
      assert {{:ok, "{:error, :too_many_blocks}"}, m257} = shown_call(t2, "r257")
      assert m257.ui_blocks == []

      events(t2.proc, t2.turn_id, [
        {:tool_call, %ToolCall{id: "p1", name: "read", arguments: %{}}},
        {:ui_block, "p1", "p", Show.block("provider")},
        {:ui_block, nil, "n", Show.block("turn")}
      ])

      assert of_type(collect_until(:ui_block), :ui_block) == [ui(nil, "n", Show.block("turn"))]
      assert sync(t2).ui_blocks == [ui(nil, "n", Show.block("turn"))]
      assert {:ok, _} = request_ids(t2, ["r1"])["r1"]
      finish(t2)

      # 65,536-byte total id cap.
      t3 = started(core)
      long = String.duplicate("a", 65_536)
      assert {:ok, _} = request_ids(t3, [long])[long]
      assert {{:ok, "{:error, :too_many_blocks}"}, %{ui_blocks: []}} = shown_call(t3, "b")
      finish(t3)
    end
  end

  describe "a Helyx request and the turn end" do
    @tag :capture_log
    test "Helyx request conflicts with provider-owned blocks, allows own-Task blocks and clean open calls",
         %{core: core} do
      # Conflict with provider blocks stops provider and fails turn.
      t1 = started(core)
      ref1 = Process.monitor(t1.proc)

      events(t1.proc, t1.turn_id, [
        {:tool_call, %ToolCall{id: "c1", name: "result", arguments: %{"mode" => "n.1"}}},
        {:ui_block, "c1", "k", Show.block("shown")},
        {:tool_request, "c1", "result", %{"mode" => "n.1"}}
      ])

      evs1 = collect_until(:turn_end)
      assert of_type(evs1, :ui_block) == [ui("c1", "k", Show.block("shown"))]
      assert of_type(evs1, :tool_execution_start) == []
      assert %{outcome: :error, error: err} = List.last(evs1).data
      assert err =~ "bad_action" and err =~ "tool_request"
      assert_receive {:DOWN, ^ref1, :process, _, _}
      refute_received {:conn, :tool_result, _, _}
      assert snapshot(t1.session).ui_blocks == []

      # Second request for a call whose own Task showed blocks runs; open call with no blocks runs.
      t2 = started(core)
      ref2 = Process.monitor(t2.proc)
      request(t2, "c1", "show", %{"shows" => [["a", "one"]]})
      first = tool_result(t2, "c1")
      assert first == {:ok, ":ok"}

      events(t2.proc, t2.turn_id, [{:tool_request, "c1", "show", %{"shows" => [["b", "two"]]}}])
      assert tool_result(t2, "c1") == {:ok, ":ok"}

      events(t2.proc, t2.turn_id, [{:tool_result, "c1", first}])

      assert of_type(collect_until(:tool_execution_end), :ui_block) == [
               ui("c1", "a", Show.block("one")),
               ui("c1", "b", Show.block("two"))
             ]

      events(t2.proc, t2.turn_id, [
        {:tool_call, %ToolCall{id: "c2", name: "result", arguments: %{"mode" => "n.1"}}},
        {:tool_request, "c2", "result", %{"mode" => "n.1"}}
      ])

      assert echo_result(t2, "c2") == {:ok, "r"}
      [%{message: m2}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m2.ui_blocks == [Result.block(1)]

      refute_received {:DOWN, ^ref2, _, _, _}
      assert List.last(finish(t2)).data.outcome == :done
    end

    # #595: at `:done` a Helyx call still runs, so `turn_end` waits for the
    # hands' cancel reply. Suspending and tracing hands holds that window open
    # deterministically after the session sends `{:cancel, turn_id}`.
    test "a subscribe while turn_end waits for the hands gets the turn's blocks",
         %{core: core} do
      turn = started(core)
      gate = gate()

      events(turn.proc, turn.turn_id, [
        {:tool_request, "c1", "show", %{"shows" => [], "gate" => gate}}
      ])

      assert_receive {:waiting, _run}

      events(turn.proc, turn.turn_id, [{:ui_block, nil, "p", Show.block("p")}])
      assert of_type(collect_until(:ui_block), :ui_block) == [ui(nil, "p", Show.block("p"))]

      hands = :sys.get_state(Session.pid(turn.session)).hands
      turn_id = turn.turn_id
      :ok = :sys.suspend(hands)
      :erlang.trace(hands, true, [:receive])
      send(turn.proc, {:finish, turn_id})
      assert_receive {:trace, ^hands, :receive, {:"$gen_call", _, {:cancel, ^turn_id}}}
      :erlang.trace(hands, false, [:receive])

      held = snapshot(turn.session)
      assert %{id: ^turn_id} = held.turn
      assert held.ui_blocks == [ui(nil, "p", Show.block("p"))]
      refute_received {:helyx_event, %Helyx.Event{type: :turn_end}}

      :ok = :sys.resume(hands)
      assert List.last(collect_until(:turn_end)).data == %{outcome: :done}
      after_end = snapshot(turn.session)
      assert {after_end.turn, after_end.ui_blocks} == {nil, []}
    end
  end

  describe "background run, ask envelope, and session file" do
    test "a background run carries no UI blocks on start or end and refuses post-start show/2",
         %{core: core} do
      turn = started(core)
      gate = gate()
      request(turn, "c1", "bg_blocks", %{"gate" => gate})
      assert_receive {:waiting, run}

      assert {:ok, "<background " <> _} = echo_result(turn, "c1")
      [%{message: start}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert {start.role, start.ui_blocks} == {:tool_result, []}
      finish(turn)

      send(run, :go)
      assert_receive {:conn, :turn, _proc, {:turn, _turn_id, _context}}

      users =
        for %{message: %{role: :user} = m} <- of_type(collect_until(:message_end), :message_end),
            do: m

      assert [%{origin: %{kind: :background}} = user] = users
      assert user.ui_blocks == []
      assert Helyx.Message.text(user) =~ "finished {:error, :not_running}"

      transcript = :sys.get_state(Session.pid(turn.session)).transcript
      assert [%{ui_blocks: []}] = for(%{role: :tool_result} = m <- transcript, do: m)
      assert Enum.all?(transcript, &(&1.ui_blocks == []))
    end

    test "ask request with a kind enforces the UI block envelope, while requests without kind pass",
         %{core: core} do
      Process.put(:helyx_call, %{core: core, session_id: "s1", call_id: "c1", tool: "ask"})
      test = self()

      spawn_link(fn ->
        {:ok, _} = Registry.register(Helyx.Core.sessions_registry(core), "s1", nil)
        send(test, :registered)
        answer_asks()
      end)

      assert_receive :registered

      form = %{"kind" => "form", "text" => "1 question", "n" => 10 ** 100 - 1}
      assert Helyx.Tool.ask(form) == {:ok, form}
      assert_raise ArgumentError, fn -> Helyx.Tool.ask(%{form | "n" => 10 ** 100}) end
      assert_raise ArgumentError, fn -> Helyx.Tool.ask(Map.delete(form, "text")) end
      assert_raise ArgumentError, fn -> Helyx.Tool.ask(%{form | "kind" => "Form"}) end
      assert_raise ArgumentError, fn -> Helyx.Tool.ask(Map.put(form, "cut", "no")) end
      assert Helyx.Tool.ask(%{"q" => "one"}) == {:ok, %{"q" => "one"}}
    end

    test "result blocks round-trip through the session file and empty lists omit the key",
         %{core: core, tmp_dir: dir} do
      turn = started(core, sessions_dir: dir)
      request(turn, "c1", "result", %{"mode" => "max"})
      echo_result(turn, "c1")
      collect_until(:tool_execution_end)
      request(turn, "c2", "result", %{"mode" => "none"})
      echo_result(turn, "c2")
      collect_until(:tool_execution_end)
      finish(turn)

      entries =
        for %{"role" => "tool_result"} = entry <-
              Helyx.Test.SessionFile.entries(core, turn.session.id),
            do: entry

      assert [%{"ui_blocks" => [written]}, second] = entries
      assert written["n"] == 10 ** 100 - 1
      refute Map.has_key?(second, "ui_blocks")

      Helyx.Test.SessionCase.stop_session(turn.session, &GenServer.stop/1)
      {:ok, resumed, _} = Session.resume(core, sessions_dir: dir)
      {:ok, snap, _} = Session.subscribe(resumed)

      assert [[%{"n" => n}], []] =
               for(%{role: :tool_result} = m <- snap.messages, do: m.ui_blocks)

      assert n == 10 ** 100 - 1
    end
  end

  describe "hooks and harness approvals" do
    @describetag :hooks

    defp result_message(core) do
      t = started(core)
      request(t, "c1", "result", %{"mode" => "n.2"})
      echo_result(t, "c1")
      [%{message: m}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      finish(t)
      m
    end

    defp approval(%{proc: proc, turn_id: turn_id}, approval_id) do
      assert_receive {:conn, :approval, ^proc, {:approval, ^turn_id, ^approval_id, decision}}
      decision
    end

    @tag :capture_log
    test "after_tool keep/crash preserve blocks, replace clears them, and hook Tasks enforce show/ask rules",
         %{core: core} do
      test = Hook.test_name(core)

      # Keep preserves blocks; hook receives `{:ok, text}` without blocks.
      m_keep = result_message(core)
      assert_receive {:hook, Hook.A, :after_tool, %{result: {:ok, "r"}}}
      assert m_keep.ui_blocks == [Result.block(1), Result.block(2)]

      # Replace clears blocks.
      Hook.script(core, Hook.A, :after_tool, fn _ -> {:replace, {:ok, "replaced"}} end)
      m_rep = result_message(core)
      assert {Helyx.Message.text(m_rep), m_rep.ui_blocks} == {"replaced", []}

      # Crashing hook preserves blocks.
      Hook.script(core, Hook.A, :after_tool, fn _ -> raise "boom" end)
      m_err = result_message(core)

      assert {Helyx.Message.text(m_err), m_err.ui_blocks} ==
               {"r", [Result.block(1), Result.block(2)]}

      # before_tool show/2 gets :not_running and ask/1 validates UI block envelope.
      Hook.script(core, Hook.A, :after_tool, fn _ -> :keep end)

      Hook.script(core, Hook.A, :before_tool, fn _ ->
        shown = Helyx.Tool.show("k", %{"kind" => "progress", "text" => "hook"})

        raised =
          for req <- [%{"kind" => "Bad", "text" => ""}, %{"kind" => "approval"}] do
            try do
              Helyx.Hook.ask(req)
            rescue
              ArgumentError -> :raised
            end
          end

        send(test, {:before_checks, shown, raised})
        :allow
      end)

      result_message(core)
      assert_receive {:before_checks, {:error, :not_running}, [:raised, :raised]}

      # after_tool Task starting after call's transcript result gets :not_running on ask/1.
      Hook.script(core, Hook.A, :before_tool, fn _ -> :allow end)

      Hook.script(core, Hook.A, :after_tool, fn _ ->
        send(test, {:asked, Helyx.Hook.ask(%{"q" => "late"})})
        :keep
      end)

      t = started(core, answers: true)
      g = gate()
      request(t, "c1", "show", %{"shows" => [], "gate" => g})
      assert_receive {:waiting, run}
      events(t.proc, t.turn_id, [{:tool_result, "c1", {:ok, "early"}}])
      collect_until(:tool_execution_end)
      send(run, :go)
      assert_receive {:asked, {:error, :not_running}}
      assert of_type(finish(t), :ask) == []
    end

    test "harness approval ownership separates provider blocks from Helyx calls and stops conflicting requests",
         %{core: core} do
      # 1. Approval owner shows provider blocks; coexists with Helyx call; approval for Helyx call denied.
      t1 = started(core, model: "conn/hang")
      c1 = %ToolCall{id: "c1", name: "show", arguments: %{"shows" => [["t", "tool"]]}}

      events(t1.proc, t1.turn_id, [
        {:tool_call, @own},
        {:tool_call, c1},
        {:approval, "a1", "p1"},
        {:tool_request, "c1", "show", c1.arguments}
      ])

      assert approval(t1, "a1") == :allow
      assert_receive {:hook, Hook.A, :before_tool, %{call_id: "p1", provider: "conn"}}
      assert tool_result(t1, "c1") == {:ok, ":ok"}

      events(t1.proc, t1.turn_id, [
        {:ui_block, "p1", "k", Show.block("own")},
        {:ui_block, "c1", "p", Show.block("provider")}
      ])

      expected_blocks = [ui("c1", "t", Show.block("tool")), ui("p1", "k", Show.block("own"))]
      assert sync(t1).ui_blocks == expected_blocks

      events(t1.proc, t1.turn_id, [{:approval, "a2", "c1"}])
      assert {:deny, r1} = approval(t1, "a2")
      assert r1 =~ "no open call"
      assert of_type(finish(t1), :ui_block) == expected_blocks

      # 2. Helyx request for an approval-owned call stops provider.
      t2 = started(core, model: "conn/hang")
      ref2 = Process.monitor(t2.proc)

      events(t2.proc, t2.turn_id, [
        {:tool_call, @own},
        {:approval, "a1", "p1"},
        {:ui_block, "p1", "k", Show.block("own")}
      ])

      assert approval(t2, "a1") == :allow
      assert_receive {:hook, Hook.A, :before_tool, %{call_id: "p1", provider: "conn"}}
      collect_until(:ui_block)
      events(t2.proc, t2.turn_id, [{:tool_request, "p1", "show", %{"shows" => []}}])
      assert %{data: %{outcome: :error, error: err2}} = List.last(collect_until(:turn_end))
      assert err2 =~ "tool_request"
      assert_receive {:DOWN, ^ref2, :process, _, _}

      # 3. Approval for call opened after Helyx answer, or reusing an earlier Helyx call id, is denied.
      t3 = started(core, model: "conn/hang")
      args = %{"shows" => []}
      events(t3.proc, t3.turn_id, [{:tool_request, "c1", "show", args}])
      assert tool_result(t3, "c1") == {:ok, ""}

      events(t3.proc, t3.turn_id, [
        {:tool_call, %ToolCall{id: "c1", name: "show", arguments: args}},
        {:approval, "a1", "c1"}
      ])

      assert {:deny, r3a} = approval(t3, "a1")
      assert r3a =~ "no open call"

      c2 = %ToolCall{id: "c2", name: "show", arguments: args}
      events(t3.proc, t3.turn_id, [{:tool_call, c2}, {:tool_request, "c2", "show", args}])
      res_c2 = tool_result(t3, "c2")
      events(t3.proc, t3.turn_id, [{:tool_result, "c2", res_c2}])
      collect_until(:tool_execution_end)

      events(t3.proc, t3.turn_id, [{:tool_call, %{@own | id: "c2"}}, {:approval, "a2", "c2"}])
      assert {:deny, r3b} = approval(t3, "a2")
      assert r3b =~ "no open call"
      refute_receive {:hook, Hook.A, :before_tool, %{provider: "conn"}}, @load_ms
      finish(t3)
    end
  end

  defp answer_asks do
    receive do
      {:"$gen_call", from, {:ask, :tool, "c1", "ask", request}} ->
        GenServer.reply(from, {:ok, request})
        answer_asks()
    end
  end
end
