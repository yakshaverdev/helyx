defmodule Helyx.HookTest do
  # Hook plugin checks at Core start (docs/features/hooks.md, docs/features/before-settle.md).
  # Not async: `Helyx.Test.Hook.Limit` reads its limit from a shared persistent term.
  use ExUnit.Case, async: false

  alias Helyx.Core
  alias Helyx.Test.{Hook, Provider}

  defp start(plugins) do
    name = :"hook_core_#{System.unique_integer([:positive])}"
    Core.start_link(name: name, plugins: plugins)
  end

  defp hooks_of(plugins) do
    assert {:ok, pid} = start(plugins)
    {:registered_name, core} = Process.info(pid, :registered_name)
    hooks = Core.hooks(core)
    Supervisor.stop(pid)
    hooks
  end

  defp hook_named(name, point) do
    module = String.to_atom(name)

    body =
      quote do
        @behaviour Helyx.Hook
        def limit(_point), do: 1_000
        def unquote(point)(_input), do: :settle
      end

    Module.create(module, body, Macro.Env.location(__ENV__))
    module
  end

  test "registers hooks per point in plugin order with limits, or empty when none" do
    assert hooks_of([Provider]) == %{}

    assert hooks_of([Provider, Hook.B, Hook.BeforeOnly, Hook.A]) == %{
             before_tool: [{Hook.B, 2_000}, {Hook.BeforeOnly, 1}, {Hook.A, 2_000}],
             after_tool: [{Hook.B, 2_000}, {Hook.A, 2_000}]
           }
  end

  test "rejects hook plugins missing points or limit/1" do
    # Compiled here so the missing-callback warning stays out of the build.
    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      Code.compile_string("""
      defmodule Helyx.Test.Hook.NoLimitFn do
        @behaviour Helyx.Hook
        def before_tool(_input), do: :allow
      end
      """)
    end)

    no_limit_fn = Helyx.Test.Hook.NoLimitFn

    cases = [
      {"no point", Hook.NoPoint, {:no_hook_point, Hook.NoPoint}},
      {"non-integer limit", Hook.NoLimit, {:invalid_hook_limit, Hook.NoLimit}},
      {"missing limit/1", no_limit_fn, {:invalid_hook_limit, no_limit_fn}}
    ]

    for {label, mod, reason} <- cases do
      assert start([Provider, mod]) == {:error, reason}, label
    end
  end

  test "enforces 1..600,000 ms limit bounds for tool and before_settle hooks" do
    for {mod, point} <- [{Hook.Limit, :after_tool}, {Hook.SettleLimit, :before_settle}],
        ms <- [1, 600_000] do
      :persistent_term.put({Hook.Limit, :ms}, ms)
      assert hooks_of([Provider, mod]) == %{point => [{mod, ms}]}, "#{inspect(mod)} ms=#{ms}"
    end

    bad =
      [{Hook.Limit, -1}, {Hook.Limit, 1.0}] ++
        for(mod <- [Hook.Limit, Hook.SettleLimit], ms <- [0, 600_001], do: {mod, ms})

    for {mod, ms} <- bad do
      :persistent_term.put({Hook.Limit, :ms}, ms)
      label = "#{inspect(mod)} ms=#{inspect(ms)}"
      assert start([Provider, mod]) == {:error, {:invalid_hook_limit, mod}}, label
    end
  end

  test "rejects a before_settle hook whose name exceeds 256 bytes" do
    # Two-byte characters yield 256 and 257 byte `inspect/1` names.
    at = hook_named("Elixir.Helyx.Test.Hook.NN" <> String.duplicate("é", 114), :before_settle)
    over = hook_named("Elixir.Helyx.Test.Hook.NNa" <> String.duplicate("é", 114), :before_settle)
    tool = hook_named("Elixir.Helyx.Test.Hook.NNb" <> String.duplicate("é", 114), :before_tool)
    assert {byte_size(inspect(at)), byte_size(inspect(over))} == {256, 257}

    assert hooks_of([Provider, at]) == %{before_settle: [{at, 1_000}]}
    assert start([Provider, over]) == {:error, {:invalid_hook_name, over}}
    # Origin-id byte cap applies only to `before_settle`.
    assert is_map(hooks_of([Provider, tool]))
  end
end
