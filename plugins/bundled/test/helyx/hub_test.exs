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
    assert :proc_lib.get_label(h1) == {Helyx.Hub.Server, c1}
    assert Process.info(h1, :label) == {:label, {Helyx.Hub.Server, c1}}
    assert Process.info(h1, :registered_name) == {:registered_name, []}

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
    GenServer.stop(hub)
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

  defp peer(name), do: %{name: name, kind: "client", public_key: <<1::256>>, created_at: 1}

  @tag :slow
  test "Hub call exits caller at 5,000 ms", %{tmp_dir: dir} do
    hub = start_hub(dir)
    :erlang.suspend_process(hub)
    assert {:timeout, _} = catch_exit(Hub.peers(hub))
    :erlang.resume_process(hub)
  end

  test "admission bound: 1,023 passes, 1,024 returns :busy", %{tmp_dir: dir} do
    hub = start_hub(dir)
    assert {:ok, []} = Hub.peers(hub)
    :erlang.suspend_process(hub)

    task =
      try do
        for _ <- 1..1_023, do: send(hub, :rewatch_feed)
        task = Task.async(fn -> Hub.put_peer(hub, peer("phone"), 64) end)
        wait_queue(hub, 1_024)

        assert Hub.put_peer(hub, peer("tablet"), 64) == {:error, :busy}
        assert Process.info(hub, :message_queue_len) == {:message_queue_len, 1_024}
        task
      after
        :erlang.resume_process(hub)
      end

    assert :ok = Task.await(task)
    assert {:ok, [%{name: "phone"}]} = Hub.peers(hub)
  end

  test "expired calls, caller deadlines, and stopped Hub exit", %{tmp_dir: dir} do
    hub = start_hub(dir)
    late = System.monotonic_time(:millisecond)
    assert catch_exit(GenServer.call(hub, {:hub, late, {:put_peer, peer("p"), 64}}, 100))

    now = System.monotonic_time(:millisecond)
    assert Hub.call(hub, {:put_peer, peer("p"), 64}, now) == {:error, :timeout}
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
