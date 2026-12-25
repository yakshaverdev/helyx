defmodule Helyx.HubTest do
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Hub.Store.SQLite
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

  defp hub_opts(opts),
    do: Keyword.merge([core: core(), default_owner: "owner"], opts)

  defp start_hub(_dir, opts \\ []),
    do: start_supervised!({Hub, hub_opts(opts)}, id: :hub)

  defp start(opts \\ []), do: Hub.start_link(hub_opts(opts))

  defp mkdir_700(dir, name) do
    sub = Path.join(dir, name)
    File.mkdir!(sub)
    File.chmod!(sub, 0o700)
    sub
  end

  test "start: default owner restart, store path, and cap 1..64", %{tmp_dir: dir} do
    hub = start_hub(dir)
    assert {:ok, [%{name: "owner", id: id}]} = Hub.users(hub)
    assert byte_size(id) == 12
    :ok = stop_supervised(:hub)

    hub = start_hub(dir)
    assert {:ok, [%{name: "owner", id: ^id}]} = Hub.users(hub)

    for {cap, folder} <- [{1, "a"}, {64, "b"}] do
      sub = mkdir_700(dir, folder)
      c = :"core_cap_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: c, plugins: [Fake], sessions_dir: sub}, id: {:c, cap})
      assert {:ok, h} = Hub.start_link(core: c, default_owner: "owner", max_live_sessions: cap)
      GenServer.stop(h)
    end

    data = mkdir_700(dir, "core_data")
    c1 = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: c1, plugins: [Fake], sessions_dir: data}, id: :c1)
    h1 = start_supervised!({Hub, core: c1, default_owner: "owner"}, id: :h1)
    assert {:ok, [_]} = Hub.users(h1)
    assert File.exists?(Path.join(data, "helyx.db"))
    refute File.exists?(Path.join(data, "hub.db"))
    assert :proc_lib.get_label(h1) == {Helyx.Hub.Server, c1}
    assert Process.info(h1, :label) == {:label, {Helyx.Hub.Server, c1}}
    assert Process.info(h1, :registered_name) == {:registered_name, []}

    # Core without sessions_dir cannot host a Hub.
    c_mem = :"core_mem_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: c_mem, plugins: [Fake]}, id: :c_mem)

    assert Hub.start_link(core: c_mem, default_owner: "owner") ==
             {:error, {:invalid_option, :core}}
  end

  test "start: invalid options and unsafe folder permissions", %{tmp_dir: _dir} do
    base = hub_opts([])

    bad_opts = [
      core: ["core", :not_running],
      path: ["/tmp/legacy.db", nil],
      name: ["hub", {:via, :no_such_module, :x}, {:global, :hub}, {:via, :global, :hub}],
      store: [:not_a_store, "store", File],
      default_owner: ["", "a\nb"],
      server_token: ["secret", fn _ -> "x" end],
      max_live_sessions: [0, 65]
    ]

    for {key, values} <- bad_opts, value <- values do
      assert Hub.start_link(Keyword.put(base, key, value)) == {:error, {:invalid_option, key}},
             "#{key}=#{inspect(value)}"
    end

    for {key, opts} <- [
          core: [default_owner: "o"],
          default_owner: [core: core()],
          core: [core: :not_running, default_owner: "o"]
        ] do
      assert Hub.start_link(opts) == {:error, {:invalid_option, key}}, inspect(opts)
    end

    for mode <- [0o775, 0o757] do
      File.chmod!(data_dir(), mode)
      assert start() == {:error, :unsafe_folder}, Integer.to_string(mode, 8)
    end

    File.chmod!(data_dir(), 0o700)
  end

  test "users: name bounds, sorting, 64-cap, and safe removal", %{tmp_dir: dir} do
    hub = start_hub(dir)
    {:ok, [%{id: owner}]} = Hub.users(hub)
    assert Hub.remove_user(hub, owner) == {:error, :default_owner}
    assert Hub.remove_user(hub, "missing") == {:error, :unknown_user}

    {:ok, %{id: ann}} = Hub.add_user(hub, "ann")
    {:ok, text} = Hub.create_token(hub, ann, "laptop")
    assert Hub.remove_user(hub, ann) == :ok
    assert Hub.revoke_token(hub, token_id(text)) == {:error, :unknown_token}
    assert {:ok, [%{id: ^owner}]} = Hub.users(hub)

    at_limit = s("a", 64)
    assert {:ok, %{name: ^at_limit}} = Hub.add_user(hub, at_limit)
    assert {:ok, _} = Hub.add_user(hub, s("b", 63))
    assert {:ok, _} = Hub.add_user(hub, s("a", 62) <> "é")
    assert {:ok, _} = Hub.add_user(hub, "z")
    assert Hub.add_user(hub, "owner") == {:error, :invalid_name}

    bad = ["", s("c", 65), s("a", 63) <> "é", "a\tb", "a\x7fb", "a\u0085b", <<0xFF>>, :atom]
    for n <- bad, do: assert(Hub.add_user(hub, n) == {:error, :invalid_name}, inspect(n))

    assert {:ok, users} = Hub.users(hub)
    names = Enum.map(users, & &1.name)
    assert names == Enum.sort(names)

    for i <- 1..59, do: {:ok, _} = Hub.add_user(hub, "u#{i}")
    assert Hub.add_user(hub, "u60") == {:error, :too_many_users}
    assert {:ok, users} = Hub.users(hub)
    assert length(users) == 64
  end

  test "tokens: format, SHA-256 storage, revoke, bounds, and 16-cap", %{tmp_dir: dir} do
    hub = start_hub(dir)
    {:ok, [%{id: owner}]} = Hub.users(hub)
    {:ok, text} = Hub.create_token(hub, owner, "laptop")
    {:ok, revoked} = Hub.create_token(hub, owner, "temp")

    assert byte_size(text) == 56
    assert [id, secret] = String.split(text, ".")
    assert id =~ ~r/\A[A-Za-z0-9_-]{12}\z/
    assert secret =~ ~r/\A[A-Za-z0-9_-]{43}\z/
    assert byte_size(Base.url_decode64!(secret, padding: false)) == 32

    assert Hub.revoke_token(hub, token_id(revoked)) == :ok
    assert Hub.revoke_token(hub, token_id(revoked)) == {:error, :unknown_token}

    assert {:ok, _} = Hub.create_token(hub, owner, s("a", 64))
    assert {:ok, _} = Hub.create_token(hub, owner, s("a", 62) <> "é")

    for bad <- [s("a", 65), s("a", 63) <> "é", "", "a\nb"] do
      assert Hub.create_token(hub, owner, bad) == {:error, :invalid_name}, inspect(bad)
    end

    for i <- 4..16, do: {:ok, _} = Hub.create_token(hub, owner, "t#{i}")
    assert Hub.create_token(hub, owner, "t17") == {:error, :too_many_tokens}
    assert Hub.create_token(hub, "missing", "t") == {:error, :unknown_user}

    :ok = stop_supervised(:hub)
    {:ok, db} = SQLite.open(path: Helyx.Store.db_path(data_dir()))
    assert {:ok, %{key: key, user_id: ^owner, name: "laptop"}} = SQLite.token(db, id)
    assert key == :crypto.hash(:sha256, text)
    :ok = SQLite.close(db)
  end

  test "store file: 0600 permissions, bad paths, and DB versions", %{tmp_dir: dir} do
    path = Helyx.Store.db_path(data_dir())
    start_hub(dir)
    assert mode(path) == 0o600
    assert data_dir() |> File.ls!() |> Enum.reject(&String.starts_with?(&1, "helyx.db")) == []
    :ok = stop_supervised(:hub)

    wal = path <> "-wal"
    if File.exists?(wal), do: File.chmod!(wal, 0o644)
    File.chmod!(path, 0o644)
    assert {:ok, hub} = start()
    assert mode(path) == 0o600
    if File.exists?(wal), do: assert(mode(wal) == 0o600)
    GenServer.stop(hub)

    p = &Path.join(dir, &1)
    {target, link, dangling, folder} = {p.("t.db"), p.("l.db"), p.("d.db"), p.("f")}
    File.write!(target, "")
    File.chmod!(target, 0o644)
    File.ln_s!(target, link)
    File.ln_s!(p.("nowhere"), dangling)
    File.mkdir!(folder)
    File.chmod!(folder, 0o755)

    for bad <- [link, dangling, folder],
        do: assert(SQLite.open(path: bad) == {:error, {:invalid_option, :path}}, bad)

    assert mode(target) == 0o644
    assert mode(folder) == 0o755

    assert_refused_db(dir, "other.db", "PRAGMA user_version = 999", 999)
    assert_refused_db(dir, "foreign.db", "CREATE TABLE users (x INTEGER)", 0)
  end

  # A store whose add_user reaches its commit at the deadline of the call.
  defmodule SlowStore do
    alias Helyx.Hub.Store.SQLite

    for {name, arity} <- SQLite.__info__(:functions), name != :add_user do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: SQLite.unquote(name)(unquote_splicing(args))
    end

    def add_user(db, user, max, :infinity), do: SQLite.add_user(db, user, max, :infinity)

    def add_user(db, user, max, deadline) do
      Process.sleep(max(deadline - System.monotonic_time(:millisecond), 0))
      SQLite.add_user(db, user, max, deadline)
    end
  end

  @tag :slow
  test "write at commit deadline returns :timeout without writing", %{tmp_dir: dir} do
    hub = start_hub(dir, store: SlowStore)
    assert Hub.add_user(hub, "ann") == {:error, :timeout}
    assert {:ok, [%{name: "owner"}]} = Hub.users(hub)
  end

  @tag :slow
  test "Hub call exits caller at 5,000 ms", %{tmp_dir: dir} do
    hub = start_hub(dir)
    :erlang.suspend_process(hub)
    assert {:timeout, _} = catch_exit(Hub.users(hub))
    :erlang.resume_process(hub)
  end

  test "admission bound: 1,023 passes, 1,024 returns :busy", %{tmp_dir: dir} do
    hub = start_hub(dir)
    assert {:ok, [%{name: "owner"}]} = Hub.users(hub)
    :erlang.suspend_process(hub)

    task =
      try do
        # Use a handled no-op message so resuming does not stall logging 1,023 unexpected messages.
        for _ <- 1..1_023, do: send(hub, :rewatch_feed)
        task = Task.async(fn -> Hub.add_user(hub, "ann") end)
        wait_queue(hub, 1_024)

        assert Hub.add_user(hub, "bob") == {:error, :busy}
        assert Process.info(hub, :message_queue_len) == {:message_queue_len, 1_024}
        task
      after
        :erlang.resume_process(hub)
      end

    assert {:ok, %{name: "ann"}} = Task.await(task)
    assert {:ok, [%{name: "ann"}, %{name: "owner"}]} = Hub.users(hub)
  end

  test "expired calls, caller deadlines, and stopped Hub exit", %{tmp_dir: dir} do
    hub = start_hub(dir, store: SlowStore)
    late = System.monotonic_time(:millisecond)
    assert catch_exit(GenServer.call(hub, {:hub, late, {:add_user, "ann"}}, 100))

    now = System.monotonic_time(:millisecond)
    assert Hub.call(hub, {:add_user, "ann"}, now) == {:error, :timeout}
    assert Hub.call(hub, {:add_user, "ann"}, now + 300) == {:error, :timeout}
    assert {:ok, [%{name: "owner"}]} = Hub.users(hub)
    assert catch_exit(Hub.users(:no_such_hub))
  end

  defp assert_refused_db(dir, name, sql, version) do
    path = Path.join(dir, name)
    {:ok, db} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
    File.chmod!(path, 0o644)
    bytes = File.read!(path)

    assert SQLite.open(path: path) == {:error, {:store_version, version}}, name
    assert mode(path) == 0o644, name
    assert File.read!(path) == bytes, name
    refute File.exists?(path <> "-wal"), name
  end

  defp wait_queue(pid, n) do
    if Process.info(pid, :message_queue_len) != {:message_queue_len, n} do
      Process.sleep(5)
      wait_queue(pid, n)
    end
  end

  defp s(ch, n), do: String.duplicate(ch, n)
  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
  defp token_id(text), do: text |> String.split(".") |> hd()
end
