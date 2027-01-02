defmodule Helyx.Session.ToolActivationTest do
  # Deferred tools and their activation: `Helyx.Tool.deferred/2`,
  # `activate/1`, the caps of the activated list, the `tools_change` entry
  # and event, and the resume.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase, only: [start_core: 2, stop_session: 2]
  import Helyx.Test.SourceCase

  alias Helyx.Session
  alias Helyx.Test.Source
  alias Helyx.Test.Tool.InCall

  @plugins [Helyx.Test.Provider, InCall, Source]

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = start_core(@plugins, sessions_dir: dir)
    observe(core)
    %{core: core}
  end

  defp attach(session) do
    id = session.id
    assert_receive {:source_up, src, %{session_id: ^id}}
    {:ok, snapshot, ref} = Session.subscribe(session)
    {session, src, snapshot, ref}
  end

  defp start(core, opts \\ []) do
    {:ok, session} = Session.start(core, [model: "test/call.in_call"] ++ opts)
    {session, src, _snapshot, ref} = attach(session)
    {session, src, ref}
  end

  defp restart(core, dir, session, ref) do
    Process.demonitor(ref, [:flush])
    :ok = Helyx.Sessions.stop(session)
    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, id: session.id)
    attach(resumed)
  end

  defp stop(session, ref) do
    Process.demonitor(ref, [:flush])
    stop_session(session, &GenServer.stop/1)
  end

  # Runs `fun` in a tool call of a turn; gives its result and the events of the turn.
  defp in_call(session, fun) do
    InCall.put(session.id, fun)
    :ok = Session.prompt(session, "go")
    events = collect_until(:turn_end)
    assert_receive {:in_call, result}
    {result, events}
  end

  defp activate(session, names) do
    {activated, events} = in_call(session, fn -> Helyx.Tool.activate(names) end)
    {activated, Enum.filter(events, &(&1.type == :tools_change))}
  end

  defp deferred_view(session, version, wait_ms),
    do: elem(in_call(session, fn -> Helyx.Tool.deferred(version, wait_ms) end), 0)

  # The names of the tools of a provider call.
  defp context_tools(session) do
    :ok = Session.set_model(session, "test/tools")
    names = turn_text(session)
    :ok = Session.set_model(session, "test/call.in_call")
    names
  end

  defp names(prefix, range), do: for(n <- range, do: "#{prefix}#{n}")

  defp put_deferred(src, list, bytes \\ 0),
    do: put(src, "g", Enum.map(list, &deferred(&1, bytes)))

  defp spec_bytes(entry) do
    {:ok, bytes} = Helyx.Message.encoded_size(Map.take(entry, [:name, :description, :parameters]))
    bytes
  end

  defp raises?(exception, fun) do
    fun.()
    false
  rescue
    e -> e.__struct__ == exception
  end

  test "deferred tools reach context on activation, emit events, and re-rank", %{core: core} do
    {session, src, _ref} = start(core)
    entries = Enum.map(~w(g__a g__b g__c g__d), &deferred/1) ++ [entry("g__direct")]
    assert :ok = put(src, "g", entries)
    assert context_tools(session) == "in_call,g__direct"

    {["g__b"], events} =
      in_call(session, fn -> Helyx.Tool.activate(["g__b", "nope", "g__direct", "in_call"]) end)

    [%{turn_id: turn_id}] = Enum.filter(events, &(&1.type == :turn_start))
    assert [event] = Enum.filter(events, &(&1.type == :tools_change))
    assert event.data == %{activated: ["g__b"]} and event.turn_id == turn_id

    # Activated deferred tools append after fixed and direct tools so activation preserves the tool prefix.
    assert context_tools(session) == "in_call,g__direct,g__b"

    # No change, no entry and no event; re-activating updates eviction rank without shifting wire order.
    assert {["g__b"], []} = activate(session, ["g__b", "nope"])
    assert {["g__c", "g__b", "g__a"], [_]} = activate(session, ~w(g__a g__b g__c))
    assert context_tools(session) == "in_call,g__direct,g__b,g__c,g__a"
    assert {["g__c", "g__a", "g__d", "g__b"], [_]} = activate(session, ~w(g__b g__d))
    assert context_tools(session) == "in_call,g__direct,g__b,g__c,g__a,g__d"
  end

  test "activation caps at 32 names and 65,536 spec bytes, evicting oldest", %{core: core} do
    # At 32 names, one call keeps its best 32; later calls evict oldest lowest-ranked first.
    {session, src, ref} = start(core)
    assert :ok = put_deferred(src, names("n", 1..40))
    assert {activated, _} = activate(session, names("n", 1..40))
    assert activated == Enum.reverse(names("n", 1..32))
    assert {activated, _} = activate(session, names("n", 33..40))
    assert activated == Enum.reverse(names("n", 1..24)) ++ Enum.reverse(names("n", 33..40))
    stop(session, ref)

    # One call over 65,536 bytes of specs keeps its best matches.
    {session, src, ref} = start(core)
    big = names("e", 1..5)
    assert :ok = put_deferred(src, big, 15_900)
    assert {["e4", "e3", "e2", "e1"], [_event]} = activate(session, big)
    stop(session, ref)

    # Past 65,536 bytes across calls, the older call leaves first.
    {session, src, ref} = start(core)
    assert :ok = put_deferred(src, names("a", 1..2) ++ names("b", 1..3), 15_900)
    assert {["a2", "a1"], _} = activate(session, ["a1", "a2"])
    assert {["a1", "b3", "b2", "b1"], _} = activate(session, ["b1", "b2", "b3"])
    stop(session, ref)

    # Four specs of 16,384 bytes each make exactly 65,536; one byte more on put drops oldest.
    {session, src, ref} = start(core)
    pad = 16_384 - spec_bytes(deferred("a1", 0))
    three = for name <- names("a", 1..3), do: deferred(name, pad)
    four = three ++ [deferred("a4", pad)]
    assert :ok = put(src, "g", four)
    assert Enum.sum(Enum.map(four, &spec_bytes/1)) == 65_536
    assert {["a4", "a3", "a2", "a1"], _} = activate(session, names("a", 1..4))
    over = three ++ [deferred("a4", pad + 1)]
    assert :ok = in_source(src, fn -> Helyx.Tool.put_tools("g", {:ok, over}) end)
    assert_receive {:helyx_event, %Helyx.Event{type: :tools_change, turn_id: nil, data: data}}
    assert data == %{activated: ["a3", "a2", "a1"]}
    stop(session, ref)
  end

  @tag :tmp_dir
  test "resume restores order, caps on larger put, and persists capped list", %{
    core: core,
    tmp_dir: dir
  } do
    {session, src, ref} = start(core, sessions_dir: dir)
    small = names("r", 1..5)
    assert :ok = put_deferred(src, small)
    assert {["r3", "r1", "r5", "r4", "r2"], _} = activate(session, ~w(r2 r4 r5 r1 r3))

    # Re-activating `r1` promotes it in eviction order while preserving presentation order across resume.
    assert {["r3", "r5", "r4", "r2", "r1"], _} = activate(session, ["r1"])
    assert context_tools(session) == "in_call,r3,r1,r5,r4,r2"

    {resumed, src, snapshot, ref2} = restart(core, dir, session, ref)
    assert snapshot.activated == ["r3", "r5", "r4", "r2", "r1"]
    # Not registered yet: the names stay, and no provider call has them.
    assert context_tools(resumed) == "in_call"

    # The group lists them again, larger: in the context, and over the cap
    # the oldest leaves, with a tools_change of no turn, persisted on disk.
    assert :ok = put_deferred(src, small, 15_900)
    assert_receive {:helyx_event, %Helyx.Event{type: :tools_change, turn_id: nil, data: data}}
    assert data == %{activated: ["r5", "r4", "r2", "r1"]}
    assert context_tools(resumed) == "in_call,r1,r5,r4,r2"
    {resumed2, src2, snapshot2, _ref3} = restart(core, dir, resumed, ref2)
    assert snapshot2.activated == ["r5", "r4", "r2", "r1"]
    assert :ok = put_deferred(src2, small, 15_900)
    assert context_tools(resumed2) == "in_call,r1,r5,r4,r2"
  end

  test "deferred/2 reports pending, timeout, wait, behind, and source-down", %{core: core} do
    {session, src, _ref} = start(core)
    expected = %{version: 0, entries: [], activated: [], groups: [], pending: [inspect(Source)]}
    assert deferred_view(session, nil, 30_000) == expected

    # Timeout returns the state as it is.
    {:ok, ["g"]} = in_source(src, fn -> Helyx.Tool.announce(["g"]) end)
    view = deferred_view(session, 1, 100)
    assert %{version: 1, groups: [%{group: "g", state: :starting}]} = view

    # Waits for the next change.
    test = self()

    InCall.put(session.id, fn ->
      %{version: version} = Helyx.Tool.deferred(nil, 0)
      send(test, {:waiting, version})
      Helyx.Tool.deferred(version, 30_000)
    end)

    :ok = Session.prompt(session, "go")
    assert_receive {:waiting, 1}
    refute_received {:in_call, _}
    :ok = in_source(src, fn -> Helyx.Tool.put_tools("g", {:ok, [deferred("g__a")]}) end)
    assert_receive {:in_call, %{version: 2, entries: [%{name: "g__a"}]}}
    collect_until(:turn_end)

    # Answers at once when its version is behind; source death bumps version.
    view = deferred_view(session, 0, 30_000)
    assert %{version: 2, pending: [], groups: [%{group: "g", state: :ready, tools: 1}]} = view
    assert [%{name: "g__a", group: "g", description: "d"}] = view.entries

    Process.exit(src, :kill)
    assert notice() =~ "tool group g ended"
    assert %{version: 3, groups: [], pending: []} = deferred_view(session, nil, 0)
  end

  test "deferred/2 and activate/1 validate caller context and arguments", %{core: core} do
    assert_raise ArgumentError, fn -> Helyx.Tool.deferred(nil, 0) end
    assert_raise ArgumentError, fn -> Helyx.Tool.activate(["a"]) end

    {session, src, _ref} = start(core)
    assert :ok = put_deferred(src, ["g__a"])
    bad_lists = ["a", ["a" | "b"], [:a], [1], nil, ["g__a" | names("x", 1..1_024)]]
    {results, _events} = in_call(session, fn -> check_bad_inputs(bad_lists) end)
    for {x, ok?} <- results, do: assert(ok? == true, "#{inspect(x)} did not raise")
    assert {["g__a"], _} = activate(session, ["g__a" | names("x", 1..1_023)])
  end

  defp check_bad_inputs(bad_lists) do
    bad = for x <- bad_lists, do: {x, raises?(ArgumentError, fn -> Helyx.Tool.activate(x) end)}
    [{:neg_wait, raises?(FunctionClauseError, fn -> Helyx.Tool.deferred(nil, -1) end)} | bad]
  end

  test "an activation of a background run has no turn", %{core: core} do
    {session, src, _ref} = start(core)
    assert :ok = put_deferred(src, ["g__a"])
    test = self()

    InCall.put(session.id, fn ->
      {:ok, _place} = Helyx.Tool.background()
      :ok = Helyx.Tool.started("running")
      send(test, {:run, self()})
      receive do: (:go -> Helyx.Tool.activate(["g__a"]))
    end)

    :ok = Session.prompt(session, "go")
    collect_until(:turn_end)
    assert_receive {:run, run}

    # The run activates while a later turn runs: the event has no turn.
    InCall.put(session.id, fn ->
      send(test, {:call, self()})
      receive(do: (:done -> :done))
    end)

    :ok = Session.prompt(session, "again")
    assert_receive {:helyx_event, %Helyx.Event{type: :turn_start, turn_id: later}}
    assert_receive {:call, call}
    send(run, :go)
    assert_receive {:helyx_event, %Helyx.Event{type: :tools_change, turn_id: turn_id, data: data}}
    assert data == %{activated: ["g__a"]} and turn_id == nil and not is_nil(later)

    # The end of the run joins this turn and calls the tool again.
    InCall.put(session.id, fn -> :again end)
    send(call, :done)
    collect_until(:turn_end)
  end

  test "deferred/2 caps wait at 30,000 ms and drops dead waiters from cap", %{core: core} do
    {session, src, _ref} = start(core)
    {:ok, ["g"]} = in_source(src, fn -> Helyx.Tool.announce(["g"]) end)

    # 33 calls wait, and each turn is aborted: their waiters stay until
    # their timers, but are dead.
    for _n <- 1..33 do
      InCall.put(session.id, fn -> Helyx.Tool.deferred(1, 30_000) end)
      :ok = Session.prompt(session, "go")
      wait_for_live_waiter(session)
      :ok = Session.abort(session)
      collect_until(:turn_end)
    end

    # A new call still waits for the next change, capped at 30,000 ms.
    test = self()

    InCall.put(session.id, fn ->
      send(test, :waiting)
      Helyx.Tool.deferred(1, 10_000_000)
    end)

    :ok = Session.prompt(session, "go")
    assert_receive :waiting
    {_from, timer} = wait_for_live_waiter(session)
    assert :erlang.read_timer(timer) <= 30_000
    refute_received {:in_call, _}
    :ok = in_source(src, fn -> Helyx.Tool.put_tools("g", :starting) end)
    assert_receive {:in_call, %{version: 2}}
    collect_until(:turn_end)
  end

  # A waiter of the session whose caller runs.
  defp wait_for_live_waiter(session) do
    waiters = :sys.get_state(Session.pid(session)).registry.waiters
    live = Enum.find_value(waiters, fn {_, {{p, _}, _} = w} -> Process.alive?(p) && w end)

    if live do
      live
    else
      Process.sleep(5)
      wait_for_live_waiter(session)
    end
  end
end
