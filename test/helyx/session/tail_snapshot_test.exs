defmodule Helyx.Session.TailSnapshotTest do
  # A tail snapshot with the full state, and the history pages of the live
  # transcript (docs/features/session-snapshot.md, "Tail", "History", #658).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Message, Session}
  alias Helyx.Session.Totals
  alias Helyx.Test.SessionFile

  setup :start_core

  test "tail snapshot keeps full totals, history pages walk transcript, and invalid opts fail",
       %{core: core} do
    # The "usage" model: user, assistant(call, cost 0.5), tool_result, assistant(unknown).
    {:ok, session} = Session.start(core, model: "test/usage")
    gone = %Session{id: "nosuchsessio", core: core}

    # Bad tail options fail before calling the session, with no subscription or messages.
    for bad <- [[tail: 0], [tail: 1_001], [tail: :all], [limit: 5]] do
      actual = Session.subscribe(session, bad)
      assert actual == {:error, :invalid_limit}, "subscribe(#{inspect(bad)}): #{inspect(actual)}"
    end

    assert Session.subscribe(gone, tail: 0) == {:error, :invalid_limit}
    assert :sys.get_state(Session.pid(session)).subscribers == %{}
    assert mailbox() == []

    {:ok, _, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    collect_until(:turn_end)
    Process.demonitor(ref, [:flush])

    {:ok, full, _} = Session.subscribe(session)
    assert [u, a1, r1, last] = full.messages
    assert {u.role, a1.role, a1.usage.cost, r1.role} == {:user, :assistant, 0.5, :tool_result}
    assert full.older == 0
    assert {full.usage, full.context} == Totals.of(full.messages)

    assert %Totals{input: 3, output: 4, cache_read: 5, cache_write: 6, cost: 0.5} = full.usage
    assert {full.usage.unknown, full.usage.list} == {true, true}

    # Tail drops old messages while keeping full totals/context and all other snapshot fields.
    {:ok, tail, _} = Session.subscribe(session, tail: 1)
    assert {tail.messages, tail.older} == {[last], 3}
    assert {tail.usage, tail.context} == {full.usage, full.context}

    assert Map.drop(tail, [:messages, :more, :older]) ==
             Map.drop(full, [:messages, :more, :older])

    # Two would start at the result: the cut moves to the last message.
    assert {:ok, %{messages: [^last]}, _} = Session.subscribe(session, tail: 2)
    assert {:ok, %{messages: messages}, _} = Session.subscribe(session, tail: 3)
    assert messages == tl(full.messages)

    # History pages before the tail return the rest of the transcript without mutating state.
    # The page of one would start at the result: it is the group of the call.
    assert Session.history(session, tail.instance_id, last.id, limit: 1) ==
             {:ok, %{messages: [a1, r1], older: 1, next: a1.id}}

    assert Session.history(session, tail.instance_id, a1.id) ==
             {:ok, %{messages: [u], older: 0, next: nil}}

    refute_received {:helyx_event, _}
    assert {:ok, ^full, _} = Session.subscribe(session)

    # Page and tail error paths.
    assert Session.history(session, "other", u.id) == {:error, :instance_changed}
    assert Session.history(session, full.instance_id, "nope") == {:error, :unknown_message}

    for bad <- [[limit: 0], [limit: 1_001], [tail: 5]] do
      actual = Session.history(session, full.instance_id, u.id, bad)
      assert actual == {:error, :invalid_limit}, "history(#{inspect(bad)}): #{inspect(actual)}"
    end

    assert {:ok, %{messages: [_ | _]}} =
             Session.history(session, full.instance_id, last.id, limit: 1_000)

    assert Session.history(gone, full.instance_id, u.id) == {:error, :session_not_found}
    assert Session.subscribe(gone, tail: 5) == {:error, :session_not_found}
  end

  test "a tail during a turn keeps the turn and its partial", %{core: core} do
    {:ok, session} = Session.start(core, model: "test/hang")
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "hello")
    assert_receive {:helyx_event, %Event{type: :message_update}}

    {:ok, full, _} = Session.subscribe(session)
    {:ok, tail, _} = Session.subscribe(session, tail: 1)
    assert %{id: _, partial: %Message{role: :assistant}} = tail.turn
    assert tail.turn.partial == full.turn.partial
    assert {tail.seq, tail.queue, tail.messages} == {full.seq, full.queue, full.messages}
    :ok = Session.abort(session)
  end

  # The live transcript of a resume holds the interrupted result, which the
  # file does not hold, and a page serves it.
  @tag :tmp_dir
  test "a page of a resumed session holds the interrupted result of the resume",
       %{core: core, tmp_dir: dir} do
    call = %Message.ToolCall{id: "c1", name: "slow", arguments: %{}}
    {:ok, file} = SessionFile.create(core, "tailpage0000", File.cwd!(), "test/ok")
    open = %Message{role: :assistant, model: "test/ok", stop_reason: :tool_use, content: [call]}

    file
    |> SessionFile.append_message(Message.user("push"))
    |> SessionFile.append_message(open)
    |> SessionFile.append_message(Message.user("later"))

    {:ok, session, _} = Session.resume(core, sessions_dir: dir, cwd: File.cwd!())
    {:ok, tail, _} = Session.subscribe(session, tail: 1)
    assert [%{role: :user} = later] = tail.messages
    assert Message.text(later) == "later"

    {:ok, %{messages: [assistant, interrupted]}} =
      Session.history(session, tail.instance_id, later.id, limit: 2)

    assert interrupted.role == :tool_result
    assert interrupted.id == assistant.id <> ":0"
  end
end
