defmodule Helyx.Product.ScaffoldSafeModeTest do
  # Not async: exercises the generated repair composition's global
  # `:approval_hook` edit guard configuration alongside `Helyx.Hook.Approval`.
  use ExUnit.Case, async: false

  alias Helyx.Product.Scaffold

  @moduletag :tmp_dir

  test "safe-mode probe blocks product tools in new, cached, and in-flight sessions while keeping repair chat independent",
       %{tmp_dir: dir} do
    name = "scaffold_safe_#{System.unique_integer([:positive])}"
    mod = Module.concat([Macro.camelize(name)])
    assert {:ok, _} = Scaffold.generate(dir, name: name)

    for file <- ["#{name}/plugin.ex", "#{name}.ex", "#{name}/application.ex"],
        do: Code.compile_file(Path.join([dir, "lib", file]))

    app = String.to_atom(name)
    prev_approval = Application.get_env(:helyx_plugins, :approval_hook)
    prev_product_tool = Application.get_env(:helyx_plugins, :product_tool)
    Application.put_env(app, :providers, [Helyx.Provider.Fake])
    Application.put_env(app, :repair, true)

    on_exit(fn ->
      Application.delete_env(app, :providers)
      Application.delete_env(app, :repair)

      if prev_approval == nil,
        do: Application.delete_env(:helyx_plugins, :approval_hook),
        else: Application.put_env(:helyx_plugins, :approval_hook, prev_approval)

      if prev_product_tool == nil,
        do: Application.delete_env(:helyx_plugins, :product_tool),
        else: Application.put_env(:helyx_plugins, :product_tool, prev_product_tool)
    end)

    assert {:ok, sup} = Module.concat(mod, Application).start(:normal, [])

    core = Module.concat(mod, Core)
    repair_core = Module.concat(mod, RepairCore)
    ps = Module.concat(mod, ProductSupervisor)
    plugin = Module.concat(mod, Plugin)

    assert plugin in Helyx.Core.plugins(core, Helyx.Tool)
    refute plugin in Helyx.Core.plugins(repair_core, Helyx.Tool)
    assert Application.get_env(:helyx_plugins, :approval_hook)[:repo_root] == dir

    # 1. Start a session BEFORE safe mode (caches `greet` in ToolRegistry and Hands).
    call_cached = %Helyx.Message.ToolCall{
      id: "c_cached",
      name: "greet",
      arguments: %{"name" => "Ada"}
    }

    :ok = Helyx.Provider.Fake.script(core, "cached", [[call_cached], ["Done."]])
    {:ok, cached_session} = Helyx.Session.start(core, model: "fake/cached", tools: ["greet"])
    {:ok, _, _} = Helyx.Session.subscribe(cached_session, answers: true)

    # 2. Start a second session whose `greet` call is paused on the approval ask.
    call_ask = %Helyx.Message.ToolCall{
      id: "c_ask",
      name: "greet",
      arguments: %{"name" => "Grace"}
    }

    :ok = Helyx.Provider.Fake.script(core, "in_flight", [[call_ask], ["Done."]])
    {:ok, ask_session} = Helyx.Session.start(core, model: "fake/in_flight", tools: ["greet"])
    {:ok, _, _} = Helyx.Session.subscribe(ask_session, answers: true)
    :ok = Helyx.Session.prompt(ask_session, "Greet Grace")
    assert_receive {:helyx_event, %{type: :ask, data: %{ask_id: ask_id}}}, 5_000

    # Enter safe mode on the running product.
    assert :ok = Helyx.ProductSupervisor.enter_safe_mode(ps)
    assert Helyx.ProductSupervisor.status(ps).mode == :safe
    refute plugin in Helyx.Core.plugins(core, Helyx.Tool)

    # The in-flight `greet` call must fail without executing `greet`.
    assert {:error, :not_waiting} =
             Helyx.Session.answer(ask_session, ask_id, %{"decision" => "allow"})

    assert_receive {:helyx_event,
                    %{
                      type: :tool_execution_end,
                      data: %{message: %{tool_call_id: "c_ask"} = ask_msg}
                    }},
                   5_000

    assert ask_msg.is_error
    refute Helyx.Message.text(ask_msg) =~ "Hello, Grace"

    # The already-open session with cached registry must NOT execute `greet`.
    :ok = Helyx.Session.prompt(cached_session, "Greet Ada")

    assert_receive {:helyx_event,
                    %{
                      type: :tool_execution_end,
                      data: %{message: %{tool_call_id: "c_cached"} = cached_msg}
                    }},
                   5_000

    assert cached_msg.is_error
    refute Helyx.Message.text(cached_msg) =~ "Hello, Ada"

    # A brand new session started in safe mode must NOT execute `greet`.
    call_new = %Helyx.Message.ToolCall{
      id: "c_new",
      name: "greet",
      arguments: %{"name" => "Lin"}
    }

    :ok = Helyx.Provider.Fake.script(core, "fresh", [[call_new], ["Done."]])
    {:ok, fresh_session} = Helyx.Session.start(core, model: "fake/fresh", tools: ["greet"])
    {:ok, _, _} = Helyx.Session.subscribe(fresh_session, answers: true)
    :ok = Helyx.Session.prompt(fresh_session, "Greet Lin")

    assert_receive {:helyx_event,
                    %{
                      type: :tool_execution_end,
                      data: %{message: %{tool_call_id: "c_new"} = fresh_msg}
                    }},
                   5_000

    assert fresh_msg.is_error
    refute Helyx.Message.text(fresh_msg) =~ "Hello, Lin"

    # Repair chat remains independent and functional while safe mode is active.
    :ok = Helyx.Provider.Fake.script(repair_core, "repair", [["Repair ready."]])
    {:ok, repair_session} = Helyx.Session.start(repair_core, model: "fake/repair")
    {:ok, _, _} = Helyx.Session.subscribe(repair_session)
    :ok = Helyx.Session.prompt(repair_session, "Diagnose")
    assert_receive {:helyx_event, %{type: :turn_end}}, 5_000

    Supervisor.stop(sup)
  end

  test "ejected base plugins do not duplicate and ejected developer tools do not leak into domain Core",
       %{tmp_dir: dir} do
    suffix = System.unique_integer([:positive])
    name = "crmej#{suffix}"
    target = Path.join(dir, name)
    mod_name = Macro.camelize(name)
    app_atom = String.to_atom(name)

    {:ok, _files} = Scaffold.generate(target, name: name, platforms: ["server"], plugins: [])
    Application.put_env(app_atom, :providers, [Helyx.Provider.Fake])
    on_exit(fn -> Application.delete_env(app_atom, :providers) end)

    # Eject hook/approval (in base_plugins) and tool/bash (developer tool NOT in base_plugins).
    {:ok, approval_entry} =
      Helyx.Eject.eject(target, "hook/approval", approve: fn _ -> :allow end)

    {:ok, bash_entry} =
      Helyx.Eject.eject(target, "tool/bash", approve: fn _ -> :allow end)

    ejected_mods =
      for entry <- [approval_entry, bash_entry],
          {m, _} <- Code.compile_file(Path.join(target, entry.destination)),
          do: m

    root_mods =
      for file <- ["lib/#{name}/plugin.ex", "lib/#{name}.ex", "lib/#{name}/application.ex"],
          {m, _} <- Code.compile_file(Path.join(target, file)),
          do: m

    on_exit(fn ->
      for m <- root_mods ++ ejected_mods do
        :code.purge(m)
        :code.delete(m)
      end
    end)

    root_mod = Module.concat([mod_name])
    app_mod = Module.concat(root_mod, Application)
    core_mod = Module.concat(root_mod, Core)
    ps_mod = Module.concat(root_mod, ProductSupervisor)
    approval_mod = String.to_existing_atom("Elixir." <> approval_entry.module)
    bash_mod = String.to_existing_atom("Elixir." <> bash_entry.module)

    plugins = root_mod.plugins(false)
    assert Enum.count(plugins, &(&1 == approval_mod)) == 1
    refute Helyx.Hook.Approval in plugins
    refute bash_mod in plugins
    refute bash_mod in root_mod.product_plugins()
    refute approval_mod in root_mod.product_plugins()
    assert {Helyx.Hook.Approval, approval_mod} in root_mod.plugin_replacements()

    # 1. Normal full boot -> enter_safe_mode restores Helyx.Hook.Approval (never empty hooks)
    #    -> restart_full swaps back to approval_mod (never doubled).
    assert {:ok, sup1} = app_mod.start(:normal, [])

    try do
      assert Helyx.Core.plugins(core_mod, Helyx.Hook) == [approval_mod]

      assert :ok = Helyx.ProductSupervisor.enter_safe_mode(ps_mod)
      assert Helyx.Core.plugins(core_mod, Helyx.Hook) == [Helyx.Hook.Approval]

      assert :ok = Helyx.ProductSupervisor.restart_full(ps_mod)
      assert Helyx.Core.plugins(core_mod, Helyx.Hook) == [approval_mod]
    after
      Supervisor.stop(sup1)
    end

    # 2. Bare safe boot -> Helyx.Hook.Approval active -> restart_full swaps cleanly
    #    to approval_mod without doubling hooks.
    Application.put_env(app_atom, :safe_mode, true)
    on_exit(fn -> Application.delete_env(app_atom, :safe_mode) end)

    assert {:ok, sup2} = app_mod.start(:normal, [])

    try do
      assert Helyx.Core.plugins(core_mod, Helyx.Hook) == [Helyx.Hook.Approval]

      assert :ok = Helyx.ProductSupervisor.restart_full(ps_mod)
      assert Helyx.Core.plugins(core_mod, Helyx.Hook) == [approval_mod]
      refute bash_mod in Helyx.Core.plugins(core_mod, Helyx.Tool)
    after
      Supervisor.stop(sup2)
    end
  end
end
