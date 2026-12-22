defmodule Helyx.Session.MessageIdentityTest do
  # A stable id on every message and an origin on every user message
  # (docs/features/message-identity.md, #649).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Message, Session}

  setup :start_core

  defp prod(id), do: %{kind: :product, id: id}

  defp event_messages(events, types),
    do: for(%Event{type: type, data: %{message: message}} <- events, type in types, do: message)

  defp start_sub(core, opts) do
    {:ok, session} = Session.start(core, opts)
    {:ok, _snapshot, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp stop_sub(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  test "message ids persist from start to snapshot, partial, and abort", %{core: core} do
    {session, ref} = start_sub(core, model: "test/loop")
    :ok = Session.prompt(session, "hello")
    events = collect_until(:turn_end)
    snap = snapshot(session)
    starts = event_messages(events, [:message_start])
    ends = event_messages(events, [:message_end, :tool_execution_end])
    ids = Enum.map(snap.messages, & &1.id)
    assert Enum.map(ends, & &1.id) == ids
    assert Enum.all?(ids, &Session.Id.valid?/1)
    assert Enum.uniq(ids) == ids
    assert Enum.map(starts, & &1.id) == for(%{role: r, id: id} <- ends, r != :tool_result, do: id)
    assert [%Message{role: :user, origin: %{kind: :user, id: nil}} | rest] = snap.messages
    assert Enum.all?(rest, &(&1.origin == nil))
    stop_sub(session, ref)

    {hang, _hang_ref} = start_sub(core, model: "test/hang")
    :ok = Session.prompt(hang, "hello")

    assert_receive {:helyx_event,
                    %Event{type: :message_start, data: %{message: %{role: :assistant, id: id}}}}

    assert_receive {:helyx_event, %Event{type: :message_update}}
    assert snapshot(hang).turn.partial.id == id

    # The cut reply joins the transcript at the abort with the same id.
    :ok = Session.abort(hang)
    assert %{id: ^id, stop_reason: :aborted} = List.last(messages(collect_until(:turn_end)))
  end

  test "product origin reaches snapshot and dropped queue on prompt/follow_up", %{core: core} do
    {session, _ref} = start_sub(core, model: gated_model())
    {p1, f1, f2} = {prod("job 1 · run 1"), prod("f1"), prod("f2")}
    :ok = Session.prompt(session, "p", origin: p1)
    assert_receive {:waiting, s1}
    :ok = Session.follow_up(session, "f", origin: f1)
    send(s1, :go)
    assert_receive {:waiting, s2}
    send(s2, :go)
    for _ <- 1..2, do: collect_until(:turn_end)
    assert for(%Message{role: :user, origin: o} <- snapshot(session).messages, do: o) == [p1, f1]

    # A dropped follow-up gives back its message with its origin and valid id.
    :ok = Session.prompt(session, "hello")
    assert_receive {:waiting, _stream}
    :ok = Session.follow_up(session, "f", origin: f2)
    :ok = Session.abort(session)

    assert [%{messages: [%Message{origin: ^f2} = m]}] =
             of_type(collect_until(:turn_end), :queue_dropped)

    assert Session.Id.valid?(m.id)
  end

  test "invalid origins/actors fail without queueing; 256-byte bounds pass", %{core: core} do
    {session, _ref} = start_sub(core, model: "test/ok")
    bad_ids = ["", nil, String.duplicate("a", 257), String.duplicate("é", 128) <> "a", <<0xFF>>]
    bad_kinds = [user: nil, background: "run000000001", unknown: nil]

    bad =
      Enum.map(bad_ids, &[origin: prod(&1)]) ++
        Enum.map(bad_kinds, fn {k, id} -> [origin: %{kind: k, id: id}] end) ++
        [[origin: Map.put(prod("x"), :extra, 1)], [origin: :product], [other: 1]] ++
        [[origin: prod("x"), origin: prod("y")]]

    for opts <- bad, op <- [:prompt, :steer, :follow_up] do
      got = apply(Session, op, [session, "hi", opts])
      assert got == {:error, :invalid_origin}, "#{op} #{inspect(opts)} => #{inspect(got)}"
    end

    for bad_actor <- [%{id: "", name: "Ada"}, %{id: "u1"}, %{id: "u1", name: <<0xFF>>}, "u1"] do
      got = Session.follow_up(session, "x", actor: bad_actor)
      assert got == {:error, :invalid_actor}, "actor=#{inspect(bad_actor)} => #{inspect(got)}"
    end

    refute_received {:helyx_event, _}

    # At the bound: 256 bytes, multibyte too.
    for id <- [String.duplicate("a", 256), String.duplicate("é", 128)] do
      :ok = Session.prompt(session, "hi", origin: prod(id))
      collect_until(:turn_end)
    end
  end

  test "a taken steer keeps its origin, and its id reaches the snapshot" do
    core = start_core([Helyx.Test.Provider, Helyx.Test.Gate])
    {session, _ref} = start_sub(core, model: "test/steer." <> Helyx.Test.Gate.open())
    :ok = Session.prompt(session, "hello")
    assert_receive {:waiting, tool}
    pid = Session.pid(session)
    :erlang.trace(pid, true, [:receive])
    :ok = Session.steer(session, "s1", origin: prod("s1"))
    assert_receive {:trace, ^pid, :receive, {:provider_reply, _, :steer, :ok}}
    :erlang.trace(pid, false, [:receive])
    send(tool, :go)

    assert [%{origin: %{kind: :user}}, %{origin: %{kind: :product, id: "s1"}, id: id}] =
             for(%{role: :user} = m <- messages(collect_until(:turn_end)), do: m)

    assert Enum.any?(snapshot(session).messages, &(&1.id == id))
  end

  @tag :tmp_dir
  test "resume reuses ids, origins, and actors", %{core: core, tmp_dir: dir} do
    {session, ref} = start_sub(core, model: "test/loop", sessions_dir: dir)
    actor = %{id: "u1", name: "Ada"}
    :ok = Session.prompt(session, "hello", origin: prod("p1"))
    collect_until(:turn_end)
    :ok = Session.prompt(session, "world", actor: actor)
    collect_until(:turn_end)
    live = snapshot(session)
    stop_sub(session, ref)

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir)
    resumed_snap = snapshot(resumed)
    assert resumed_snap.messages == live.messages
    {users, others} = Enum.split_with(resumed_snap.messages, &(&1.role == :user))

    assert Enum.map(users, &{&1.origin, &1.actor}) ==
             [{prod("p1"), nil}, {%{kind: :user, id: nil}, actor}]

    assert Enum.all?(others, &(&1.origin == nil and &1.actor == nil))
  end
end
