defmodule Helyx.TUI.ViewModelSnapshotTest do
  # `ViewModel.from_snapshot/1` against a real session: a late subscriber
  # matches a live subscriber's transcript cells (excluding transient notices
  # and info cells via `transcript/1`).
  use ExUnit.Case, async: true

  alias Helyx.{Event, Message, Session}
  alias Helyx.Provider.Fake
  alias Helyx.Test.{Gate, Gated, LateClient}
  alias Helyx.TUI.ViewModel

  import Helyx.Test.Events
  import Helyx.Test.TUIRender, only: [texts: 1]
  import Helyx.Test.ViewModelRule, only: [transcript: 1]

  setup context do
    core = :"core_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "helyx-#{core}")
    on_exit(fn -> File.rm_rf(dir) end)

    start_supervised!(
      {Helyx.Core, name: core, plugins: [Fake, Gate, Gated.Connected], sessions_dir: dir}
    )

    Map.merge(context, %{core: core, gate: Gate.open()})
  end

  test "mid-turn subscribe matches live fold across fake tool calls, connected calls, dup ids, open-message calls, and partial replies",
       %{core: core, gate: gate} do
    # 1. Fake provider with 3 serial tool calls; late client joins while first runs.
    calls =
      for id <- ~w(c1 c2 c3),
          do: %Message.ToolCall{id: id, name: "gate", arguments: %{"gate" => gate}}

    :ok = Fake.script(core, "three", [["Running." | calls], ["Done."]])
    {:ok, s1} = Helyx.Test.SavedSession.start(core, "fake/three")
    {:ok, first1, _} = Session.subscribe(s1)
    :ok = Session.prompt(s1, "go")

    assert_receive {:waiting, tool}
    {late1, snap1} = LateClient.connect(s1)
    live1 = fold(first1, events_to(snap1.seq))
    assert transcript(ViewModel.from_snapshot(snap1)) == transcript(live1)

    assert [_u, _a, {:tool, _, _, nil}, {:tool, _, _, nil}, {:tool, _, _, nil}] =
             ViewModel.cells(live1)

    send(tool, :go)
    assert_receive {:waiting, tool}
    send(tool, :go)
    assert_receive {:waiting, tool}
    send(tool, :go)

    watched1 = fold(live1, collect_until(:turn_end))
    joined1 = fold(snap1, LateClient.events_to_end(late1))
    assert transcript(joined1) == transcript(watched1)
    assert Enum.count(ViewModel.cells(joined1), &match?({:tool, _, _, %Message{}}, &1)) == 3
    LateClient.disconnect(late1)

    # 2. Connected turn with 3 open calls and duplicate call ids.
    for {model, check_live} <- [
          {"gated/calls." <> gate, fn _ -> :ok end},
          {"gated/dup_id." <> gate,
           fn live ->
             assert [
                      _u,
                      _a,
                      {:tool, %{name: "read"}, _, %Message{}},
                      {:tool, %{name: "bash"}, _, nil}
                    ] =
                      ViewModel.cells(live)
           end}
        ] do
      {:ok, s} = Helyx.Test.SavedSession.start(core, model)
      {:ok, first, _} = Session.subscribe(s)
      :ok = Session.prompt(s, "go")
      assert_receive {:waiting, stream}
      {late, snap} = LateClient.connect(s)
      live = fold(first, events_to(snap.seq))
      assert transcript(ViewModel.from_snapshot(snap)) == transcript(live)
      check_live.(live)
      send(stream, :go)

      assert transcript(fold(snap, LateClient.events_to_end(late))) ==
               transcript(fold(live, collect_until(:turn_end)))

      LateClient.disconnect(late)
    end

    # 3. Harness call in open message shows "awaiting result" (#385) until closed.
    {:ok, s3} = Helyx.Test.SavedSession.start(core, "gated/harness." <> gate)
    {:ok, first3, _} = Session.subscribe(s3)
    :ok = Session.prompt(s3, "go")
    assert_receive {:waiting, stream3}
    {late3, snap3} = LateClient.connect(s3)
    live3 = fold(first3, events_to(snap3.seq))
    assert transcript(ViewModel.from_snapshot(snap3)) == transcript(live3)
    assert [{:tool, %{id: "h"}, _, nil}] = live3.streaming
    assert ["⚙ x", "… awaiting result"] == Enum.take(texts(live3), -2)

    send(stream3, :go)
    watched3 = fold(live3, collect_until(:turn_end))
    assert transcript(fold(snap3, LateClient.events_to_end(late3))) == transcript(watched3)
    assert [_u, _a, {:tool, %{id: "h"}, _, %Message{}}, _end] = ViewModel.cells(watched3)
    refute "… awaiting result" in texts(watched3)
    LateClient.disconnect(late3)

    # 4. Partial reply: late client gets partial text and each subsequent event once.
    {:ok, s4} = Helyx.Test.SavedSession.start(core, "gated/partial." <> gate)
    {:ok, first4, _} = Session.subscribe(s4)
    :ok = Session.prompt(s4, "go")
    assert_receive {:waiting, stream4}
    {late4, snap4} = LateClient.connect(s4)
    assert %{partial: %Message{content: [%Message.Text{text: "hel"}]}} = snap4.turn
    assert ViewModel.from_snapshot(snap4).streaming == [%Message.Text{text: "hel"}]

    send(stream4, :go)
    late_events = LateClient.events_to_end(late4)
    watched_events = collect_until(:turn_end)

    assert Enum.map(late_events, & &1.seq) ==
             for(%Event{seq: seq} <- watched_events, seq > snap4.seq, do: seq)

    assert transcript(fold(snap4, late_events)) == transcript(fold(first4, watched_events))
    LateClient.disconnect(late4)
  end

  test "reusing a call id in a later turn gives each turn its own tool cell", %{
    core: core,
    gate: gate
  } do
    [a, z] =
      for name <- ~w(a z),
          do: %Message.ToolCall{id: "t", name: "gate", arguments: %{"gate" => gate, "n" => name}}

    :ok = Fake.script(core, "same_id", [[a], ["mid"], [z], ["end"]])
    {:ok, session} = Helyx.Test.SavedSession.start(core, "fake/same_id")
    {:ok, first, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "one")

    assert_receive {:waiting, tool}
    {late, snap} = LateClient.connect(session)
    live = fold(first, events_to(snap.seq))
    assert transcript(ViewModel.from_snapshot(snap)) == transcript(live)

    send(tool, :go)
    live = fold(live, collect_until(:turn_end))
    joined = fold(snap, LateClient.events_to_end(late))
    assert transcript(joined) == transcript(live)

    :ok = Session.prompt(session, "two")
    assert_receive {:waiting, tool}
    send(tool, :go)
    live = fold(live, collect_until(:turn_end))
    joined = fold(joined, LateClient.events_to_end(late))
    assert transcript(joined) == transcript(live)
    assert [] = for({:tool, _call, _line, nil} <- ViewModel.cells(joined), do: :open)
    LateClient.disconnect(late)
  end

  test "post-turn joins match live fold after failures, aborts, dangling calls, and aborted tool queues",
       %{core: core, gate: gate} do
    # 1. Failed turn with partial reply.
    {:ok, s1} = Helyx.Test.SavedSession.start(core, "gated/fail." <> gate)
    {:ok, first1, _} = Session.subscribe(s1)
    :ok = Session.prompt(s1, "go")
    assert_receive {:waiting, stream1}
    send(stream1, :go)
    ev1 = collect_until(:turn_end)
    live1 = fold(first1, ev1)
    assert [_u, %Message{stop_reason: :error}, {:notice, "error: " <> _}] = ViewModel.cells(live1)
    assert_joins_after_end(s1, live1, ev1)

    # 2. Aborted turn during partial reply.
    {:ok, s2} = Helyx.Test.SavedSession.start(core, "gated/partial." <> gate)
    {:ok, first2, _} = Session.subscribe(s2)
    :ok = Session.prompt(s2, "go")
    assert_receive {:waiting, _stream2}
    :ok = Session.abort(s2)
    ev2 = collect_until(:turn_end)
    live2 = fold(first2, ev2)
    assert [_u, %Message{stop_reason: :aborted}, {:notice, "aborted"}] = ViewModel.cells(live2)
    assert_joins_after_end(s2, live2, ev2)

    # 3. Connected turn ending with a dangling open call gets synthetic aborted result.
    {:ok, s3} = Helyx.Test.SavedSession.start(core, "gated/dangling." <> gate)
    {:ok, first3, _} = Session.subscribe(s3)
    :ok = Session.prompt(s3, "go")
    ev3 = collect_until(:turn_end)
    live3 = fold(first3, ev3)
    {:ok, snap3, _} = Session.subscribe(s3)
    joined3 = ViewModel.from_snapshot(snap3)
    assert snap3.seq == List.last(ev3).seq

    assert [_u, %Message{role: :assistant}, {:tool, %{id: "d"}, _, aborted}] =
             ViewModel.cells(joined3)

    assert %Message{is_error: true, content: [%Message.Text{text: "aborted"}]} = aborted
    assert transcript(joined3) == transcript(live3)

    # 4. Abort while first of 3 calls runs marks all 3 as error results.
    calls =
      for id <- ~w(c1 c2 c3),
          do: %Message.ToolCall{id: id, name: "gate", arguments: %{"gate" => gate}}

    :ok = Fake.script(core, "abort3", [["Running." | calls], ["Done."]])
    {:ok, s4} = Helyx.Test.SavedSession.start(core, "fake/abort3")
    {:ok, first4, _} = Session.subscribe(s4)
    :ok = Session.prompt(s4, "go")
    assert_receive {:waiting, _tool}
    :ok = Session.abort(s4)
    ev4 = collect_until(:turn_end)
    live4 = fold(first4, ev4)
    assert [_u, _a, c1, c2, c3, {:notice, "aborted"}] = ViewModel.cells(live4)

    for {cell, id} <- [{c1, "c1"}, {c2, "c2"}, {c3, "c3"}],
        do: assert({:tool, %{id: ^id}, _, %Message{is_error: true}} = cell)

    {:ok, snap4, _} = Session.subscribe(s4)
    assert snap4.seq == List.last(ev4).seq
    assert transcript(ViewModel.from_snapshot(snap4)) == transcript(live4)
  end

  test "empty and tail snapshots report seq, queue, and omitted older message counts", %{
    core: core
  } do
    {:ok, session} = Helyx.Test.SavedSession.start(core, "fake/echo")
    {:ok, empty, _} = Session.subscribe(session)
    assert %{seq: 0, messages: [], turn: nil, model: "fake/echo"} = empty

    empty_vm = ViewModel.from_snapshot(empty)
    assert %{model: "fake/echo", streaming: nil, running?: false} = empty_vm
    assert empty_vm.queue == %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0}
    assert ViewModel.cells(empty_vm) == []

    :ok = Session.prompt(session, "one")
    collect_until(:turn_end)
    :ok = Session.prompt(session, "two")
    collect_until(:turn_end)

    {:ok, full, _} = Session.subscribe(session)
    {:ok, tail, _} = Session.subscribe(session, tail: 2)
    assert {length(full.messages), full.older, tail.older} == {4, 0, 2}

    tail_vm = ViewModel.from_snapshot(tail)
    assert [{:infos, ["2 older messages"]} | tail_cells] = ViewModel.cells(tail_vm)
    assert length(tail_cells) == 2
    assert "· 2 older messages" in texts(tail_vm)
    refute Enum.any?(ViewModel.cells(ViewModel.from_snapshot(full)), &match?({:infos, _}, &1))
  end

  defp assert_joins_after_end(session, live, events) do
    {:ok, snapshot, _} = Session.subscribe(session)
    assert snapshot.seq == List.last(events).seq
    joined = ViewModel.from_snapshot(snapshot)
    assert transcript(joined) == transcript(live)
    assert ViewModel.cells(joined) == Enum.drop(ViewModel.cells(live), -1)
  end

  defp events_to(seq, acc \\ []) do
    assert_receive {:helyx_event, event}
    if event.seq == seq, do: Enum.reverse([event | acc]), else: events_to(seq, [event | acc])
  end

  defp fold(%ViewModel{} = vm, events), do: Helyx.Test.ViewModelRule.fold(vm, events)
  defp fold(snapshot, events), do: fold(ViewModel.from_snapshot(snapshot), events)
end
