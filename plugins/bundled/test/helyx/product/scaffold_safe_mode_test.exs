defmodule Helyx.Product.ScaffoldSafeModeTest do
  # Not async: exercises the generated single server's global `:approval_hook`
  # and `:product_tool` app envs.
  use ExUnit.Case, async: false

  alias Helyx.{Core, Message, ProductSupervisor, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Product.Scaffold
  alias Helyx.Provider.Fake
  alias Helyx.Tool.Product, as: ProductTool

  @moduletag :tmp_dir
  @moduletag :integration

  test "safe mode blocks product tools in new, cached, and in-flight sessions while chat runs",
       %{tmp_dir: dir} do
    name = "scaffold_safe_#{System.unique_integer([:positive])}"
    app = String.to_atom(name)
    mod = Module.concat([Macro.camelize(name)])
    assert {:ok, _} = Scaffold.generate(dir, name: name)

    for file <- ["#{name}/plugin.ex", "#{name}.ex", "#{name}/application.ex"] do
      compiled = for {m, _} <- Code.compile_file(Path.join([dir, "lib", file])), do: m

      on_exit(fn ->
        for m <- compiled do
          :code.purge(m)
          :code.delete(m)
        end
      end)
    end

    saved =
      for k <- [:approval_hook, :product_tool], do: {k, Application.get_env(:helyx_plugins, k)}

    Application.put_env(app, :providers, [Fake])
    # Pause an in-flight `greet` call on approval and verify startup preserves custom rules.
    rules = [[tool: "greet", action: :ask]]
    Application.put_env(:helyx_plugins, :approval_hook, default: :allow, rules: rules)

    on_exit(fn ->
      Application.delete_env(app, :providers)
      Enum.each(saved, &restore_helyx_env/1)
    end)

    assert {:ok, sup} = Module.concat(mod, :Application).start(:normal, [])
    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)

    core = Module.concat(mod, :Core)
    ps = Module.concat(mod, :ProductSupervisor)
    plugin = Module.concat(mod, :Plugin)

    assert plugin in Core.plugins(core, Helyx.Tool)
    assert ProductTool in Core.plugins(core, Helyx.Tool)
    approval = Core.plugin_config(core, :approval_hook)
    assert approval[:repo_root] == dir
    assert approval[:rules] == rules
    assert Application.get_env(:helyx_plugins, :product_tool) == nil

    # 1. Open a session before safe mode (caches `greet` in ToolRegistry and Hands).
    cached_session = start_greet_session(core, "cached", "c_cached", "Ada")

    # 2. Pause an in-flight `greet` call on the approval ask before entering safe mode.
    ask_session = start_greet_session(core, "in_flight", "c_ask", "Grace")
    :ok = Session.prompt(ask_session, "Greet Grace")
    assert_receive {:helyx_event, %{type: :ask, data: %{ask_id: ask_id}}}

    assert :ok = ProductSupervisor.enter_safe_mode(ps)
    assert ProductSupervisor.status(ps).mode == :safe
    refute plugin in Core.plugins(core, Helyx.Tool)
    assert ProductTool in Core.plugins(core, Helyx.Tool)

    # In-flight, cached, and brand-new sessions must all fail without running `greet`.
    assert {:error, :not_waiting} = Session.answer(ask_session, ask_id, %{"decision" => "allow"})
    assert_greet_blocked("c_ask", "Grace")

    :ok = Session.prompt(cached_session, "Greet Ada")
    assert_greet_blocked("c_cached", "Ada")

    fresh_session = start_greet_session(core, "fresh", "c_new", "Lin")
    :ok = Session.prompt(fresh_session, "Greet Lin")
    assert_greet_blocked("c_new", "Lin")

    # Chat and bare recovery tools stay active on the same Core while safe mode is active.
    :ok = Fake.script(core, "recover", [["Safe mode chat ready."]])
    {:ok, recover} = Session.start(core, model: "fake/recover", cwd: dir)
    rid = recover.id
    {:ok, _, _} = Session.subscribe(recover)
    :ok = Session.prompt(recover, "Diagnose")

    assert_receive {:helyx_event,
                    %{
                      session_id: ^rid,
                      type: :message_end,
                      data: %{message: %{role: :assistant} = reply}
                    }}

    assert Message.text(reply) == "Safe mode chat ready."
    assert_receive {:helyx_event, %{session_id: ^rid, type: :turn_end, data: %{outcome: :done}}}
    Supervisor.stop(sup)
  end

  defp start_greet_session(core, model, call_id, person) do
    call = %ToolCall{id: call_id, name: "greet", arguments: %{"name" => person}}
    :ok = Fake.script(core, model, [[call], ["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}", tools: ["greet"])
    {:ok, _, _} = Session.subscribe(session, answers: true)
    session
  end

  defp assert_greet_blocked(id, person) do
    assert_receive {:helyx_event,
                    %{type: :tool_execution_end, data: %{message: %{tool_call_id: ^id} = m}}}

    assert m.is_error
    refute Message.text(m) =~ "Hello, #{person}"
  end

  defp restore_helyx_env({key, nil}), do: Application.delete_env(:helyx_plugins, key)
  defp restore_helyx_env({key, val}), do: Application.put_env(:helyx_plugins, key, val)
end
