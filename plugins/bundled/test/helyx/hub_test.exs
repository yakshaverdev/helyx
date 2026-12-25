defmodule Helyx.HubTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Provider.Fake

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    data = mkdir_700(dir, "data")
    core = :"hub_core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)
    Process.put(:core, core)
    Process.put(:data, data)
    :ok
  end

  defp core, do: Process.get(:core)
  defp data_dir, do: Process.get(:data)

  defp hub_opts(opts), do: Keyword.merge([core: core()], opts)

  defp start_hub(_dir, opts \\ []),
    do: start_supervised!({Hub, hub_opts(opts)}, id: :hub)

  defp start(opts \\ []), do: Hub.start_link(hub_opts(opts))

  defp mkdir_700(dir, name) do
    sub = Path.join(dir, name)
    File.mkdir!(sub)
    File.chmod!(sub, 0o700)
    sub
  end

  test "start: unified helyx.db, restart, process label, and requires sessions_dir", %{
    tmp_dir: dir
  } do
    hub = start_hub(dir)
    assert {:ok, []} = Hub.peers(hub)
    :ok = stop_supervised(:hub)

    hub = start_hub(dir)
    assert {:ok, []} = Hub.peers(hub)

    data = mkdir_700(dir, "core_data")
    c1 = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: c1, plugins: [Fake], sessions_dir: data}, id: :c1)
    h1 = start_supervised!({Hub, core: c1}, id: :h1)
    assert {:ok, []} = Hub.peers(h1)
    assert File.exists?(Path.join(data, "helyx.db"))
    refute File.exists?(Path.join(data, "hub.db"))
    assert :proc_lib.get_label(h1) == {Helyx.Hub, c1}
    assert Process.info(h1, :label) == {:label, {Helyx.Hub, c1}}
    assert Process.info(h1, :registered_name) == {:registered_name, []}
    assert :proc_lib.get_label(Hub.record_feed(h1)) == {Helyx.Hub.RecordFeed, c1}
    assert :proc_lib.get_label(Hub.wake(h1)) == {Helyx.Hub.Wake, c1}

    # Core without sessions_dir cannot host a Hub.
    c_mem = :"core_mem_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: c_mem, plugins: [Fake]}, id: :c_mem)
    assert Hub.start_link(core: c_mem) == {:error, {:invalid_option, :core}}
  end

  test "start: invalid options and unsafe folder permissions" do
    base = hub_opts([])

    bad_opts = [
      core: ["core", :not_running],
      path: ["/tmp/legacy.db", nil],
      store: [Helyx.Hub.Store.SQLite, :not_a_store, "store", File],
      name: ["hub", {:via, :no_such_module, :x}, {:global, :hub}, {:via, :global, :hub}],
      server_token: ["secret", fn _ -> "x" end]
    ]

    for {key, values} <- bad_opts, value <- values do
      assert Hub.start_link(Keyword.put(base, key, value)) == {:error, {:invalid_option, key}},
             "#{key}=#{inspect(value)}"
    end

    assert Hub.start_link([]) == {:error, {:invalid_option, :core}}
    assert Hub.start_link(core: :not_running) == {:error, {:invalid_option, :core}}

    for mode <- [0o775, 0o757] do
      File.chmod!(data_dir(), mode)
      assert start() == {:error, :unsafe_folder}, Integer.to_string(mode, 8)
    end

    File.chmod!(data_dir(), 0o700)
  end

  test "store file: 0600 permissions and DB version guard", %{tmp_dir: dir} do
    path = Helyx.Store.db_path(data_dir())
    start_hub(dir)
    assert mode(path) == 0o600
    assert data_dir() |> File.ls!() |> Enum.reject(&String.starts_with?(&1, "helyx.db")) == []
    :ok = stop_supervised(:hub)

    store = Helyx.Core.store(core())

    :ok =
      Helyx.Store.execute(store, "UPDATE _helyx_meta SET version = 999 WHERE component = 'hub'")

    assert start() == {:error, {:store_version, 999}}
    :ok = Helyx.Store.execute(store, "UPDATE _helyx_meta SET version = 3 WHERE component = 'hub'")
    assert {:ok, hub} = start()
    Supervisor.stop(hub)
  end

  test "Hub survives Core Store outage and returns :failed instead of crashing", %{tmp_dir: dir} do
    hub = start_hub(dir)
    :ok = Supervisor.terminate_child(core(), Helyx.Store)

    try do
      assert Hub.put_peer(hub, peer("phone"), 64) == {:error, :failed}
      assert Hub.peers(hub) == {:error, :failed}
      assert Process.alive?(hub)
    after
      {:ok, _} = Supervisor.restart_child(core(), Helyx.Store)
    end

    assert :ok = Hub.put_peer(hub, peer("phone"), 64)
    assert {:ok, [%{name: "phone"}]} = Hub.peers(hub)
  end

  test "pure reads/writes do not block on RecordFeed, and RecordFeed/Wake restart independently",
       %{tmp_dir: dir} do
    hub = start_hub(dir)
    feed = Hub.record_feed(hub)
    wake = Hub.wake(hub)

    :erlang.suspend_process(feed)

    try do
      assert :ok = Hub.put_peer(hub, peer("phone"), 64)
      assert {:ok, [%{name: "phone"}]} = Hub.peers(hub)
      assert {:ok, []} = Hub.schedules(hub, nil)
      assert {:ok, []} = Hub.subscriptions(hub, nil)
    after
      :erlang.resume_process(feed)
    end

    # Killing Wake leaves RecordFeed and Hub supervisor alive and restarts Wake.
    Process.exit(wake, :kill)
    wait_child_restarted(hub, Helyx.Hub.Wake, wake)
    assert Process.alive?(hub)
    assert Hub.record_feed(hub) == feed

    # Killing RecordFeed leaves Wake alive and restarts RecordFeed.
    new_wake = Hub.wake(hub)
    Process.exit(feed, :kill)
    wait_child_restarted(hub, Helyx.Hub.RecordFeed, feed)
    assert Hub.wake(hub) == new_wake

    # RecordFeed overload marks feed_dirty so the next repair resends a full list.
    new_feed = Hub.record_feed(hub)
    {:ok, _reply, ^new_feed} = Helyx.Hub.RecordFeed.subscribe_client(new_feed, self())
    config = Hub.config!(hub)
    :erlang.suspend_process(new_feed)

    try do
      for _ <- 1..1_024, do: send(new_feed, :rewatch_feed)
      :ok = Helyx.Hub.RecordFeed.notify_changed(config, "s1")
    after
      :erlang.resume_process(new_feed)
    end

    Helyx.Hub.RecordFeed.repair(new_feed)
    assert_receive {:records_full, _, _}, 5_000

    # Wake deletion reports :timeout (never :ok) when Wake cannot confirm delete + kill.
    :erlang.suspend_process(new_wake)

    try do
      soon = System.monotonic_time(:millisecond) + 50
      assert Helyx.Hub.Wake.delete(hub, :schedule, "sched_1", soon) == {:error, :timeout}
    after
      :erlang.resume_process(new_wake)
    end

    # Killing a caller mid-write still notifies feed subscribers once the write commits,
    # and concurrent record / project updates return each caller's own committed value.
    {:ok, session} = Helyx.Sessions.start(core(), cwd: dir, model: "fake/echo")
    assert_receive {:record_change, %{"record" => %{"session" => session_id}}}, 2_000
    assert session_id == session.id

    store = Process.whereis(Helyx.Core.store(core()))
    :erlang.suspend_process(store)

    try do
      caller =
        spawn(fn -> Helyx.Hub.Records.update(config, session.id, %{title: "after-kill"}) end)

      wait_queue(store, 1)
      Process.exit(caller, :kill)
    after
      :erlang.resume_process(store)
    end

    assert_receive {:record_change,
                    %{"record" => %{"session" => ^session_id, "title" => "after-kill"}}},
                   2_000

    :erlang.suspend_process(new_feed)

    {t1, t2} =
      try do
        t1 = Task.async(fn -> Helyx.Hub.Records.update(config, session.id, %{title: "first"}) end)

        t2 =
          Task.async(fn -> Helyx.Hub.Records.update(config, session.id, %{title: "second"}) end)

        wait_queue(new_feed, 2)
        {t1, t2}
      after
        :erlang.resume_process(new_feed)
      end

    titles = Enum.sort([elem(Task.await(t1), 1).title, elem(Task.await(t2), 1).title])
    assert titles == ["first", "second"]

    {:ok, project} = Helyx.Hub.Records.project_create(config, %{name: "p0"})
    :erlang.suspend_process(store)

    {p1, p2} =
      try do
        p1 =
          Task.async(fn ->
            Helyx.Hub.Records.project_update(config, project.id, %{name: "p1"})
          end)

        p2 =
          Task.async(fn ->
            Helyx.Hub.Records.project_update(config, project.id, %{name: "p2"})
          end)

        wait_queue(store, 2)
        {p1, p2}
      after
        :erlang.resume_process(store)
      end

    names = Enum.sort([elem(Task.await(p1), 1).name, elem(Task.await(p2), 1).name])
    assert names == ["p1", "p2"]
  end

  test "DB.transaction honors bounded caller timeout on suspended Store and Hub stop never deadlocks during Wake poll",
       %{tmp_dir: dir} do
    hub = start_hub(dir)
    store = Process.whereis(Helyx.Core.store(core()))
    :erlang.suspend_process(store)

    try do
      soon = System.monotonic_time(:millisecond) + 50

      {us, result} =
        :timer.tc(fn ->
          Helyx.DB.transaction(Helyx.Core.store(core()), fn _ -> :ok end, deadline: soon)
        end)

      assert result == {:error, :timeout}
      assert us < 2_500_000
    after
      :erlang.resume_process(store)
    end

    # Stopping Hub while Wake polls must not deadlock on parent Supervisor.which_children.
    {:ok, session} = Helyx.Sessions.start(core(), cwd: dir, model: "fake/echo")
    now = System.os_time(:second)

    {:ok, %{id: id}} =
      Hub.schedule(hub, %{"session" => session.id, "at" => now + 600, "prompt" => "p"})

    :ok =
      Helyx.Store.execute(
        Helyx.Core.store(core()),
        "UPDATE schedules SET at = ?1, due_at = ?1, next_try_at = ?1 WHERE id = ?2",
        [now - 1, id]
      )

    Helyx.Hub.Wake.poll_now(Hub.wake(hub))
    {us, :ok} = :timer.tc(fn -> stop_supervised!(:hub) end)
    assert us < 2_000_000
  end

  defp wait_child_restarted(hub, id, old_pid) do
    next =
      Enum.find_value(Supervisor.which_children(hub), fn
        {^id, pid, _, _} when is_pid(pid) -> pid
        _ -> nil
      end)

    if next == nil or next == old_pid do
      Process.sleep(5)
      wait_child_restarted(hub, id, old_pid)
    end
  end

  defp peer(name), do: %{name: name, kind: "client", public_key: <<1::256>>, created_at: 1}

  @tag :slow
  test "RecordFeed call exits caller at 5,000 ms", %{tmp_dir: dir} do
    hub = start_hub(dir)
    feed = Hub.record_feed(hub)
    :erlang.suspend_process(feed)
    assert {:timeout, _} = catch_exit(Helyx.Hub.RecordFeed.overlay(feed, []))
    :erlang.resume_process(feed)
  end

  test "RecordFeed admission bound: 1,023 passes, 1,024 returns :busy", %{tmp_dir: dir} do
    hub = start_hub(dir)
    feed = Hub.record_feed(hub)
    assert {:ok, %{}} = Helyx.Hub.RecordFeed.overlay(feed, [])
    :erlang.suspend_process(feed)

    task =
      try do
        for _ <- 1..1_023, do: send(feed, :rewatch_feed)
        task = Task.async(fn -> Helyx.Hub.RecordFeed.overlay(feed, []) end)
        wait_queue(feed, 1_024)

        assert Helyx.Hub.RecordFeed.overlay(feed, []) == {:error, :busy}
        assert Process.info(feed, :message_queue_len) == {:message_queue_len, 1_024}
        task
      after
        :erlang.resume_process(feed)
      end

    assert {:ok, %{}} = Task.await(task)
  end

  test "expired calls, caller deadlines, and stopped Hub exit", %{tmp_dir: dir} do
    hub = start_hub(dir)
    feed = Hub.record_feed(hub)
    late = System.monotonic_time(:millisecond)
    assert catch_exit(GenServer.call(feed, {:feed, late, {:overlay, []}}, 100))

    now = System.monotonic_time(:millisecond)
    assert Helyx.Hub.RecordFeed.overlay(feed, [], now) == {:error, :timeout}
    assert {:ok, []} = Hub.peers(hub)
    assert catch_exit(Hub.peers(:no_such_hub))
  end

  defp wait_queue(pid, n) do
    if Process.info(pid, :message_queue_len) != {:message_queue_len, n} do
      Process.sleep(5)
      wait_queue(pid, n)
    end
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
