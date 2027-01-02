defmodule Helyx.Session.ProviderProcessToolsTest do
  # Helyx tool calls during a connected turn: tool queueing, concurrency, and
  # turn cleanup on abort, crash, and normal end.
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase, only: [start_core: 1]

  alias Helyx.{Event, Session}
  alias Helyx.Test.{Connected, PrepareContext, Tool}

  defmodule NestedPair do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "nested_pair"
    @impl true
    def description, do: "queues two serial slow calls"
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(%{"gate" => gate}, _cwd) do
      r1 = Helyx.Tool.start_call("slow", %{"gate" => gate, "text" => "n1"})
      r2 = Helyx.Tool.start_call("slow", %{"gate" => gate, "text" => "n2"})
      res1 = receive do: ({^r1, res} -> res)
      res2 = receive do: ({^r2, res} -> res)
      {:ok, inspect({res1, res2})}
    end
  end

  @plugins [
    Connected,
    PrepareContext,
    Tool.Upcase,
    Tool.Slow,
    Tool.Together,
    Tool.Background,
    Tool.Hold,
    NestedPair
  ]

  setup do
    core = start_core(@plugins)
    Process.register(self(), Connected.controller(core))
    {:ok, session} = Session.start(core, model: "conn/tools")
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    assert_receive {:conn, :turn, proc, {:turn, turn_id, _context}}
    %{core: core, session: session, proc: proc, turn_id: turn_id}
  end

  defp request(%{proc: proc, turn_id: turn_id}, id, name, args),
    do: send(proc, {:tool_request, turn_id, id, name, args})

  defp slow(ctx, id, ms \\ 60_000), do: request(ctx, id, "slow", %{"ms" => ms, "text" => id})

  defp together(ctx, id, gate, args \\ %{}),
    do: request(ctx, id, "together", Map.merge(%{"gate" => gate, "text" => id}, args))

  # The run pids of `n` calls that wait at their gate, all at once.
  defp waiting(n) do
    for _ <- 1..n do
      assert_receive {:waiting, run}
      run
    end
  end

  # The running and waiting call ids of the session's queue, after syncing.
  defp queue(%{session: session} = ctx) do
    sync(ctx)
    %{running: r, waiting: w} = :sys.get_state(Session.pid(session)).phase.turn.tool_queue
    {Enum.sort(Map.keys(r)), Enum.map(w, &elem(&1, 0).id)}
  end

  # The provider's requests, in order, until one of `last`.
  defp requests_until(%{proc: proc}, last), do: requests_until(proc, last, [])

  defp requests_until(proc, last, acc) do
    receive do
      {:conn, ^last, ^proc, req} -> Enum.reverse([req | acc])
      {:conn, _kind, ^proc, req} -> requests_until(proc, last, [req | acc])
    after
      wait_ms() -> flunk("timed out waiting for #{last}")
    end
  end

  defp receive_result(%{proc: proc}) do
    assert_receive {:conn, :tool_result, ^proc, request}
    request
  end

  defp results(ctx, n), do: for(_ <- 1..n, do: receive_result(ctx))

  defp release(ctx, run) do
    send(run, :go)
    receive_result(ctx)
  end

  # The tool Tasks of the session; the provider process is a Task there too.
  defp running(%{session: session}),
    do:
      Enum.count(
        :sys.get_state(Session.pid(session)).runs.tasks,
        &match?({_, %{kind: {:call, _}}}, &1)
      )

  # The provider process sent its events before the pong; snapshot reaches the session after.
  defp sync(%{proc: proc, session: session}) do
    send(proc, {:ping, self()})
    assert_receive :pong
    snapshot(session)
  end

  # The gate is a registered name; the test process is already the controller,
  # so a proxy holds the name and forwards each wait.
  defp gate do
    test = self()
    gate = :"gate_#{System.unique_integer([:positive])}"
    Process.register(spawn_link(fn -> forward_waits(test) end), gate)
    Atom.to_string(gate)
  end

  defp forward_waits(test) do
    receive do: ({:waiting, run} -> send(test, {:waiting, run}))
    forward_waits(test)
  end

  defp open_mixed_calls(%{core: core} = ctx) do
    gate = gate()
    report = %{"report" => Atom.to_string(Connected.controller(core))}
    for id <- ~w(a1 a2 a3), do: together(ctx, id, gate, report)
    request(ctx, "s", "slow", %{"gate" => gate, "text" => "s"})
    runs = waiting(3)
    assert queue(ctx) == {~w(a1 a2 a3), ["s"]}
    runs
  end

  test "serial requests run in order, leave the transcript clean, and abort late requests",
       %{session: session, proc: proc, turn_id: turn_id} = ctx do
    slow(ctx, "c1", 200)
    request(ctx, "c2", "upcase", %{"text" => "hi"})

    # The results arrive in the order of their runs.
    assert [
             {:tool_result, ^turn_id, "c1", _, {:ok, "c1"}},
             {:tool_result, ^turn_id, "c2", _, {:ok, "HI"}}
           ] = results(ctx, 2)

    send(proc, {:finish, turn_id})
    events = collect_until(:turn_end)
    refute Enum.any?(events, &(&1.type == :tool_execution_end))
    assert [%{role: :user}, %{role: :assistant}] = :sys.get_state(Session.pid(session)).transcript

    # A request of a turn that is not live gets aborted and runs nothing.
    request(ctx, "late", "upcase", %{"text" => "x"})
    assert {:tool_result, ^turn_id, "late", _, {:error, "aborted"}} = receive_result(ctx)
    assert running(ctx) == 0
  end

  describe "concurrent calls" do
    # Each run waits at the gate, so all of them wait at once only when
    # they overlap: the proof is the order of the messages, not a clock.
    test "concurrent calls overlap while a serial call blocks calls behind it", ctx do
      gate = gate()
      for id <- ~w(a1 a2), do: together(ctx, id, gate)
      # The two runs report from two processes, in any order.
      [r1, r2] = waiting(2)

      request(ctx, "s", "slow", %{"gate" => gate, "text" => "s"})
      together(ctx, "a3", gate)
      assert queue(ctx) == {~w(a1 a2), ~w(s a3)}

      assert {:tool_result, _, first, _, {:ok, first}} = release(ctx, r1)
      assert first in ~w(a1 a2)
      [second] = ~w(a1 a2) -- [first]
      assert queue(ctx) == {[second], ~w(s a3)}

      assert {:tool_result, _, ^second, _, {:ok, ^second}} = release(ctx, r2)
      [s] = waiting(1)
      assert queue(ctx) == {["s"], ["a3"]}

      assert {:tool_result, _, "s", _, {:ok, "s"}} = release(ctx, s)
      [r3] = waiting(1)
      assert {:tool_result, _, "a3", _, {:ok, "a3"}} = release(ctx, r3)
    end

    test "at most 8 run at once, the 9th waits, and a failure does not stop peers", ctx do
      gate = gate()
      for i <- 1..9, do: together(ctx, "a#{i}", gate)
      [first | runs] = waiting(8)
      {running, ["a9"]} = queue(ctx)
      assert length(running) == 8

      assert {:tool_result, _, first_id, _, {:ok, first_id}} = release(ctx, first)
      for run <- waiting(1) ++ runs, do: send(run, :go)
      rest = for {:tool_result, _, id, _, {:ok, id}} <- results(ctx, 8), do: id
      assert Enum.sort([first_id | rest]) == Enum.map(1..9, &"a#{&1}")

      together(ctx, "f1", gate)
      request(ctx, "f2", "together", %{"fail" => "boom"})
      together(ctx, "f3", gate)
      assert {:tool_result, _, "f2", _, {:error, "boom"}} = receive_result(ctx)
      for run <- waiting(2), do: send(run, :go)

      assert [{:tool_result, _, "f1", _, {:ok, "f1"}}, {:tool_result, _, "f3", _, {:ok, "f3"}}] =
               Enum.sort(results(ctx, 2))
    end

    test "abort answers open calls before interrupt, releases handles, and aborts late requests",
         %{session: session, proc: proc, turn_id: turn_id} = ctx do
      runs = open_mixed_calls(ctx)
      :ok = Session.abort(session)

      {aborted, [{:interrupt, ^turn_id}]} =
        ctx |> requests_until(:interrupt) |> Enum.take(-5) |> Enum.split(4)

      ids = for {:tool_result, ^turn_id, id, _, {:error, "aborted"}} <- aborted, do: id
      assert Enum.sort(ids) == ~w(a1 a2 a3 s)

      # One release of the tool module, with the handle of each call.
      assert_receive {:release, :cancel, handles}
      assert length(handles) == 3
      refute Enum.any?(runs, &Process.alive?/1)
      assert running(ctx) == 0
      assert Process.alive?(proc)

      # A request arriving after the interrupt gets aborted after it and runs nothing.
      request(ctx, "late", "upcase", %{"text" => "x"})
      assert {:tool_result, ^turn_id, "late", _, {:error, "aborted"}} = receive_result(ctx)
      assert running(ctx) == 0
    end

    test "normal end answers open calls once aborted, releases handles, and cleans up first",
         %{session: session, proc: proc, turn_id: turn_id} = ctx do
      runs = open_mixed_calls(ctx)
      send(proc, {:finish, turn_id})

      assert List.last(collect_until(:turn_end)).data.outcome == :done
      assert_receive {:release, :cancel, handles}
      assert length(handles) == 3

      # The session sends the next turn after the cleanup, so every result
      # of the ended turn comes before it.
      :ok = Session.prompt(session, "again")
      got = for {:tool_result, ^turn_id, id, _, r} <- requests_until(ctx, :turn), do: {id, r}
      assert Enum.sort(got) == for(id <- ~w(a1 a2 a3 s), do: {id, {:error, "aborted"}})
      refute Enum.any?(runs, &Process.alive?/1)
      assert running(ctx) == 0
    end
  end

  test "a second request with an open id stops the provider process", %{proc: proc} = ctx do
    ref = Process.monitor(proc)
    slow(ctx, "c1")
    slow(ctx, "c1")
    assert_receive {:DOWN, ^ref, :process, ^proc, _reason}
  end

  test "rejects oversized open-call bytes while running valid calls", ctx do
    half = String.duplicate("x", 4 * 1_048_576)
    # c1 runs until the gate opens, so both rejections come before its end.
    request(ctx, "c1", "slow", %{"gate" => gate(), "text" => half})
    request(ctx, "c2", "upcase", %{"text" => half})
    request(ctx, "c3", "upcase", %{"text" => "c"})
    request(ctx, "c4", "upcase", %{"text" => String.duplicate("x", 8 * 1_048_576)})

    assert [
             {:tool_result, _, "c2", _, {:error, "Helyx tool calls too large" <> _}},
             {:tool_result, _, "c4", _, {:error, "Helyx tool calls too large" <> _}}
           ] = results(ctx, 2)

    [run] = waiting(1)
    # The echo of 4 MiB is cut to the tool result limit.
    assert {:tool_result, _, "c1", _, {:ok, cut}} = release(ctx, run)
    assert {:tool_result, _, "c3", _, {:ok, "C"}} = receive_result(ctx)
    assert byte_size(cut) <= 65_536
    assert cut =~ ~r/^\[cut to \d+ of 4194304 bytes, start and end kept\]\nx+\n\[… cut …\]\nx+$/
  end

  test "provider crash ends turn and kills tool", %{session: session, proc: proc} = ctx do
    slow(ctx, "c1")
    sync(ctx)
    send(proc, :stop)

    assert List.last(collect_until(:turn_end)).data.outcome == :error
    # The session asks the hands for the cleanup after it emits turn_end.
    snapshot(session)
    assert running(ctx) == 0
  end

  # #591: Core counts a run from the start answer of the hands, whatever
  # the program calls the tool, and the program gets a plain `:ok` result.
  test "a background start counts as running until its end", %{turn_id: turn_id} = ctx do
    request(ctx, "c1", "background", %{"gate" => gate()})
    assert {:tool_result, ^turn_id, "c1", _, {:ok, "<background " <> _}} = receive_result(ctx)
    assert_receive {:helyx_event, %Event{type: :queue_update, data: %{running: 1}}}

    [run] = waiting(1)
    send(run, :go)
    assert_receive {:helyx_event, %Event{type: :queue_update, data: %{running: 0, waiting: 1}}}
  end

  test "turn_end keeps turn elapsed_ms visible while a running tool releases handles",
       %{session: session, proc: proc, turn_id: turn_id} = ctx do
    g = gate()
    request(ctx, "c1", "hold", %{"handles" => [%{"gate" => g}], "ms" => 60_000})
    pid = Session.pid(session)

    wait_until(fn ->
      :sys.get_state(pid).runs.tasks
      |> Map.values()
      |> Enum.any?(&(&1.kind == {:call, "c1"} and &1.handles != []))
    end)

    %{turn: %{elapsed_ms: early}} = snapshot(session)
    mark = System.monotonic_time(:millisecond)
    Process.sleep(50)

    send(proc, {:finish, turn_id})
    assert_receive {:waiting, release}, wait_ms()
    waited = System.monotonic_time(:millisecond) - mark

    assert %{phase: %Helyx.Session.Server.Flow.Waiting{wait: %{running: %{}}}} =
             :sys.get_state(pid)

    assert %{turn: %{id: ^turn_id, partial: nil, elapsed_ms: late}} = snapshot(session)
    # credo:disable-for-next-line
    assert late >= early + waited

    send(release, :go)
    assert List.last(collect_until(:turn_end)).data == %{outcome: :done}
  end

  test "queued tools do not start after provider dies and enters :dying",
       %{session: session, proc: proc} = ctx do
    g = gate()
    send(proc, {:hold, {:gate, self()}})
    send(proc, {:ping, self()})
    assert_receive :pong

    request(ctx, "c1", "slow", %{"gate" => g, "text" => "one"})
    request(ctx, "c2", "slow", %{"gate" => g, "text" => "two"})
    [run1] = waiting(1)

    send(proc, :stop)
    assert_receive {:release_waiting, release}, wait_ms()

    # Finish tool 1 while provider is :dying; tool 2 must never start.
    send(run1, :go)
    refute_receive {:waiting, _run2}, 150
    assert running(ctx) == 0

    send(release, :go)
    assert List.last(collect_until(:turn_end)).data.outcome == :error
    assert snapshot(session).turn == nil
  end

  test "queued nested calls do not start after provider dies and enters :dying",
       %{session: session, proc: proc} = ctx do
    g = gate()
    send(proc, {:hold, {:gate, self()}})
    send(proc, {:ping, self()})
    assert_receive :pong

    request(ctx, "c1", "nested_pair", %{"gate" => g})
    [run1] = waiting(1)

    send(proc, :stop)
    assert_receive {:release_waiting, release}, wait_ms()

    # Finish nested tool 1 while provider is :dying; queued nested tool 2 must never start.
    send(run1, :go)
    refute_receive {:waiting, _run2}, 150

    send(release, :go)
    assert List.last(collect_until(:turn_end)).data.outcome == :error
    assert snapshot(session).turn == nil
  end
end
