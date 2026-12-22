defmodule Helyx.Product.ScaffoldSafeModeTest do
  # Not async: exercises the generated single server's global `:approval_hook`
  # and `:product_tool` app envs.
  use ExUnit.Case, async: false

  alias Helyx.Product.Scaffold

  @moduletag :tmp_dir
  @moduletag :integration

  test "safe mode blocks product tools in new, cached, and in-flight sessions while keeping chat and bare tools active on the same Core",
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
    # Configure an explicit ask rule on `greet` so we can pause an in-flight call
    # before entering safe mode, and verify startup preserves custom rules alongside repo_root.
    Application.put_env(:helyx_plugins, :approval_hook,
      default: :allow,
      rules: [[tool: "greet", action: :ask]]
    )

    on_exit(fn ->
      Application.delete_env(app, :providers)

      if prev_approval == nil,
        do: Application.delete_env(:helyx_plugins, :approval_hook),
        else: Application.put_env(:helyx_plugins, :approval_hook, prev_approval)

      if prev_product_tool == nil,
        do: Application.delete_env(:helyx_plugins, :product_tool),
        else: Application.put_env(:helyx_plugins, :product_tool, prev_product_tool)
    end)

    assert {:ok, sup} = Module.concat(mod, Application).start(:normal, [])

    core = Module.concat(mod, Core)
    ps = Module.concat(mod, ProductSupervisor)
    plugin = Module.concat(mod, Plugin)

    assert plugin in Helyx.Core.plugins(core, Helyx.Tool)
    assert Helyx.Tool.Product in Helyx.Core.plugins(core, Helyx.Tool)
    assert Application.get_env(:helyx_plugins, :approval_hook)[:repo_root] == dir

    assert Application.get_env(:helyx_plugins, :approval_hook)[:rules] == [
             [tool: "greet", action: :ask]
           ]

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
    assert Helyx.Tool.Product in Helyx.Core.plugins(core, Helyx.Tool)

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

    # Chat and bare recovery tools stay active on the same Core while safe mode is active.
    :ok = Helyx.Provider.Fake.script(core, "recover", [["Safe mode chat ready."]])
    {:ok, recover_session} = Helyx.Session.start(core, model: "fake/recover", cwd: dir)
    recover_id = recover_session.id
    {:ok, _, _} = Helyx.Session.subscribe(recover_session)
    :ok = Helyx.Session.prompt(recover_session, "Diagnose")

    assert_receive {:helyx_event,
                    %{
                      session_id: ^recover_id,
                      type: :message_end,
                      data: %{message: %{role: :assistant} = reply}
                    }},
                   5_000

    assert Helyx.Message.text(reply) == "Safe mode chat ready."

    assert_receive {:helyx_event,
                    %{session_id: ^recover_id, type: :turn_end, data: %{outcome: :done}}},
                   5_000

    Supervisor.stop(sup)
  end
end
