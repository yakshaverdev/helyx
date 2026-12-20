defmodule Helyx.CoreTest do
  use ExUnit.Case, async: true

  alias Helyx.Test

  defp boot(plugins) do
    name = :"core_#{System.unique_integer([:positive])}"
    Helyx.Core.start_link(name: name, plugins: plugins)
  end

  # A bad plugins value is an error tuple, never a raise, and Core does not
  # start (docs/agents/review-checklist.md, "Plugins and Core").
  defp reject(opts) do
    name = :"core_#{System.unique_integer([:positive])}"
    result = Helyx.Core.start_link([name: name] ++ opts)
    assert Process.whereis(name) == nil
    result
  end

  test "starts the process of a plugin with child_spec/1 under Core" do
    name = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: name, plugins: [Test.Provider, Test.MultiChild]})

    assert {Test.MultiChild, pid, :worker, _} =
             List.keyfind(Supervisor.which_children(name), Test.MultiChild, 0)

    assert Agent.get(pid, & &1) == [core: name]
  end

  test "boots with one plugin per single interface and two per multi interface, and lists them" do
    name = :"core_#{System.unique_integer([:positive])}"
    plugins = [Test.Provider, Test.SingleA, Test.MultiB, Test.MultiA]
    {:ok, _} = start_supervised({Helyx.Core, name: name, plugins: plugins})

    assert Helyx.Core.plugins(name, Helyx.Compaction) == [Test.SingleA]
    assert Helyx.Core.plugins(name, Helyx.ModelContext) == [Test.MultiB, Test.MultiA]
    assert Helyx.Core.plugins(name, Helyx.Provider) == [Test.Provider]
  end

  # #854: a session picks one with `:model_context`, the first by default.
  test "boots with two model context plugins and lists them in registration order" do
    name = :"core_#{System.unique_integer([:positive])}"
    plugins = [Test.Provider, Test.PrepareContext, Test.ModelContext]
    {:ok, _} = start_supervised({Helyx.Core, name: name, plugins: plugins})

    assert Helyx.Core.plugins(name, Helyx.ModelContext) == [
             Test.PrepareContext,
             Test.ModelContext
           ]
  end

  test "the plugin table survives a restart of the sessions Registry" do
    name = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Helyx.Core, name: name, plugins: [Test.Provider, Test.MultiA]})

    # Core starts the Registry again from its child spec.
    registry = Helyx.Core.sessions_registry(name)
    old = Process.whereis(registry)
    :ok = Supervisor.terminate_child(name, registry)
    {:ok, new} = Supervisor.restart_child(name, registry)
    assert new != old
    assert Helyx.Core.plugins(name, Helyx.ModelContext) == [Test.MultiA]
  end

  # A sessions table without the meta keys stands for the window that #465
  # saw. It gives the answer of a missing table.
  test "a sessions table without the meta keys raises ArgumentError, as a missing table does" do
    name = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: Helyx.Core.sessions_registry(name)})

    assert_raise ArgumentError, fn -> Helyx.Core.provider_ids(name) end
    assert_raise ArgumentError, fn -> Helyx.Core.plugins(name, Helyx.Tool) end
    assert_raise ArgumentError, fn -> Helyx.Core.provider_ids(:"#{name}_gone") end
  end

  for {name, plugins, error} <- [
        {"two plugins for a single interface", [Test.Provider, Test.SingleA, Test.SingleB],
         quote(do: {:mode_violation, Helyx.Compaction, [Test.SingleA, Test.SingleB]})},
        {"two compaction plugins", [Test.Provider, Test.Compaction, Test.PrepareCompaction],
         quote(do: {:mode_violation, Helyx.Compaction, _})},
        {"a missing provider", [Test.SingleA], quote(do: {:missing_plugin, Helyx.Provider})},
        {"an empty plugin list", [], quote(do: {:missing_plugin, Helyx.Provider})},
        {"a module that implements no interface", [Test.Provider, Test.NoInterface],
         quote(do: {:not_a_plugin, Test.NoInterface})},
        # The shape check of #517 runs before every other check.
        {"a value that is nil", nil, quote(do: {:invalid_plugins, nil})},
        {"a value that is a string", "Foo", quote(do: {:invalid_plugins, "Foo"})},
        {"an improper list", [Test.Provider | Test.MultiA],
         quote(do: {:invalid_plugins, [Test.Provider | Test.MultiA]})},
        {"an integer entry", [123], quote(do: {:invalid_plugin, 123})},
        {"a string entry", ["Foo"], quote(do: {:invalid_plugin, "Foo"})},
        {"a nil entry", [Test.Provider, nil], quote(do: {:invalid_plugin, nil})},
        {"an Erlang module", [:lists], quote(do: {:invalid_plugin, :lists})},
        {"a module that does not exist", [Test.Provider, Test.Missing],
         quote(do: {:invalid_plugin, Test.Missing})},
        {"a bad entry after a module that implements no interface", [Test.NoInterface, 123],
         quote(do: {:invalid_plugin, 123})},
        # A module listed twice is a mistake in product code (#522). The
        # check runs after the entry check and before every check that
        # calls the module.
        {"a plugin with a process listed twice",
         [Test.Provider, Test.MultiChild, Test.MultiChild],
         quote(do: {:duplicate_plugin, Test.MultiChild})},
        {"a provider listed twice", [Test.Provider, Test.Provider],
         quote(do: {:duplicate_plugin, Test.Provider})},
        {"a module that implements no interface listed twice",
         [Test.Provider, Test.NoInterface, Test.NoInterface],
         quote(do: {:duplicate_plugin, Test.NoInterface})},
        {"a bad entry listed twice", [Test.Provider, nil, nil],
         quote(do: {:invalid_plugin, nil})},
        {"a bad entry after a repeat", [Test.MultiA, Test.MultiA, 123],
         quote(do: {:invalid_plugin, 123})},
        {"the module of the first repeated entry",
         [Test.Provider, Test.MultiA, Test.MultiB, Test.MultiB, Test.MultiA],
         quote(do: {:duplicate_plugin, Test.MultiB})}
      ] do
    test "rejects #{name}" do
      assert {:error, unquote(error)} = reject(plugins: unquote(Macro.escape(plugins)))
    end
  end

  test "an unset plugins value is an empty list" do
    assert reject([]) == {:error, {:missing_plugin, Helyx.Provider}}
  end

  describe "provider ids (#169)" do
    test "an id/0 that is not a binary stops the start" do
      Process.put(:bad_id, 42)
      assert boot([Test.Provider, Test.BadId]) == {:error, {:invalid_provider_id, Test.BadId}}
    end

    test "two providers with one id stop the start and are both named" do
      # BadId takes the id "test" of Test.Provider.
      Process.put(:bad_id, "test")

      assert boot([Test.Provider, Test.ProviderOther, Test.BadId]) ==
               {:error, {:duplicate_provider_id, "test", [Test.Provider, Test.BadId]}}
    end

    test "a lookup reads the ids of the start and calls no plugin code" do
      name = :"core_#{System.unique_integer([:positive])}"
      start_supervised!({Helyx.Core, name: name, plugins: [Test.Provider, Test.BadId]})
      Process.put(:bad_id, :raise)

      assert Helyx.Provider.find(name, "bad_id") == {:ok, Test.BadId}
      assert Helyx.Provider.find(name, "test") == {:ok, Test.Provider}
      assert Helyx.Provider.find(name, "none") == {:error, {:unknown_provider, "none"}}
    end
  end

  describe "stale temp dir sweep" do
    @describetag :tmp_dir

    test "removes background dirs of dead OS pids while keeping live and unrelated entries", %{
      tmp_dir: dir
    } do
      {dead_pid, 0} = System.cmd("sh", ["-c", "echo $$"])
      dead_pid = String.trim(dead_pid)

      dead_dir = Path.join(dir, "helyx-bg-#{dead_pid}-#{Helyx.Session.Id.new()}")
      live_dir = Helyx.Session.Server.Open.background_dir(Helyx.Session.Id.new(), dir)
      unrelated_dir = Path.join(dir, "helyx-preview")
      target_dir = Path.join(dir, "target")
      symlink_path = Path.join(dir, "helyx-bg-#{dead_pid}-#{Helyx.Session.Id.new()}")

      for path <- [dead_dir, live_dir, unrelated_dir, target_dir], do: File.mkdir_p!(path)
      File.write!(Path.join(dead_dir, "run.out"), "stale")
      File.ln_s!(target_dir, symlink_path)

      assert :ok = Helyx.Session.Server.Open.sweep_temp_dirs(dir)

      refute File.exists?(dead_dir)
      assert File.dir?(live_dir)
      assert File.dir?(unrelated_dir)
      assert File.dir?(target_dir)
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(symlink_path)
    end
  end
end
