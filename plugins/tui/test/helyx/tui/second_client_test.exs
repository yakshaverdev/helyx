defmodule Helyx.TUI.SecondClientTest do
  # ADR 0006 (#191): a second client joins mid-stream, disconnects, reconnects,
  # and steers; its ViewModel transcript must match the live client at every join.
  use ExUnit.Case, async: true

  alias Helyx.{Event, Message, Session}
  alias Helyx.Test.{Gate, Gated, LateClient}
  alias Helyx.TUI.ViewModel

  import Helyx.Test.ViewModelRule

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Gated.Loop, Gate], sessions_dir: dir})
    {:ok, session} = Helyx.Test.SavedSession.start(core, "gated/#{Gate.open()}")
    {:ok, snapshot, _} = Session.subscribe(session)
    %{session: session, live: %{vm: ViewModel.from_snapshot(snapshot), seq: snapshot.seq}}
  end

  test "a turn that succeeds", %{session: session, live: live} do
    :ok = Session.prompt(session, "ok")
    live = join_during_streaming(session, live)
    assert_receive {:waiting, tool}

    view = reconnect_and_steer(session, live, fn -> send(tool, :go) end)

    assert [_ok, %Message{}, {:tool, _, _, %Message{}}, _steer, %Message{}] =
             ViewModel.cells(view)
  end

  test "a turn that fails", %{session: session, live: live} do
    :ok = Session.prompt(session, "fail")
    live = session |> join_during_streaming(live) |> catch_up()

    assert [_fail, %Message{stop_reason: :error}, {:notice, "error: " <> _}] =
             ViewModel.cells(live.vm)

    reconnect_and_steer(session, live)
  end

  test "an abort", %{session: session, live: live} do
    :ok = Session.prompt(session, "abort")
    live = join_during_streaming(session, live)
    assert_receive {:waiting, _tool}
    :ok = Session.abort(session)
    live = catch_up(live)

    assert [
             _abort,
             %Message{},
             {:tool, %{id: "t1"}, _, %Message{}},
             {:tool, %{id: "t2"}, _,
              %Message{is_error: true, content: [%Message.Text{text: "aborted"}]}},
             {:notice, "aborted"}
           ] = ViewModel.cells(live.vm)

    reconnect_and_steer(session, live)
  end

  defp join_during_streaming(session, live) do
    assert_receive {:waiting, stream}
    {client, snapshot} = LateClient.connect(session)
    assert %{partial: %Message{content: [%Message.Text{text: "hel"}]}} = snapshot.turn
    live = catch_up(live, snapshot.seq)
    joined = ViewModel.from_snapshot(snapshot)
    assert joined.streaming == [%Message.Text{text: "hel"}]
    assert transcript(joined) == transcript(live.vm)
    LateClient.disconnect(client)
    send(stream, :go)
    live
  end

  defp reconnect_and_steer(session, live, after_steer \\ fn -> :ok end) do
    {client, snapshot} = LateClient.connect(session)
    live = catch_up(live, snapshot.seq)
    view = ViewModel.from_snapshot(snapshot)
    assert transcript(view) == transcript(live.vm)

    LateClient.steer(client, "steer")
    after_steer.()

    events = LateClient.events_to_end(client)
    live = catch_up(live)
    assert List.last(events).seq == live.seq
    view = fold(view, events)

    assert Enum.any?(
             ViewModel.cells(view),
             &match?(%Message{role: :user, content: [%{text: "steer"}]}, &1)
           )

    LateClient.disconnect(client)
    assert transcript(view) == transcript(live.vm)
    view
  end

  defp catch_up(live, seq \\ nil)
  defp catch_up(%{seq: at} = live, seq) when seq != nil and at >= seq, do: live

  defp catch_up(live, seq) do
    assert_receive {:helyx_event, %Event{} = event}
    live = %{vm: ViewModel.apply(live.vm, event), seq: event.seq}
    if seq == nil and event.type == :turn_end, do: live, else: catch_up(live, seq)
  end
end
