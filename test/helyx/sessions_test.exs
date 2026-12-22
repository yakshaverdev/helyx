defmodule Helyx.SessionsTest do
  # The server-management API (#657, docs/features/server-management.md).
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.SessionCase

  alias Helyx.{Message, Session, Sessions, Store}
  alias Helyx.Sessions.{Live, Summary}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir},
    do: %{core: start_core([Helyx.Test.Provider], sessions_dir: dir, model: "test/ok")}

  # Two starts of one id: first blocks in open until signaled, second queues behind it.
  defp held_pair(core) do
    test = self()
    {:ok, ref} = Helyx.ModelRef.parse("test/ok")
    {:ok, provider} = Helyx.Provider.find(core, ref.provider)
    {:ok, tools} = Helyx.Tool.specs(core)
    args = {tools, Helyx.Tool.concurrent(tools), []}

    state = %Session.Server.State{
      id: Session.Id.new(),
      core: core,
      model: ref,
      provider: provider,
      cwd: File.cwd!()
    }

    open = fn s ->
      send(test, {:in_open, self()})

      receive do
        {:go, :ok} -> {:ok, s}
        {:go, error} -> error
      end
    end

    start = fn ->
      spawn(fn -> send(test, {:started, self(), Session.Server.start(state, args, open)}) end)
    end

    first = start.()
    assert_receive {:in_open, pid}
    second = start.()
    await(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 1} end, "attach")
    {first, pid, second}
  end

  defp start_held_stop do
    core = start_core([Helyx.Test.Provider, Helyx.Test.Tool.Hold])
    {:ok, session} = Sessions.start(core, cwd: "/repo", model: "test/stuck")
    pid = Session.pid(session)
    hands = :sys.get_state(pid).hands
    :ok = Session.prompt(session, Helyx.Test.Gate.open())

    holds = fn ->
      :sys.get_state(hands).tasks
      |> Map.values()
      |> Enum.reduce(0, &(length(&1.handles) + &2))
    end

    await(fn -> holds.() == 2 end, "the two holds")
    stop = Task.async(fn -> Sessions.stop(session) end)
    assert_receive {:waiting, release}, wait_ms()
    {session, pid, hands, stop, release}
  end

  describe "start and resume" do
    test "uses Core defaults, attaches live resumes, and restores header cwd", %{
      core: core,
      tmp_dir: dir
    } do
      {:ok, session} = Sessions.start(core, cwd: "/elsewhere")
      {:ok, _, ref} = Session.subscribe(session)
      :ok = Session.prompt(session, "hi")
      collect_until(:turn_end)
      Process.demonitor(ref, [:flush])
      {id, pid} = {session.id, Session.pid(session)}

      assert [%Live{id: ^id, cwd: "/elsewhere", model: "test/ok", status: :idle}] =
               Sessions.list_live(core)

      assert {:ok, %{id: ^id, cwd: "/elsewhere", model: "test/ok"}} =
               Store.find(Helyx.Core.store(core), id)

      assert {:ok, ^session, _} = Sessions.resume(core, id: id)
      assert {:ok, ^session, _} = Sessions.resume(core, cwd: "/elsewhere")
      assert Session.pid(session) == pid
      assert [%Live{}] = Sessions.list_live(core)

      # Both `Sessions.resume/2` and `Session.resume/2` (#758) restore the header cwd.
      for {label, resume_fn} <- [
            {"Sessions.resume", fn -> Sessions.resume(core, id: id) end},
            {"Session.resume", fn -> Session.resume(core, sessions_dir: dir, id: id) end}
          ] do
        :ok = Sessions.stop(session)
        assert match?({:ok, ^session, _}, resume_fn.()), label
        assert match?([%Live{cwd: "/elsewhere"}], Sessions.list_live(core)), label
      end
    end

    test "rejects invalid start/resume inputs and handles Core with no sessions_dir", %{
      core: core,
      tmp_dir: dir
    } do
      bare = start_core([Helyx.Test.Provider])
      assert Sessions.start(bare, cwd: dir) == {:error, {:invalid_model_ref, ""}}
      assert Sessions.resume(bare, cwd: "/repo") == {:error, :not_found}
      assert Sessions.list_saved(bare, []) == {:ok, [], nil}

      bad_cwd_id = Session.Id.new()
      {:ok, _} = Store.create_session(Helyx.Core.store(core), bad_cwd_id, "/a\0b", "test/ok")

      for {label, opts, expected} <- [
            {"stored invalid cwd", [id: bad_cwd_id], :invalid_cwd},
            {"invalid id", [id: "../x"], :invalid_id},
            {"missing id", [id: Session.Id.new()], :not_found}
          ] do
        assert Sessions.resume(core, opts) == {:error, expected}, label
      end
    end
  end

  describe "concurrent resumes of one id" do
    test "both get the session when the open succeeds", %{core: core} do
      {first, pid, second} = held_pair(core)
      send(pid, {:go, :ok})
      assert_receive {:started, ^first, {:ok, %Session{}, _}}
      assert_receive {:started, ^second, {:ok, %Session{}, _}}
    end

    test "both get the error of the open", %{core: core} do
      {first, pid, second} = held_pair(core)
      send(pid, {:go, {:error, :boom}})
      assert_receive {:started, ^first, {:error, :boom}}
      assert_receive {:started, ^second, {:error, :boom}}
    end

    # The deadline of the open races the second start (#716), so the test kills the open.
    test "both get :open_timeout when the open is killed", %{core: core} do
      {first, pid, second} = held_pair(core)
      Process.exit(pid, :kill)
      assert_receive {:started, ^first, {:error, :open_timeout}}
      assert_receive {:started, ^second, {:error, :open_timeout}}
      # Only this catches a second open, since the 25s deadline is inside receive's 30s timeout.
      refute_received {:in_open, _}
    end

    test "the second runs again when the first caller ends", %{core: core} do
      {first, pid, second} = held_pair(core)
      ref = Process.monitor(pid)
      Process.exit(first, :kill)
      await_down(pid, first, "the session to get the end of its caller")
      send(pid, {:go, :ok})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert_receive {:in_open, again}
      send(again, {:go, :ok})
      assert_receive {:started, ^second, {:ok, %Session{}, _}}
    end
  end

  describe "list_live/1" do
    test "tracks idle/running/stopped sessions and handles unknown Core", %{core: core} do
      assert Sessions.list_live(:no_such_core) == []
      {:ok, idle} = Sessions.start(core, cwd: "/a")
      {:ok, busy} = Sessions.start(core, cwd: "/b", model: gated_model())
      {:ok, snapshot, _ref} = Session.subscribe(busy)
      :ok = Session.prompt(busy, "hi")
      assert_receive {:waiting, gate}

      live = Map.new(Sessions.list_live(core), &{&1.id, &1})
      assert %{status: :idle, cwd: "/a"} = live[idle.id]
      assert %Live{status: :running, instance_id: inst, model: "test/gate." <> _} = live[busy.id]
      assert inst == snapshot.instance_id

      send(gate, :go)
      :ok = Sessions.stop(idle)
      assert [%Live{id: id}] = Sessions.list_live(core)
      assert id == busy.id
    end

    # The open of `held_pair/1` waits for the test, so the session does not answer in time.
    @tag :slow
    test "a session that does not answer is left out", %{core: core} do
      {:ok, idle} = Sessions.start(core, cwd: "/a")
      {_first, pid, _second} = held_pair(core)
      assert [%Live{id: id}] = Sessions.list_live(core)
      assert id == idle.id
      send(pid, {:go, :ok})
    end
  end

  describe "stop/1" do
    test "aborts the turn, ends every subscription with :stopped, and frees the place", %{
      core: core
    } do
      {:ok, session} = Sessions.start(core, cwd: "/repo", model: gated_model())
      {:ok, _, ref} = Session.subscribe(session)
      :ok = Session.prompt(session, "hi")
      assert_receive {:waiting, _gate}

      assert :ok = Sessions.stop(session)
      assert List.last(collect_until(:turn_end)).data == %{outcome: :aborted}
      assert_receive {:DOWN, ^ref, :process, _pid, reason}
      assert Session.end_reason(reason) == :stopped
      assert Sessions.stop(session) == {:error, :session_not_found}
      assert Sessions.list_live(core) == []
      assert {:ok, ^session, _} = Sessions.resume(core, id: session.id)
    end

    test "reports the handles that a release left held" do
      {session, _pid, _hands, stop, release} = start_held_stop()
      send(release, :go)
      assert Task.await(stop, wait_ms()) == {:error, {:not_released, ["keep"]}}
      assert Session.pid(session) == nil
    end

    test "another end during the abort gives :unknown" do
      {_session, pid, hands, stop, release} = start_held_stop()
      :erlang.trace(hands, true, [:receive])
      other = Task.async(fn -> GenServer.stop(pid) end)

      assert_receive {:trace, ^hands, :receive, {:"$gen_call", _from, {:stop, _deadline}}},
                     wait_ms()

      send(release, :go)
      assert Task.await(stop, wait_ms()) == {:error, {:not_released, :unknown}}
      assert Task.await(other, wait_ms()) == :ok
    end
  end

  describe "list_saved/2 and server configuration" do
    defp saved(core, cwd, mtime) do
      id = Session.Id.new()
      {:ok, handle} = Helyx.Test.SessionFile.create(core, id, cwd, "test/ok", nil, now: mtime)
      Helyx.Test.SessionFile.append_message(handle, Message.user("p" <> id), now: mtime)
      id
    end

    defp page(core, opts) do
      {:ok, items, next} = Sessions.list_saved(core, opts)
      {Enum.map(items, & &1.id), next}
    end

    test "pages newest first by cursor and enforces limits 1..256 (default 50)", %{core: core} do
      [a, b] = Enum.sort([saved(core, "/repo", 1_000), saved(core, "/repo", 1_000)])
      c = saved(core, "/other", 2_000)
      d = saved(core, "/repo", 3_000)

      {[^d, ^c], next} = page(core, limit: 2)
      saved(core, "/repo", 4_000)
      assert {[^b, ^a], nil} = page(core, limit: 2, after: next)
      assert {[_new, ^d, ^b, ^a], nil} = page(core, cwd: "/repo")
      {[_new], next} = page(core, cwd: "/repo", limit: 1)

      assert {:ok, [%Summary{id: ^d, cwd: "/repo", model: "test/ok", mtime: 3_000}], _} =
               Sessions.list_saved(core, cwd: "/repo", limit: 1, after: next)

      # Seed to 257 total saved sessions and verify default (50), min (1), and max (256) pages.
      for i <- 1..252, do: saved(core, "/bulk", i)
      assert {items, next} = page(core, [])
      assert length(items) == 50 and is_binary(next)
      assert {[_], _} = page(core, limit: 1)
      assert {items, next} = page(core, limit: 256)
      assert length(items) == 256 and is_binary(next)
      assert {[_last], nil} = page(core, limit: 256, after: next)
    end

    test "rejects invalid list_saved options and Core configuration", %{core: core} do
      bad_utf8 = "1:é" <> String.duplicate("a", 10)

      for {key, vals, expected} <- [
            {:limit, [0, 257, -1, "1", nil], :invalid_limit},
            {:after, ["", "x:abcdefghijkl", "1:short", "1", 1, bad_utf8], :invalid_cursor},
            {:cwd, ["a\0b", 1], :invalid_cwd}
          ],
          val <- vals do
        assert Sessions.list_saved(core, [{key, val}]) == {:error, expected},
               "#{key}=#{inspect(val)}"
      end

      for {key, vals} <- [
            {:sessions_dir, [1, "a\0b", <<255>>, "relative/sessions"]},
            {:model, [:m, "no-slash"]}
          ],
          val <- vals do
        opts = Keyword.put([name: :bad_core, plugins: [Helyx.Test.Provider]], key, val)

        assert Helyx.Core.start_link(opts) == {:error, {:invalid_option, key}},
               "#{key}=#{inspect(val)}"
      end
    end
  end
end
