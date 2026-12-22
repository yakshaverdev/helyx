defmodule Helyx.Session.QueueTest do
  use ExUnit.Case, async: true

  alias Helyx.Session.Queue
  alias Helyx.Session.Queue.{Ends, Sent}

  @zero %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0}

  defp push!(queue, key, text) do
    {:ok, queue} = Queue.push(queue, key, text)
    queue
  end

  defp open?(queue), do: queue.sent != []
  defp ends(queue), do: queue.ends.items
  defp holds?(queue), do: queue.ends.wake == :off
  defp ends_queue(items), do: Enum.reduce(items, %Queue{}, &Queue.push_end(&2, &1))
  defp ans(queue, from, reply, open? \\ false), do: Queue.answer(queue, from, reply, open?)

  defp send_many(queue, entries),
    do: Enum.reduce(entries, queue, fn {r, id, item}, q -> Queue.sent(q, r, id, item) end)

  # One steer "more", sent with the request ref `from`.
  defp sent_one do
    from = make_ref()
    {Queue.sent(%Queue{}, from, "s1", "more"), from}
  end

  test "queues keep arrival order, drain steers then single follow-ups, and track empty?/1" do
    assert Queue.empty?(%Queue{})

    queue =
      %Queue{}
      |> push!(:follow_ups, "f1")
      |> push!(:steers, "s1")
      |> push!(:follow_ups, "f2")
      |> push!(:steers, "s2")

    assert Queue.counts(queue) == %{@zero | steers: 2, follow_ups: 2}
    assert {["s1", "s2"], queue} = Queue.drain(queue)
    assert {["f1"], queue} = Queue.drain(queue)
    assert {["f2"], queue} = Queue.drain(queue)
    assert {[], drained} = Queue.drain(queue)
    assert Queue.counts(drained) == @zero

    {sent, _} = sent_one()

    non_empty = [
      steers: push!(%Queue{}, :steers, "s"),
      follow_ups: push!(%Queue{}, :follow_ups, "f"),
      ends: ends_queue(["e"]),
      continue: Queue.continue(%Queue{}, "c"),
      sent: sent
    ]

    for {label, q} <- non_empty, do: refute(Queue.empty?(q), "#{label}: #{inspect(q)}")
  end

  test "each queue caps at 32 independently, including UTF-8 items and open sent steers" do
    full = Enum.reduce(1..32, %Queue{}, &push!(&2, :steers, "s#{&1}"))
    assert Queue.push(full, :steers, "s33") == {:error, :queue_full}
    refute Queue.room?(full)
    assert {:ok, queue} = Queue.push(full, :follow_ups, "f1")
    assert Queue.counts(queue) == %{@zero | steers: 32, follow_ups: 1}

    text = String.duplicate("折🚀", 1000)
    full_fu = Enum.reduce(1..32, %Queue{}, fn _, q -> push!(q, :follow_ups, text) end)
    assert Queue.push(full_fu, :follow_ups, "折") == {:error, :queue_full}

    # Sent steers count in the 32 steers until their request ends.
    {queue, from} = sent_one()
    queue = Enum.reduce(1..30, queue, &push!(&2, :steers, "s#{&1}"))
    assert Queue.room?(queue)
    queue = push!(queue, :steers, "s31")
    assert Queue.push(queue, :steers, "s32") == {:error, :queue_full}
    {queue, [{:take, "more"}]} = Queue.take(queue, "s1")
    assert Queue.push(queue, :steers, "s32") == {:error, :queue_full}
    {queue, []} = ans(queue, from, :ok)
    assert {:ok, _} = Queue.push(queue, :steers, "s32")
  end

  test "in-turn steers: ok+take, early take, rejection requeue, and unknown id/ref" do
    {q, from} = sent_one()
    {q, []} = ans(q, from, :ok)
    assert {q, [{:take, "more"}]} = Queue.take(q, "s1")
    assert {^q, []} = Queue.take(q, "s1")
    assert {q, []} = Queue.end_turn(q, "t1", true)
    refute open?(q)

    # Taken before its answer, the request stays open; a late rejection queues nothing.
    {q, from} = sent_one()
    {q, [{:take, "more"}]} = Queue.take(q, "s1")
    assert {q, []} = Queue.end_turn(q, "t1", false)
    assert open?(q)
    assert {q, []} = ans(q, from, :rejected)
    assert {open?(q), Queue.counts(q).steers} == {false, 0}

    {q, from} = sent_one()
    assert {q, []} = ans(q, from, :rejected)
    assert {["more"], _} = Queue.drain_steers(q)
    refute open?(q)

    {q, _} = sent_one()
    assert {^q, []} = Queue.take(q, "other")
    assert {^q, []} = ans(q, make_ref(), :ok)
  end

  test "turn end, abort, and provider_down settle open steers without double-noticing" do
    {q, from} = sent_one()
    {q, []} = ans(q, from, {:error, :gone})
    assert {q, [{:notice, "t1", "more"}]} = Queue.end_turn(q, "t1", true)
    refute open?(q)

    {q, from} = sent_one()
    assert {ended, []} = Queue.end_turn(q, "t1", true)
    assert open?(ended)
    assert {rej, []} = ans(ended, from, :rejected)
    assert {open?(rej), Queue.counts(rej).steers} == {false, 1}
    assert {ok_q, [{:notice, "t1", "more"}]} = ans(ended, from, :ok)
    refute open?(ok_q)
    assert {aborted, [{:notice, "t1", "more"}]} = Queue.abort(ended)
    assert {^aborted, []} = Queue.abort(aborted)
    assert {aborted, []} = ans(aborted, from, :rejected)
    assert Queue.counts(aborted).steers == 0
    assert {down, [{:notice, "t1", "more"}]} = Queue.provider_down(ended, false)
    refute open?(down)

    # Failed turn notices immediately; late :rejected and provider_down emit nothing.
    {q, from} = sent_one()
    assert {failed, [{:notice, "t1", "more"}]} = Queue.end_turn(q, "t1", false)
    assert open?(failed)
    assert {closed, []} = ans(failed, from, :rejected)
    assert {open?(closed), Queue.counts(closed).steers} == {false, 0}
    assert {down, []} = Queue.provider_down(failed, false)
    refute open?(down)
  end

  test "cross-turn steers keep turn id (#361), next turn works, and effects preserve order" do
    {q, from} = sent_one()
    {q, []} = Queue.end_turn(q, "t1", true)
    {q, _} = ans(q, from, :ok)
    next = make_ref()
    q = Queue.sent(q, next, "s2", "again")
    assert {q, []} = ans(q, next, :ok)
    assert {_, [{:take, "again"}]} = Queue.take(q, "s2")

    # The next turn does not wait for the answers of an ended turn (#361).
    {q, from} = sent_one()
    {q, []} = Queue.end_turn(q, "t1", true)
    q = Queue.sent(q, make_ref(), "s2", "again")
    assert {q, [{:notice, "t1", "more"}]} = ans(q, from, :ok)
    assert {q, [{:notice, "t2", "again"}]} = Queue.end_turn(q, "t2", false)
    assert [%Sent{id: "s2", item: {:steer, "again"}, status: :resolved}] = q.sent

    ordered = send_many(%Queue{}, [{make_ref(), "s1", "one"}, {make_ref(), "s2", "two"}])

    assert {_, [{:notice, "t1", "one"}, {:notice, "t1", "two"}]} =
             Queue.end_turn(ordered, "t1", false)
  end

  test "queued texts drop steers-first on abort/fail, append rejections, survive down" do
    {base, from} = sent_one()
    queued = base |> push!(:follow_ups, "f") |> push!(:steers, "s")

    assert {aborted, [{:notice, "t1", "more"}, {:dropped, ["s", "f"]}]} =
             Queue.end_turn(queued, "t1", false)

    assert Queue.counts(aborted) == @zero
    assert {_, [{:dropped, ["s", "f"]}]} = Queue.abort(queued)
    assert {down, []} = Queue.provider_down(queued, false)
    assert {open?(down), Queue.counts(down)} == {false, %{@zero | steers: 1, follow_ups: 1}}

    {rej, []} = base |> push!(:steers, "s") |> ans(from, :rejected)
    assert {_, [{:dropped, ["s", "more", "f"]}]} = rej |> push!(:follow_ups, "f") |> Queue.abort()
  end

  test "background ends: hold/wake lifecycle, running/held/waiting counts, and steer cap" do
    q = %Queue{} |> Queue.push_end("e1") |> push!(:steers, "s1")
    assert {Queue.wake?(q), Queue.counts(q).held, Queue.counts(q).waiting} == {true, 0, 1}

    {held, [{:dropped, ["s1"]}]} = Queue.abort(q)
    assert {ends(held), Queue.counts(held).held, Queue.counts(held).waiting} == {["e1"], 1, 0}
    held2 = Queue.push_end(held, "e2")
    assert {Queue.counts(held2).held, Queue.wake?(held2)} == {2, false}

    opened = Queue.open(held)
    assert %{held: 0, waiting: 1} = Queue.counts(opened)
    {failed, _} = Queue.end_turn(opened, "t1", false)
    assert {Queue.wake?(failed), Queue.wake?(Queue.open(failed))} == {false, true}
    assert {["e1"], %Queue{ends: %Ends{items: []}}} = Queue.drain_ends(failed)

    run = %Queue{} |> Queue.started() |> Queue.started()
    assert %{running: 2, waiting: 0} = Queue.counts(run)
    run = Queue.ended(run, "e1")
    assert {ends(run), Queue.counts(run).running, Queue.counts(run).waiting} == {["e1"], 1, 1}
    assert_raise FunctionClauseError, fn -> Queue.ended(%Queue{}, "e2") end

    assert {"e1", %Queue{ends: %Ends{items: []}}} = Queue.next_end(ends_queue(["e1"]))
    assert Queue.next_end(%Queue{}) == nil
    full = Enum.reduce(1..32, ends_queue(["e1"]), &push!(&2, :steers, "s#{&1}"))
    assert Queue.next_end(full) == nil
  end

  test "background ends: sent rejections close gate; untaken ends hold unless open (#587)" do
    from = make_ref()
    sent = Queue.sent(%Queue{}, from, "id", {:end, "e1"})
    assert {rej, []} = ans(sent, from, :rejected)
    assert %Queue{ends: %Ends{items: ["e1"], steer: :closed}, steers: [], sent: []} = rej
    # As a rejected steer, it waits for the next turn, and so do the others.
    assert Queue.next_end(Queue.push_end(rej, "e2")) == nil
    assert {"e1", _} = Queue.next_end(Queue.open(rej))
    assert {_, [{:take, {:end, "e1"}}]} = Queue.take(sent, "id")

    {answered, late} = {make_ref(), make_ref()}
    entries = [{answered, "a", {:end, "e1"}}, {late, "b", {:end, "e2"}}]
    {q, []} = ends_queue(["e0"]) |> send_many(entries) |> ans(answered, {:error, :lost})
    assert {q, []} = Queue.end_turn(q, "t1", true)
    assert {ends(q), holds?(q)} == {["e1", "e0"], true}

    for reply <- [:ok, {:error, :lost}] do
      assert {back, []} = ans(q, late, reply)
      assert {ends(back), back.sent, holds?(back)} == {["e2", "e1", "e0"], [], true}
      # Held, it wakes nothing, but an open submitted turn still sends it.
      refute Queue.wake?(back)
      assert {"e2", _} = Queue.next_end(back)
    end

    # #587: open turn delivers the end, so a hold would outlast it and block future wakes.
    {late2, sent2} = {make_ref(), make_ref()}
    q2 = send_many(%Queue{}, [{late2, "a", {:end, "e1"}}, {sent2, "b", {:end, "e2"}}])
    {q2, []} = Queue.end_turn(q2, "t1", true)
    assert {back, []} = ans(Queue.open(q2), late2, :ok, true)
    assert {ends(back), back.ends.wake} == {["e1"], :on}

    for {open?, wake} <- [{true, :on}, {false, :off}] do
      assert {down, []} = Queue.provider_down(back, open?)
      assert {ends(down), down.ends.wake} == {["e2", "e1"], wake}, "down open?=#{open?}"
    end

    assert {held, []} = ans(back, sent2, :ok)
    assert {ends(held), holds?(held)} == {["e2", "e1"], true}
  end

  test "background ends: abort, failed turn, and provider_down return every untaken end" do
    {open, answered, ended, taken} = {make_ref(), make_ref(), make_ref(), make_ref()}

    entries = [
      {open, "a", {:end, "e1"}},
      {answered, "b", {:end, "e2"}},
      {taken, "d", {:end, "e4"}},
      {make_ref(), "s", "steer"}
    ]

    {queue, []} = ends_queue(["e0"]) |> send_many(entries) |> ans(answered, :ok)
    {queue, [{:take, {:end, "e4"}}]} = Queue.take(queue, "d")

    after_turn = send_many(%Queue{}, [{ended, "c", {:end, "e3"}}, {make_ref(), "s", "steer"}])
    {after_turn, []} = Queue.end_turn(after_turn, "t0", true)

    assert {aborted, [{:notice, "t1", "steer"}]} = Queue.end_turn(queue, "t1", false)
    assert {ends(aborted), holds?(aborted)} == {["e1", "e2", "e0"], true}
    # A late answer of a given-back end only ends its request.
    assert {late_done, []} = ans(aborted, open, :rejected)
    assert ends(late_done) == ["e1", "e2", "e0"]

    assert {aborted_after, [{:notice, "t0", "steer"}]} = Queue.abort(after_turn)
    assert ends(aborted_after) == ["e3"]

    assert {down, []} = Queue.provider_down(queue, false)
    assert {ends(down), down.sent, holds?(down)} == {["e1", "e2", "e0"], [], true}
    assert {%Queue{ends: %Ends{wake: :on}}, []} = Queue.provider_down(%Queue{}, false)
  end
end
