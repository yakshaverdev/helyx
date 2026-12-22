defmodule Helyx.Session.BackgroundDeliveryTest do
  # The end of a background run reaches the session as a user message: a
  # turn of its own while idle, a steer in a turn, held after an abort,
  # lost at a resume (docs/features/background-bash.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Message, Session}
  alias Helyx.Session.Background
  alias Helyx.Test.{Connected, Gate}

  @done {:done, %{stop_reason: :end_turn, usage: nil}}
  @plugins [Helyx.Test.Provider, Connected, Gate, Helyx.Test.Tool.Background]

  # The test process holds the name of a gate, so a proxy holds the name
  # of the controller of `Helyx.Test.Connected` and forwards its messages.
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = start_core(@plugins, sessions_dir: dir)
    test = self()
    proxy = spawn_link(fn -> forward(test) end)
    Process.register(proxy, Connected.controller(core))
    %{core: core, gate: Gate.open()}
  end

  defp forward(pid) do
    receive do: (message -> send(pid, message))
    forward(pid)
  end

  # Starts a "bg.<gate>" session whose first turn launches a background run and ends.
  defp started(core, gate, opts \\ []) do
    {:ok, session} = Session.start(core, [model: "test/bg." <> gate] ++ opts)
    {:ok, %{queue: %{running: 0}}, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "hello")
    assert_receive {:waiting, run}
    events = collect_until(:turn_end)
    assert final_text(events) == "hello"
    [answer] = for %{type: :tool_execution_end, data: %{message: m}} <- events, do: m
    refute answer.is_error
    rx = ~r/\A<background id="(\S+)" status="started">\nstarted (\S+)\n/
    [_, id, path] = Regex.run(rx, Message.text(answer))
    %{session: session, run: run, id: id, path: path, ref: ref, events: events}
  end

  defp start_in_turn(core, gate, model) do
    bg = started(core, gate)
    target = if model == :gate, do: "test/gate." <> gate, else: model
    :ok = Session.set_model(bg.session, target)
    :ok = Session.prompt(bg.session, "two")

    if model == :gate do
      assert_receive {:waiting, stream}
      Map.put(bg, :stream, stream)
    else
      assert_receive {:conn, :turn, proc, {:turn, turn_id, _}}
      collect_until(:message_update)
      Map.merge(bg, %{proc: proc, turn_id: turn_id})
    end
  end

  defp close_session(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  defp done(id), do: Message.text(Background.end_message(id, {:ok, "done"}))
  defp queue(session), do: snapshot(session).queue
  defp compact_done(id), do: {:batch, [{:event, id, {:compaction, 300, 40}}, {:event, id, @done}]}

  defp counts(running, held, waiting),
    do: %{steers: 0, follow_ups: 0, running: running, held: held, waiting: waiting}

  defp user_origins(events),
    do: for(%{type: :message_end, data: %{message: %{role: :user} = m}} <- events, do: m.origin)

  defp with_trace(pid, fun) do
    :erlang.trace(pid, true, [:receive])

    try do
      fun.(pid)
    after
      :erlang.trace(pid, false, [:receive])
    end
  end

  # Traces the `taken/2` cast to the session's hands while running `fun`.
  defp trace_taken(session, id, fun) do
    with_trace(:sys.get_state(Session.pid(session)).hands, fn hands ->
      result = fun.()
      assert_receive {:trace, ^hands, :receive, {:"$gen_cast", {:taken, ^id}}}
      result
    end)
  end

  # Sends :go to the run and returns queue counts once the session handles its end.
  defp finish(session, run) do
    with_trace(Session.pid(session), fn pid ->
      send(run, :go)
      assert_receive {:trace, ^pid, :receive, {:background_end, _text}}
    end)

    queue(session)
  end

  defp steer_run(session, run, reply) do
    with_trace(Session.pid(session), fn pid ->
      send(run, :go)
      assert_receive {:trace, ^pid, :receive, {:provider_reply, _, :steer, ^reply}}
    end)
  end

  defp run_compact(session, reply_fn) do
    :ok = Session.compact(session)
    assert_receive {:conn, :compact, proc, {:compact, cid, _}}
    reply_fn.(proc, cid)
    List.last(collect_until(:turn_end)).data
  end

  defp finish_conn_turn(expected_last) do
    assert_receive {:conn, :turn, next, {:turn, next_id, context}}
    assert Message.text(List.last(context.messages)) == expected_last
    send(next, {:finish, next_id})
    collect_until(:turn_end)
  end

  # Opens each gate of the turn and collects its events until `turn_end`.
  defp drive(events) do
    receive do
      {:waiting, stream} ->
        send(stream, :go)
        drive(events)

      {:helyx_event, %Event{type: :turn_end} = e} ->
        Enum.reverse([e | events])

      {:helyx_event, e} ->
        drive([e | events])
    after
      wait_ms() -> flunk("no turn_end")
    end
  end

  defp unconfirm_steer(:provider_down, s, proc, tid) do
    assert_receive {:held, _from}
    send(proc, {:finish, tid})
    collect_until(:turn_end)
    refute_received {:helyx_event, %Event{type: :turn_start}}

    with_trace(Session.pid(s), fn pid ->
      send(proc, :stop)
      assert_receive {:trace, ^pid, :receive, {:provider_down, ^proc, _reason}}
    end)
  end

  # #587: a compaction takes no end, so a late steer answer during compaction holds.
  defp unconfirm_steer(:late_in_compaction, s, proc, tid) do
    assert_receive {:held, from}
    send(proc, {:finish, tid})
    collect_until(:turn_end)

    outcome =
      run_compact(s, fn ^proc, cid ->
        send(proc, {:answer, from, :ok})
        send(proc, compact_done(cid))
      end)

    assert outcome == %{outcome: :done}
  end

  # Steer error with no user_message goes back held with no steer_unconfirmed notice.
  defp unconfirm_steer(:steer_error, _s, proc, tid) do
    send(proc, {:finish, tid})
    refute Enum.any?(collect_until(:turn_end), &(&1.type == :steer_unconfirmed))
  end

  # #591: a run counts as running from its start answer to its end; its end
  # then waits until the turn that it opens takes it.
  test "idle end opens a turn, tracks counts, and counts down on crash",
       %{core: core, gate: gate} do
    %{session: s, run: run, id: id, ref: ref, events: start_events} = started(core, gate)
    assert queue_counts(start_events) == [counts(1, 0, 0)]
    assert queue(s) == counts(1, 0, 0)

    send(run, :go)
    events = collect_until(:turn_end)
    assert [:queue_update, :turn_start | _] = Enum.map(events, & &1.type)
    assert queue_counts(events) == [counts(0, 0, 1), counts(0, 0, 0)]
    assert user_texts(events) == [done(id)]
    assert final_text(events) == "hello|" <> done(id)
    # The end is marked by its origin, not by its text (#649).
    assert [%{kind: :background, id: ^id}] = user_origins(events)
    close_session(s, ref)

    %{run: run} = started(core, gate)
    Process.exit(run, :kill)
    assert queue_counts(collect_until(:turn_end)) == [counts(0, 0, 1), counts(0, 0, 0)]
  end

  # #595, ADR 0014 invariant 4: an abort revokes the lease of the turn's
  # background runs. The run ends, and its end joins no later turn.
  test "abort revokes the turn's background run and leaves no end for later turns",
       %{core: core, gate: gate} do
    {:ok, s} = Session.start(core, model: "conn/tools")
    {:ok, _, _} = Session.subscribe(s)
    :ok = Session.prompt(s, "hello")
    assert_receive {:conn, :turn, proc, {:turn, turn_id, _}}
    # The call starts while the turn is open: the provider does not end it.
    send(proc, {:tool_request, turn_id, "bg", "background", %{"gate" => gate}})
    assert_receive {:waiting, run}
    assert_receive {:conn, :tool_result, ^proc, {:tool_result, _, "bg", {:ok, start}}}
    [_, id] = Regex.run(~r/\A<background id="(\S+)"/, start)
    assert queue(s) == counts(1, 0, 0)

    ref = Process.monitor(run)
    :ok = Session.abort(s)
    assert_receive {:DOWN, ^ref, :process, ^run, _reason}
    events = collect_until(:turn_end)
    refute Enum.any?(messages(events), &match?(%{origin: %{id: ^id}}, &1))
    # The run's count went with it, so no client sees a run that is gone.
    assert queue(s) == counts(0, 0, 0)
    :ok = Session.prompt(s, "next")
    assert user_texts(finish_conn_turn("next")) == ["next"]
  end

  # #587, #591: a held end keeps its place among the 16 until a turn takes it,
  # and is reported in queue_update and the snapshot so print mode does not wait.
  test "hold after abort or compaction: ends wait without waking and join next turn",
       %{core: core, gate: gate} do
    held = counts(0, 1, 0)

    assert_held = fn s, run, label ->
      actual = finish(s, run)
      assert actual == held, "#{label}: expected held queue, got #{inspect(actual)}"
      assert_receive {:helyx_event, %Event{type: :queue_update, data: ^held}}
      refute_received {:helyx_event, %Event{type: :turn_start}}
    end

    %{session: s, run: run, id: id, ref: ref} = started(core, gate)
    :ok = Session.abort(s)
    assert_held.(s, run, :after_abort)

    events =
      trace_taken(s, id, fn ->
        :ok = Session.prompt(s, "next")
        collect_until(:turn_end)
      end)

    assert Enum.count(events, &(&1.type == :turn_start)) == 1
    assert user_texts(events) == ["next", done(id)]
    assert queue_counts(events) == [counts(0, 0, 1), counts(0, 0, 0)]
    close_session(s, ref)

    # A compaction does not end an existing hold; a failed compaction sets it.
    for {label, abort?, reply_fn, expected_outcome} <- [
          {:keeps_hold, true, &compact_done/1, :done},
          {:failed_sets_hold, false, &{:event, &1, @done}, :error}
        ] do
      %{session: s, run: run, ref: ref} = started(core, gate)
      if abort?, do: :ok = Session.abort(s)
      :ok = Session.set_model(s, "conn/hang")
      outcome = run_compact(s, &send(&1, reply_fn.(&2)))

      assert outcome.outcome == expected_outcome,
             "#{label}: expected #{expected_outcome}, got #{inspect(outcome)}"

      assert_held.(s, run, label)
      close_session(s, ref)
    end
  end

  test "an end during a turn steers the provider, waiting if steer slots are full",
       %{core: core, gate: gate} do
    %{session: s, run: run, id: id, ref: ref, stream: stream} = start_in_turn(core, gate, :gate)
    steer_run(s, run, :ok)
    # #591: the sent end counts as waiting until its user_message.
    assert queue(s) == counts(0, 0, 1)

    events =
      trace_taken(s, id, fn ->
        send(stream, :go)
        assert_receive {:waiting, stream}
        send(stream, :go)
        collect_until(:turn_end)
      end)

    assert Enum.count(events, &(&1.type == :turn_start)) == 1
    assert user_texts(events) == ["two", done(id)]
    assert [%{kind: :user}, %{kind: :background, id: ^id}] = user_origins(events)
    close_session(s, ref)

    # An end that waits for steer room goes in the same turn once a steer frees its place.
    %{session: s, run: run, id: id, stream: stream} = start_in_turn(core, gate, :gate)

    with_trace(Session.pid(s), fn pid ->
      for n <- 1..32, do: :ok = Session.steer(s, "s#{n}")

      for _ <- 1..32,
          do: assert_receive({:trace, ^pid, :receive, {:provider_reply, _, :steer, :ok}})
    end)

    assert finish(s, run) == counts(0, 0, 1)
    send(stream, :go)
    assert List.last(user_texts(drive([]))) == done(id)
  end

  test "a rejected steer end waits for the next turn and is not re-sent in its turn",
       %{core: core, gate: gate} do
    %{session: s, run: run, id: id, proc: proc, turn_id: tid} =
      start_in_turn(core, gate, "conn/steer_reject")

    steer_run(s, run, :rejected)
    assert queue(s) == counts(0, 0, 1)
    assert_receive {:conn, :steer, ^proc, _request}
    refute_received {:conn, :steer, _, _}
    send(proc, {:finish, tid})
    collect_until(:turn_end)
    finish_conn_turn(done(id))
  end

  test "unconfirmed steer ends return held without waking and join the next prompt",
       %{core: core, gate: gate} do
    for {label, model} <- [
          {:provider_down, "conn/steer_hold"},
          {:late_in_compaction, "conn/steer_hold"},
          {:steer_error, "conn/steer_error"}
        ] do
      %{session: s, run: run, id: id, ref: ref, proc: proc, turn_id: tid} =
        start_in_turn(core, gate, model)

      finish(s, run)
      unconfirm_steer(label, s, proc, tid)
      ended = done(id)
      actual = queue(s)
      assert actual == counts(0, 1, 0), "#{label}: expected held queue, got #{inspect(actual)}"
      refute_received {:helyx_event, %Event{type: :turn_start}}
      :ok = Session.prompt(s, "three")
      assert user_texts(finish_conn_turn(ended)) == ["three", ended]
      close_session(s, ref)
    end
  end

  # #587: the turn that prepares takes the given-back end, so no hold outlasts it.
  test "an end given back by an old provider while a turn prepares joins without holding",
       %{core: core, gate: gate} do
    %{session: s, run: run, id: id, proc: old, turn_id: tid} =
      start_in_turn(core, gate, "conn/steer_hold")

    finish(s, run)
    assert_receive {:held, _from}
    :ok = Session.follow_up(s, "three")
    pid = Session.pid(s)
    :erlang.suspend_process(pid)
    send(old, {:finish, tid})
    send(old, :stop)
    # Before its `:DOWN` of `old`, the session could send the next turn to it.
    await_down(pid, old, "the session to get the end of the old process")
    :erlang.resume_process(pid)
    collect_until(:turn_end)
    assert user_texts(finish_conn_turn(done(id))) == ["three", done(id)]
    assert queue(s) == counts(0, 0, 0)
  end

  @tag :tmp_dir
  test "stop deletes the 0o700 background folder and resume gives live runs a held lost end",
       %{core: core, gate: gate, tmp_dir: dir} do
    %{session: s, id: id, path: path, ref: ref} = started(core, gate, sessions_dir: dir)
    bg_dir = Path.dirname(path)
    assert File.dir?(bg_dir)
    assert %File.Stat{mode: mode} = File.stat!(bg_dir)
    assert Bitwise.band(mode, 0o777) == 0o700
    close_session(s, ref)
    refute File.exists?(bg_dir)

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir)
    # #591: a lost run is not live, so it does not count as running.
    assert {:ok, %{queue: queue}, resumed_ref} = Session.subscribe(resumed)
    assert queue == counts(0, 1, 0)
    :ok = Session.prompt(resumed, "again")
    events = collect_until(:turn_end)
    assert Enum.count(events, &(&1.type == :turn_start)) == 1
    assert ["again", lost] = user_texts(events)
    assert String.starts_with?(lost, ~s(<background id="#{id}" status="lost">\n))

    # Once it joined a turn, the lost end is a user message of the file.
    close_session(resumed, resumed_ref)
    {:ok, again, _} = Session.resume(core, sessions_dir: dir)
    assert Background.lost(snapshot(again).messages) == []
  end
end
