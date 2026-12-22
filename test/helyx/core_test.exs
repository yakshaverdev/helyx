defmodule Helyx.CoreTest do
  use ExUnit.Case, async: true

  alias Helyx.Core
  alias Helyx.Test

  defp unique_name, do: :"core_#{System.unique_integer([:positive])}"

  # A bad plugins value returns an error tuple without starting Core.
  defp reject(opts) do
    name = unique_name()
    result = Core.start_link([name: name] ++ opts)
    assert Process.whereis(name) == nil
    result
  end

  test "starts plugin child_spec/1 under Core with [core: name]" do
    name = unique_name()
    start_supervised!({Core, name: name, plugins: [Test.Provider, Test.MultiChild]})

    assert {Test.MultiChild, pid, :worker, _} =
             List.keyfind(Supervisor.which_children(name), Test.MultiChild, 0)

    assert Agent.get(pid, & &1) == [core: name]
  end

  test "lists plugins in order and preserves them across Registry restart" do
    name = unique_name()
    plugins = [Test.Provider, Test.SingleA, Test.MultiB, Test.MultiA]
    start_supervised!({Core, name: name, plugins: plugins})

    assert Core.plugins(name, Helyx.Compaction) == [Test.SingleA]
    assert Core.plugins(name, Helyx.ModelContext) == [Test.MultiB, Test.MultiA]
    assert Core.plugins(name, Helyx.Provider) == [Test.Provider]

    registry = Core.sessions_registry(name)
    old = Process.whereis(registry)
    :ok = Supervisor.terminate_child(name, registry)
    {:ok, new} = Supervisor.restart_child(name, registry)
    assert new != old
    assert Core.plugins(name, Helyx.ModelContext) == [Test.MultiB, Test.MultiA]
  end

  # A sessions Registry without meta keys mimics the #465 window and raises like a missing table.
  test "missing PluginState or Registry meta raises ArgumentError" do
    name = unique_name()
    start_supervised!({Registry, keys: :unique, name: Core.sessions_registry(name)})

    assert_raise ArgumentError, fn -> Core.provider_ids(name) end
    assert_raise ArgumentError, fn -> Core.plugins(name, Helyx.Tool) end
    assert_raise ArgumentError, fn -> Core.recall_ms(name) end
    assert_raise ArgumentError, fn -> Core.provider_ids(:"#{name}_gone") end
  end

  test "rejects invalid plugin lists with deterministic precedence" do
    {p, a, b} = {Test.Provider, Test.MultiA, Test.MultiB}
    {no, child} = {Test.NoInterface, Test.MultiChild}

    cases = [
      {"mode violation", [p, Test.SingleA, Test.SingleB],
       {:mode_violation, Helyx.Compaction, [Test.SingleA, Test.SingleB]}},
      {"missing provider", [Test.SingleA], {:missing_plugin, Helyx.Provider}},
      {"empty list", [], {:missing_plugin, Helyx.Provider}},
      {"unset option", :unset, {:missing_plugin, Helyx.Provider}},
      {"not a plugin", [p, no], {:not_a_plugin, no}},
      {"nil plugins", nil, {:invalid_plugins, nil}},
      {"improper list", [p | a], {:invalid_plugins, [p | a]}},
      {"integer entry", [123], {:invalid_plugin, 123}},
      {"nil entry", [p, nil], {:invalid_plugin, nil}},
      {"Erlang module", [:lists], {:invalid_plugin, :lists}},
      {"missing module", [p, Test.Missing], {:invalid_plugin, Test.Missing}},
      {"bad before non-plugin", [no, 123], {:invalid_plugin, 123}},
      {"bad before duplicate", [a, a, 123], {:invalid_plugin, 123}},
      {"duplicate child", [p, child, child], {:duplicate_plugin, child}},
      {"duplicate non-plugin", [p, no, no], {:duplicate_plugin, no}},
      {"first repeat", [p, a, b, b, a], {:duplicate_plugin, b}}
    ]

    for {label, plugins, error} <- cases do
      opts = if plugins == :unset, do: [], else: [plugins: plugins]
      assert reject(opts) == {:error, error}, label
    end
  end

  test "validates provider ids at start and serves cached lookups without re-invoking id/0" do
    {p, bad} = {Test.Provider, Test.BadId}

    for {label, id_val, plugins, error} <- [
          {"non-binary id", 42, [p, bad], {:invalid_provider_id, bad}},
          {"duplicate id", "test", [p, Test.ProviderOther, bad],
           {:duplicate_provider_id, "test", [p, bad]}}
        ] do
      Process.put(:bad_id, id_val)
      assert reject(plugins: plugins) == {:error, error}, label
    end

    Process.delete(:bad_id)
    name = unique_name()
    start_supervised!({Core, name: name, plugins: [p, bad]})
    Process.put(:bad_id, :raise)

    assert Helyx.Provider.find(name, "bad_id") == {:ok, bad}
    assert Helyx.Provider.find(name, "test") == {:ok, p}
    assert Helyx.Provider.find(name, "none") == {:error, {:unknown_provider, "none"}}
  end

  @tag :tmp_dir
  test "sweep_temp_dirs removes dead-pid dirs only", %{tmp_dir: dir} do
    {dead_pid, 0} = System.cmd("sh", ["-c", "echo $$"])
    bg = fn pid -> Path.join(dir, "helyx-bg-#{String.trim(pid)}-#{Helyx.Session.Id.new()}") end

    [dead_dir, symlink_path] = [bg.(dead_pid), bg.(dead_pid)]
    live_dir = Helyx.Session.Server.Open.background_dir(Helyx.Session.Id.new(), dir)
    [unrelated_dir, target_dir] = [Path.join(dir, "helyx-preview"), Path.join(dir, "target")]

    for path <- [dead_dir, live_dir, unrelated_dir, target_dir], do: File.mkdir_p!(path)
    File.write!(Path.join(dead_dir, "run.out"), "stale")
    File.ln_s!(target_dir, symlink_path)

    assert :ok = Helyx.Session.Server.Open.sweep_temp_dirs(dir)
    refute File.exists?(dead_dir)
    assert File.dir?(live_dir) and File.dir?(unrelated_dir) and File.dir?(target_dir)
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(symlink_path)
  end
end
