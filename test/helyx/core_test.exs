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
  test "missing Registry meta raises ArgumentError" do
    name = unique_name()
    start_supervised!({Registry, keys: :unique, name: Core.sessions_registry(name)})

    assert_raise ArgumentError, fn -> Core.provider_ids(name) end
    assert_raise ArgumentError, fn -> Core.plugins(name, Helyx.Tool) end
    assert_raise ArgumentError, fn -> Core.fetch_plugin_config(name, :a) end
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

  defmodule ConfigProvider do
    @moduledoc false
    @behaviour Helyx.Provider
    @impl true
    def ids(config), do: Map.get(config, :provider_ids, ["default"])
    @impl true
    def init(_model, _tools, _opts), do: {:ok, %{}}
    @impl true
    def request(_req, from, state), do: {:ok, [{:reply, from, :ok}], state}
    @impl true
    def info(_msg, state), do: {:ok, [], state}
  end

  defmodule ConfigHook do
    @moduledoc false
    @behaviour Helyx.Hook
    @impl true
    def limit(:before_tool, config), do: Map.get(config, :hook_limit, 1_000)
    @impl true
    def before_tool(_call), do: :allow
  end

  test "isolates per-Core plugin_config, validates shape, and passes it to ids/1 and limit/2" do
    for bad <- [nil, [], [a: 1], %{"str" => 1}, URI.parse("https://example.com")] do
      assert reject(plugins: [Test.Provider], plugin_config: bad) ==
               {:error, {:invalid_option, :plugin_config}}
    end

    assert reject(
             plugins: [Test.Provider, ConfigHook],
             plugin_config: %{hook_limit: 0}
           ) == {:error, {:invalid_hook_limit, ConfigHook}}

    core_a = unique_name()
    core_b = unique_name()

    start_supervised!(
      {Core,
       name: core_a,
       plugins: [ConfigProvider, ConfigHook],
       plugin_config: %{provider_ids: ["alpha"], hook_limit: 1_500, explicit_nil: nil}},
      id: core_a
    )

    start_supervised!(
      {Core,
       name: core_b,
       plugins: [ConfigProvider, ConfigHook],
       plugin_config: %{provider_ids: ["beta"], hook_limit: 2_500}},
      id: core_b
    )

    assert Helyx.Provider.find(core_a, "alpha") == {:ok, ConfigProvider}
    assert Helyx.Provider.find(core_a, "beta") == {:error, {:unknown_provider, "beta"}}
    assert Helyx.Provider.find(core_b, "beta") == {:ok, ConfigProvider}
    assert Core.provider_ids_for(core_a, ConfigProvider) == ["alpha"]
    assert Core.hooks(core_a) == %{before_tool: [{ConfigHook, 1_500}]}
    assert Core.hooks(core_b) == %{before_tool: [{ConfigHook, 2_500}]}

    # Explicit nil is stored and distinguishable from unset (:error).
    assert Core.fetch_plugin_config(core_a, :explicit_nil) == {:ok, nil}
    assert Core.fetch_plugin_config(core_a, :missing) == :error
    assert Core.plugin_config(core_a, :missing, :fallback) == :fallback
    assert Core.plugin_config(core_a, :explicit_nil, :fallback) == nil

    # Survives Sessions Registry restart; raises while PluginState is down.
    registry = Core.sessions_registry(core_a)
    :ok = Supervisor.terminate_child(core_a, registry)
    assert Core.fetch_plugin_config(core_a, :explicit_nil) == {:ok, nil}
    {:ok, _} = Supervisor.restart_child(core_a, registry)
    assert Core.fetch_plugin_config(core_a, :explicit_nil) == {:ok, nil}

    :ok = Supervisor.terminate_child(core_a, Helyx.Core.PluginState)
    assert_raise ArgumentError, fn -> Core.fetch_plugin_config(core_a, :explicit_nil) end
    {:ok, _} = Supervisor.restart_child(core_a, Helyx.Core.PluginState)
    assert Core.fetch_plugin_config(core_a, :explicit_nil) == {:ok, nil}
    assert Core.plugin_config(core_a, :hook_limit) == 1_500

    assert_raise ArgumentError, fn -> Core.fetch_plugin_config(:"#{core_a}_gone", :a) end
  end
end
