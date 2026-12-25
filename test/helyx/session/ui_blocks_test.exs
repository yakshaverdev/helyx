defmodule Helyx.Session.UIBlocksTest do
  # UI blocks in a session (docs/features/ui-blocks.md, ADR 0011): in tool
  # results, held-result and call-id caps, Task lifecycle windows, hooks,
  # harness approvals, ask envelopes, background runs, and session file persistence.
  use ExUnit.Case, async: true

  import Helyx.Test.Events

  alias Helyx.Message.ToolCall
  alias Helyx.Session
  alias Helyx.Test.{Connected, Hook}
  alias Helyx.Test.UIBlocks.{Asker, Background, GatedResult, Result}

  @outside "the tool returned a value outside its contract"
  @load_ms 300
  @own %ToolCall{id: "p1", name: "fileChange", arguments: %{}}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = ctx do
    core = :"core_#{System.unique_integer([:positive])}"

    if ctx[:hooks] do
      start_supervised!(
        {Helyx.Core, name: core, plugins: [Connected, Result, GatedResult, Hook.A]}
      )

      Process.register(self(), Connected.controller(core))
      Hook.proxy(core, self())
    else
      start_supervised!(
        {Helyx.Core,
         name: core,
         plugins: [Connected, Result, GatedResult, Background, Asker],
         sessions_dir: dir}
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

      # Request-first order (`tool_request` before `tool_call`) still attaches held result blocks.
      events(turn.proc, turn.turn_id, [{:tool_request, "c5", "result", %{"mode" => "n.1"}}])
      r5 = tool_result(turn, "c5")
      assert r5 == {:ok, "r"}

      events(turn.proc, turn.turn_id, [
        {:tool_call, %ToolCall{id: "c5", name: "result", arguments: %{"mode" => "n.1"}}},
        {:message_end, :tool_use, nil},
        {:tool_result, "c5", r5}
      ])

      [%{message: m5}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m5.ui_blocks == [Result.block(1)]

      finish(turn)
      transcript = snapshot(turn.session).messages
      results = for %{role: :tool_result} = r <- transcript, do: {r.id, r.ui_blocks}
      assert results == Enum.map([m1, m2, m3, m4, m5], &{&1.id, &1.ui_blocks})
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

    test "holds at most 72 unjoined result blocks per turn", %{core: core} do
      t = started(core)

      # 9 unjoined calls * 8 blocks = 72 held; 10th call's 1 block (73rd) is dropped.
      modes = for i <- 1..10, do: {i, if(i <= 9, do: "n.8", else: "n.1")}

      calls =
        for {i, mode} <- modes,
            do: {:tool_call, %ToolCall{id: "c#{i}", name: "result", arguments: %{"mode" => mode}}}

      reqs =
        for {i, mode} <- modes,
            do: {:tool_request, "c#{i}", "result", %{"mode" => mode}}

      events(t.proc, t.turn_id, calls ++ [{:message_end, :tool_use, nil}] ++ reqs)

      for i <- 1..10 do
        assert tool_result(t, "c#{i}") == {:ok, "r"}
      end

      for i <- 1..10 do
        events(t.proc, t.turn_id, [{:tool_result, "c#{i}", {:ok, "r"}}])
        [%{message: m}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
        expected = if i <= 9, do: 8, else: 0
        assert length(m.ui_blocks) == expected, "call c#{i}"
      end

      finish(t)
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
      request(t3, "c1", "gated_result", %{"gate" => g3, "result" => "late"})
      assert_receive {:waiting, run3}
      events(t3.proc, t3.turn_id, [{:tool_result, "c1", {:ok, "early"}}])
      collect_until(:tool_execution_end)
      send(run3, :go)
      tool_result(t3, "c1")

      # Re-opening the same id in the same turn does not receive the discarded late blocks.
      events(t3.proc, t3.turn_id, [
        {:tool_call, %ToolCall{id: "c1", name: "gated_result", arguments: %{}}},
        {:tool_result, "c1", {:ok, "second"}}
      ])

      [%{message: m3}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m3.ui_blocks == []
      finish(t3)
    end

    test "second run replaces held blocks and reused id after result joins with no blocks",
         %{core: core} do
      t = started(core)

      request(t, "c3", "result", %{"mode" => "n.1"})
      first = tool_result(t, "c3")
      events(t.proc, t.turn_id, [{:tool_request, "c3", "result", %{"mode" => "n.2"}}])
      _second = tool_result(t, "c3")
      events(t.proc, t.turn_id, [{:tool_result, "c3", first}])
      [%{message: m4}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m4.ui_blocks == [Result.block(1), Result.block(2)]

      # Reused id after result joins with no blocks.
      events(t.proc, t.turn_id, [{:tool_request, "c3", "result", %{"mode" => "n.2"}}])
      reused = tool_result(t, "c3")

      events(t.proc, t.turn_id, [
        {:tool_call, %ToolCall{id: "c3", name: "result", arguments: %{}}},
        {:tool_result, "c3", reused}
      ])

      [%{message: m4b}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      assert m4b.ui_blocks == []
      finish(t)
    end

    defp request_ids(turn, ids) do
      events(
        turn.proc,
        turn.turn_id,
        for(id <- ids, do: {:tool_request, id, "result", %{"mode" => "none"}})
      )

      for id <- ids, into: %{}, do: {id, tool_result(turn, id)}
    end

    defp result_call(turn, id) do
      request(turn, id, "result", %{"mode" => "n.1"})
      result = echo_result(turn, id)
      [%{message: m}] = of_type(collect_until(:tool_execution_end), :tool_execution_end)
      {result, m}
    end

    test "enforces 256-id and 65,536-byte Helyx call id caps per turn", %{core: core} do
      # 256th id keeps its result block.
      t1 = started(core)
      request_ids(t1, for(i <- 1..255, do: "r#{i}"))
      assert {{:ok, "r"}, m256} = result_call(t1, "r256")
      assert m256.ui_blocks == [Result.block(1)]
      finish(t1)

      # 257th runs without result blocks; existing id reruns (#369).
      t2 = started(core)
      assert map_size(request_ids(t2, for(i <- 1..256, do: "r#{i}"))) == 256
      assert {{:ok, "r"}, m257} = result_call(t2, "r257")
      assert m257.ui_blocks == []
      assert {:ok, _} = request_ids(t2, ["r1"])["r1"]
      finish(t2)

      # 65,536-byte total id cap.
      t3 = started(core)
      long = String.duplicate("a", 65_536)
      assert {:ok, _} = request_ids(t3, [long])[long]
      assert {{:ok, "r"}, %{ui_blocks: []}} = result_call(t3, "b")
      finish(t3)
    end
  end

  describe "background run, ask envelope, and session file" do
    test "a background run carries no UI blocks on start or end", %{core: core} do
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
      assert Helyx.Message.text(user) =~ "finished"

      transcript = snapshot(turn.session).messages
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
    test "after_tool keep/crash preserve blocks, replace clears them, and hook Tasks enforce ask rules",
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

      # before_tool ask/1 validates UI block envelope.
      Hook.script(core, Hook.A, :after_tool, fn _ -> :keep end)

      Hook.script(core, Hook.A, :before_tool, fn _ ->
        raised =
          for req <- [%{"kind" => "Bad", "text" => ""}, %{"kind" => "approval"}] do
            try do
              Helyx.Hook.ask(req)
            rescue
              ArgumentError -> :raised
            end
          end

        send(test, {:before_checks, raised})
        :allow
      end)

      result_message(core)
      assert_receive {:before_checks, [:raised, :raised]}

      # after_tool Task starting after call's transcript result gets :not_running on ask/1.
      Hook.script(core, Hook.A, :before_tool, fn _ -> :allow end)

      Hook.script(core, Hook.A, :after_tool, fn _ ->
        send(test, {:asked, Helyx.Hook.ask(%{"q" => "late"})})
        :keep
      end)

      t = started(core, answers: true)
      g = gate()
      request(t, "c1", "gated_result", %{"gate" => g})
      assert_receive {:waiting, run}
      events(t.proc, t.turn_id, [{:tool_result, "c1", {:ok, "early"}}])
      collect_until(:tool_execution_end)
      send(run, :go)
      assert_receive {:asked, {:error, :not_running}}
      assert of_type(finish(t), :ask) == []
    end

    test "harness approval ownership separates provider approvals from Helyx calls",
         %{core: core} do
      # 1. Approval coexists with Helyx call; approval for Helyx call is denied.
      t1 = started(core, model: "conn/hang")
      c1 = %ToolCall{id: "c1", name: "result", arguments: %{"mode" => "n.1"}}

      events(t1.proc, t1.turn_id, [
        {:tool_call, @own},
        {:tool_call, c1},
        {:approval, "a1", "p1"},
        {:tool_request, "c1", "result", c1.arguments}
      ])

      assert approval(t1, "a1") == :allow
      assert_receive {:hook, Hook.A, :before_tool, %{call_id: "p1", provider: "conn"}}
      assert tool_result(t1, "c1") == {:ok, "r"}

      events(t1.proc, t1.turn_id, [{:approval, "a2", "c1"}])
      assert {:deny, r1} = approval(t1, "a2")
      assert r1 =~ "no open call"
      finish(t1)

      # 2. Approval for call opened after Helyx answer, or reusing an earlier Helyx call id, is denied.
      t3 = started(core, model: "conn/hang")
      args = %{"mode" => "none"}
      events(t3.proc, t3.turn_id, [{:tool_request, "c1", "result", args}])
      assert tool_result(t3, "c1") == {:ok, "r"}

      events(t3.proc, t3.turn_id, [
        {:tool_call, %ToolCall{id: "c1", name: "result", arguments: args}},
        {:approval, "a1", "c1"}
      ])

      assert {:deny, r3a} = approval(t3, "a1")
      assert r3a =~ "no open call"

      c2 = %ToolCall{id: "c2", name: "result", arguments: args}
      events(t3.proc, t3.turn_id, [{:tool_call, c2}, {:tool_request, "c2", "result", args}])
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
