defmodule Helyx.Session.EndSignalTest do
  # Calls to a session that is not running (#188), the end signal (#189),
  # and the subscriber map of the session (#297).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Core, Event, Session}

  setup :start_core

  # The monitors of a process, as `{:process, pid}` entries.
  defp monitors(pid \\ self()), do: elem(Process.info(pid, :monitors), 1)
  defp subscribers(session), do: :sys.get_state(Session.pid(session)).subscribers

  defp await_queued(pid, n, what),
    do: await(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, n} end, what)

  defp registry_partitions(core),
    do: for({_, p, _, _} <- Supervisor.which_children(Core.sessions_registry(core)), do: p)

  defp start_session(core) do
    {:ok, session} = Session.start(core, model: "test/ok")
    {session, Session.pid(session)}
  end

  # Subscribes twice and demonitors the first ref, matching a client reconnect.
  defp resubscribe(session) do
    {:ok, _, first} = Session.subscribe(session)
    {:ok, _, ref} = Session.subscribe(session)
    Process.demonitor(first, [:flush])
    ref
  end

  describe "a session that is not running (#188)" do
    defp assert_not_found(session, label) do
      ops = [
        subscribe: &Session.subscribe/1,
        prompt: &Session.prompt(&1, "hi"),
        steer: &Session.steer(&1, "hi"),
        follow_up: &Session.follow_up(&1, "hi"),
        abort: &Session.abort/1,
        set_model: &Session.set_model(&1, "test/ok")
      ]

      before = monitors()

      for {name, op} <- ops do
        actual = op.(session)

        assert actual == {:error, :session_not_found},
               "#{label} #{name}: expected {:error, :session_not_found}, got #{inspect(actual)}"
      end

      assert monitors() == before, "#{label}: leaked monitors #{inspect(monitors() -- before)}"
    end

    test "every operation returns session_not_found across absent, dead, and stopped states",
         %{core: core} do
      never = %Session{id: "never", core: core}
      assert_not_found(never, :never_existed)
      # Input errors win over session_not_found.
      assert Session.steer(never, <<0xFF>>) == {:error, :invalid_utf8}
      assert Session.set_model(never, "bad") == {:error, {:invalid_model_ref, "bad"}}

      {stopped, _} = start_session(core)
      stop_session(stopped, &GenServer.stop/1)
      assert_not_found(stopped, :stopped)

      # Holding the Registry keeps the dead name in its table.
      {dead, pid} = start_session(core)
      partitions = registry_partitions(core)
      Enum.each(partitions, &:sys.suspend/1)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert_not_found(dead, :dead_registered)
      Enum.each(partitions, &:sys.resume/1)

      # Stopping Core stops its sessions Registry first, raising ArgumentError on lookup.
      :ok = Supervisor.terminate_child(core, Core.sessions_registry(core))
      assert Session.subscribe(stopped) == {:error, :session_not_found}
      :ok = stop_supervised!(core)
      assert_not_found(stopped, :core_stopped)
    end

    # A reconnect subscribes again from the same process. The session then
    # sends the events of a turn and stops while the snapshot call waits.
    test "a second subscribe keeps one entry, and a failed one removes it", %{core: core} do
      {session, pid} = start_session(core)
      ref = resubscribe(session)
      assert Map.keys(subscribers(session)) == [self()]
      test = self()

      # Only the suspending process can resume it; mailbox gets prompt, stop, subscribe.
      spawn(fn ->
        true = :erlang.suspend_process(pid)
        send(test, :suspended)
        await_queued(pid, 3, "the subscribe call")
        true = :erlang.resume_process(pid)
      end)

      assert_receive :suspended
      # A product text skips `user_text/2`, so each call adds one mailbox message.
      Task.start(fn -> Session.prompt(session, "hi", origin: %{kind: :product, id: "p1"}) end)
      await_queued(pid, 1, "the prompt")
      Task.start(fn -> GenServer.stop(pid) end)
      await_queued(pid, 2, "the stop")

      assert Session.subscribe(session) == {:error, :session_not_found}
      # The ref of the earlier subscribe is the caller's: it gets its signal.
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      # The accepted hole: the events sent before the stop stay, each once.
      seqs = for {:helyx_event, %Event{seq: seq}} <- mailbox(), do: seq
      assert seqs != []
      assert seqs == Enum.uniq(seqs)
    end

    @tag :slow
    test "a subscribe that times out leaves no subscription and no monitor", %{core: core} do
      {session, pid} = start_session(core)
      true = :erlang.suspend_process(pid)
      assert {:timeout, _} = catch_exit(Session.subscribe(session))
      refute {:process, pid} in monitors()
      true = :erlang.resume_process(pid)
      assert subscribers(session) == %{}
      refute {:process, self()} in monitors(pid)
    end
  end

  describe "the end signal (#189)" do
    defp end_signal?(msg, ref), do: match?({:DOWN, ^ref, :process, _pid, _reason}, msg)

    # Waits for the signal, then checks no event or second signal follows it.
    defp assert_end(ref, reason, label) do
      await(fn -> Enum.any?(mailbox(), &end_signal?(&1, ref)) end, "#{label}: end signal")

      [{:DOWN, ^ref, :process, _, exit} | rest] =
        Enum.drop_while(mailbox(), &(not end_signal?(&1, ref)))

      actual = Session.end_reason(exit)
      assert actual == reason, "#{label}: expected #{reason}, got #{actual} (#{inspect(exit)})"

      refute Enum.any?(rest, &match?({:helyx_event, _}, &1)),
             "#{label}: unexpected event after :DOWN: #{inspect(rest)}"

      assert_receive {:DOWN, ^ref, :process, _, _}
      refute_receive {:DOWN, ^ref, :process, _, _}, 50
    end

    defp race_subscribe(core, on_queued) do
      {session, pid} = start_session(core)
      :ok = :sys.suspend(pid)

      spawn(fn ->
        await_queued(pid, 1, "the call")
        on_queued.(pid)
      end)

      {pid, Session.subscribe(session)}
    end

    test "stop, kill, raise, Registry kill, and Core stop give expected end signals",
         %{core: core} do
      reg_core = start_core([Helyx.Test.Provider])

      cases = [
        {:normal_stop, core, true, &GenServer.stop/1, :stopped},
        {:kill, core, true, &Process.exit(&1, :kill), :crashed},
        # No clause takes this message, so the session raises.
        {:raise, core, true, &send(&1, :unexpected), :crashed},
        # #116: linked to its Registry entry, so killing Registry partitions stops the session.
        {:registry_kill, reg_core, false,
         fn _ -> Enum.each(registry_partitions(reg_core), &Process.exit(&1, :kill)) end,
         :crashed},
        # The test process does not trap exits: no link ends a subscriber.
        {:core_stop, core, false, fn _ -> :ok = Supervisor.stop(core) end, :stopped}
      ]

      for {label, target, prompt?, stop, reason} <- cases do
        {%{id: id} = session, pid} = start_session(target)
        {:ok, _, ref} = Session.subscribe(session)

        if prompt? do
          :ok = Session.prompt(session, "hi")
          assert_receive {:helyx_event, %Event{type: :message_start, session_id: ^id}}
        end

        stop.(pid)
        assert_end(ref, reason, label)
      end
    end

    test "subscribe racing with session exit either delivers the end signal or cleans up",
         %{core: core} do
      # Session traps exits, so :shutdown queues behind subscribe: answers snapshot, then stops.
      {_pid, {:ok, _snapshot, ref}} =
        race_subscribe(core, fn pid ->
          Process.exit(pid, :shutdown)
          await_queued(pid, 2, "the exit")
          :ok = :sys.resume(pid)
        end)

      assert_end(ref, :stopped, :shutdown_race)

      # A brutal kill while the subscribe call waits leaves no signal and no monitor.
      {kpid, result} = race_subscribe(core, &Process.exit(&1, :kill))
      assert result == {:error, :session_not_found}
      refute Enum.any?(mailbox(), &match?({:DOWN, _, :process, ^kpid, _}, &1))
      refute {:process, kpid} in monitors()
    end

    test "subscriber dedup, unsubscribe, dead subscriber cleanup, and single end signal",
         %{core: core} do
      {session, pid} = start_session(core)

      for _round <- 1..3 do
        Process.demonitor(resubscribe(session), [:flush])
        assert Enum.count(monitors(pid), &(&1 == {:process, self()})) == 1
        assert Map.keys(subscribers(session)) == [self()]
        send(pid, {:unsubscribe, self()})
        assert subscribers(session) == %{}
        refute {:process, self()} in monitors(pid)
        # An unsubscribe of a pid with no entry changes nothing.
        send(pid, {:unsubscribe, self()})
        assert subscribers(session) == %{}
      end

      # A subscriber that dies is removed from the map and demonitored.
      test = self()

      sub =
        spawn(fn ->
          {:ok, _, _} = Session.subscribe(session)
          send(test, :subscribed)
          Process.sleep(:infinity)
        end)

      assert_receive :subscribed
      assert Map.keys(subscribers(session)) == [sub]
      Process.exit(sub, :kill)
      await(fn -> subscribers(session) == %{} end, "the entry to go")
      refute {:process, sub} in monitors(pid)

      # A second subscribe gives each event once and one end signal.
      ref = resubscribe(session)
      assert Enum.count(monitors(), &(&1 == {:process, pid})) == 1
      :ok = Session.prompt(session, "hi")
      seqs = Enum.map(collect_until(:turn_end), & &1.seq)
      assert seqs == Enum.uniq(seqs)
      refute_received {:helyx_event, _}
      :ok = GenServer.stop(pid)
      assert_end(ref, :stopped, :double_subscribe)
    end

    # Ten clients subscribe while ten turns run. Each gets every event after
    # its snapshot exactly once, in order, up to the end signal.
    test "subscribe and events in one step: no event is lost or doubled", %{core: core} do
      {session, pid} = start_session(core)
      test = self()

      clients =
        for _ <- 1..10 do
          spawn_link(fn ->
            receive do: (:go -> :ok)
            {:ok, snap, ref} = Session.subscribe(session)
            send(test, {:subscribed, self()})
            send(test, {:seqs, self(), snap.seq, client_seqs(ref, [])})
          end)
        end

      {:ok, _, _} = Session.subscribe(session)

      for client <- clients do
        send(client, :go)
        :ok = Session.follow_up(session, "hi")
      end

      # Each client subscribed before the stop, under load too.
      for client <- clients, do: assert_receive({:subscribed, ^client})
      await_idle(session)
      final = snapshot(session).seq
      :ok = GenServer.stop(pid)

      for client <- clients do
        assert_receive {:seqs, ^client, from, seqs}
        assert seqs == Enum.to_list((from + 1)..final//1)
      end
    end
  end

  defp client_seqs(ref, acc) do
    receive do
      {:helyx_event, %Event{seq: seq}} -> client_seqs(ref, [seq | acc])
      {:DOWN, ^ref, :process, _pid, _reason} -> Enum.reverse(acc)
    end
  end

  defp await_idle(session) do
    collect_until(:turn_end)

    case snapshot(session) do
      %{turn: nil, queue: %{steers: 0, follow_ups: 0}} -> :ok
      _busy -> await_idle(session)
    end
  end
end
