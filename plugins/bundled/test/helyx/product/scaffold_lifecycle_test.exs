defmodule Helyx.Product.ScaffoldLifecycleTest do
  # Not async: the generated app sets global `:approval_hook` and `:product_tool`,
  # and `Helyx.ProductSupervisor.reload_module/2` sets global compiler options.
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Helyx.Product.Scaffold
  alias Helyx.ProductSupervisor
  alias Helyx.Test.WireClient

  @moduletag :tmp_dir
  @token "lifecycle-secret"

  # One product from `helyx new` to a served wire op, with the edits that its
  # developer makes on the way: a wire extension, a live reload, a reload that
  # fails, safe mode, and the return to full mode — all on a single server.
  test "a generated product serves its extension through reloads and safe mode on a single server",
       %{tmp_dir: dir} do
    name = "scaffold_life_#{System.unique_integer([:positive])}"
    app = String.to_atom(name)
    root = Module.concat([Macro.camelize(name)])
    plugin = Module.concat(root, Plugin)
    core = Module.concat(root, Core)
    ps = Module.concat(root, :ProductSupervisor)

    assert {:ok, _} = Scaffold.generate(dir, name: name, platforms: ["server"])
    add_extension(dir, name, root)

    for file <- ~w(#{name}/plugin.ex #{name}.ex #{name}/wire.ex #{name}/application.ex) do
      compile_and_purge(Path.join([dir, "lib", file]))
    end

    prev_approval = Application.get_env(:helyx_plugins, :approval_hook)
    prev_product_tool = Application.get_env(:helyx_plugins, :product_tool)
    Application.put_env(app, :providers, [Helyx.Provider.Fake])
    Application.put_env(app, :server_token, @token)
    Application.delete_env(:helyx_plugins, :approval_hook)
    Application.delete_env(:helyx_plugins, :product_tool)

    on_exit(fn ->
      for key <- [:providers, :server_token], do: Application.delete_env(app, key)

      if prev_approval == nil,
        do: Application.delete_env(:helyx_plugins, :approval_hook),
        else: Application.put_env(:helyx_plugins, :approval_hook, prev_approval)

      if prev_product_tool == nil,
        do: Application.delete_env(:helyx_plugins, :product_tool),
        else: Application.put_env(:helyx_plugins, :product_tool, prev_product_tool)
    end)

    assert {:ok, sup} = Module.concat(root, Application).start(:normal, [])

    # Single Core holds both the product plugin and developer/product tools.
    tools = Helyx.Core.plugins(core, Helyx.Tool)
    assert plugin in tools

    for tool <- Helyx.ProductAgent.developer_tools() do
      assert tool in tools
    end

    assert Helyx.Core.plugins(core, Helyx.Hook) == [Helyx.Hook.Approval]

    # The extension of the product answers over the wire, with the token.
    port = root.port()
    assert is_integer(port) and port > 0
    assert {:close, 4401} = refused(port)
    socket = WireClient.open(port, @token)
    assert %{"sessions" => []} = ok(socket, "sessions.live", %{})
    greet = "#{name}.greet"
    assert %{"greeting" => "Hello, Ada, from " <> _} = ok(socket, greet, %{"name" => "Ada"})

    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             WireClient.request(socket, "bad", greet, %{"name" => 1})

    assert %{"ok" => false, "error" => %{"code" => "#{name}.no_name", "text" => "say who"}} ==
             Map.take(WireClient.request(socket, "empty", greet, %{"name" => ""}), ~w(ok error))

    # A live reload of a product module changes what the wire op answers.
    plugin_path = Path.join([dir, "lib", name, "plugin.ex"])
    source = File.read!(plugin_path)
    reloaded = String.replace(source, ~s("Hello, ), ~s("Good day, ))
    assert reloaded != source
    File.write!(plugin_path, reloaded)
    assert {:ok, [^plugin]} = reload(ps, plugin_path)
    assert %{"greeting" => "Good day, Ada, from " <> _} = ok(socket, greet, %{"name" => "Ada"})

    # A reload that fails leaves the live code: a syntax error, a compile
    # error, and a file whose second module fails after its first compiled.
    extra = Module.concat(root, Extra)

    for {broken, reason} <- [
          {String.replace(reloaded, "def name, do:", "def name, do do:"), :syntax},
          {String.replace(reloaded, ~s(def name, do: "greet"), "def name, do: missing()"),
           :compile},
          {String.replace(reloaded, ~s("Good day, ), ~s("Bad day, )) <>
             "\ndefmodule #{inspect(extra)} do\n  missing()\nend\n", :compile}
        ] do
      assert broken != reloaded
      File.write!(plugin_path, broken)
      assert {:error, error} = reload(ps, plugin_path)
      assert elem(error, 0) == reason
      assert %{mode: :full, last_error: {:reload, ^error}} = ProductSupervisor.status(ps)
      assert plugin.name() == "greet"
      refute Code.ensure_loaded?(extra)
      assert %{"greeting" => "Good day, Ada, from " <> _} = ok(socket, greet, %{"name" => "Ada"})
    end

    File.write!(plugin_path, reloaded)

    # Safe mode removes the product plugin from Core while keeping the listener,
    # bare approval hook, and developer/product tools alive on the same connection.
    assert :ok = ProductSupervisor.enter_safe_mode(ps)
    assert %{mode: :safe, running: false} = ProductSupervisor.status(ps)
    refute plugin in Helyx.Core.plugins(core, Helyx.Tool)
    assert Helyx.Tool.Product in Helyx.Core.plugins(core, Helyx.Tool)
    assert Helyx.Core.plugins(core, Helyx.Hook) == [Helyx.Hook.Approval]
    assert %{"sessions" => []} = ok(socket, "sessions.live", %{})

    assert :ok = ProductSupervisor.restart_full(ps)
    assert %{mode: :full, running: true} = ProductSupervisor.status(ps)
    assert Helyx.Core.plugins(core, Helyx.Tool) == tools
    assert %{"greeting" => "Good day, Lin, from " <> _} = ok(socket, greet, %{"name" => "Lin"})
    Supervisor.stop(sup)
  end

  test "single server runs product tool without nagging prompts, surfaces safe-mode errors to the agent, persists safe mode, and survives broken product plugins at boot",
       %{tmp_dir: dir} do
    name = "scaffold_recover_#{System.unique_integer([:positive])}"
    app = String.to_atom(name)
    root = Module.concat([Macro.camelize(name)])
    app_mod = Module.concat(root, Application)
    core = Module.concat(root, Core)
    ps = Module.concat(root, :ProductSupervisor)
    plugin = Module.concat(root, Plugin)

    assert {:ok, _} = Scaffold.generate(dir, name: name, platforms: ["server"])

    for file <- ~w(#{name}/plugin.ex #{name}.ex #{name}/application.ex) do
      compile_and_purge(Path.join([dir, "lib", file]))
    end

    prev_approval = Application.get_env(:helyx_plugins, :approval_hook)
    prev_product_tool = Application.get_env(:helyx_plugins, :product_tool)
    Application.put_env(app, :providers, [Helyx.Provider.Fake])
    Application.put_env(app, :server_token, @token)
    Application.delete_env(:helyx_plugins, :approval_hook)
    Application.delete_env(:helyx_plugins, :product_tool)

    on_exit(fn ->
      for key <- [:providers, :server_token], do: Application.delete_env(app, key)

      if prev_approval == nil,
        do: Application.delete_env(:helyx_plugins, :approval_hook),
        else: Application.put_env(:helyx_plugins, :approval_hook, prev_approval)

      if prev_product_tool == nil,
        do: Application.delete_env(:helyx_plugins, :product_tool),
        else: Application.put_env(:helyx_plugins, :product_tool, prev_product_tool)
    end)

    assert {:ok, sup} = app_mod.start(:normal, [])
    port = root.port()
    assert is_integer(port) and port > 0
    socket = WireClient.open(port, @token)
    assert %{"sessions" => []} = ok(socket, "sessions.live", %{})

    # The agent drives `product` actions on the single Core without nagging prompts.
    plugin_path = Path.join([dir, "lib", name, "plugin.ex"])
    updated_plugin = String.replace(File.read!(plugin_path), ~s("Hello, ), ~s("Hi, ))
    File.write!(plugin_path, updated_plugin)

    run_product_tool = fn args ->
      model = "prod_#{System.unique_integer([:positive])}"
      call = %Helyx.Message.ToolCall{id: "c1", name: "product", arguments: args}
      :ok = Helyx.Provider.Fake.script(core, model, [[call], ["Done."]])
      {:ok, session} = Helyx.Session.start(core, model: "fake/#{model}", cwd: dir)
      {:ok, _, _} = Helyx.Session.subscribe(session, answers: true)
      :ok = Helyx.Session.prompt(session, "run product action")
      refute_receive {:helyx_event, %{type: :ask}}, 200

      assert_receive {:helyx_event,
                      %{type: :tool_execution_end, data: %{message: %{tool_call_id: "c1"} = msg}}},
                     5_000

      assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
      {msg.is_error, Helyx.Message.text(msg)}
    end

    assert {false, status_text} = run_product_tool.(%{"action" => "status"})
    assert %{"mode" => "full", "running" => true} = JSON.decode!(status_text)

    {reload_res, _stderr} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        run_product_tool.(%{"action" => "reload", "path" => "lib/#{name}/plugin.ex"})
      end)

    assert {false, reload_text} = reload_res
    assert reload_text =~ inspect(plugin)
    assert {:ok, "Hi, Ada" <> _} = plugin.run(%{"name" => "Ada"}, dir)

    # Full mode omits the Runtime status section from ModelContext.ProductAgent.
    refute build_system(dir) =~ "## Runtime status"

    # enter_safe_mode persists .helyx/safe_mode across a full application restart
    # and automatically surfaces safe-mode status to ModelContext.ProductAgent.
    assert {false, "Entered safe mode."} = run_product_tool.(%{"action" => "enter_safe_mode"})
    assert File.regular?(root.safe_mode_file())
    assert %{"sessions" => _} = ok(socket, "sessions.live", %{})

    safe_system = build_system(dir)
    assert safe_system =~ "## Runtime status"
    assert safe_system =~ "Mode: safe"

    Supervisor.stop(sup)

    assert {:ok, sup2} = app_mod.start(:normal, [])
    assert %{mode: :safe, running: false, last_error: "manual"} = ProductSupervisor.status(ps)
    refute plugin in Helyx.Core.plugins(core, Helyx.Tool)

    restarted_system = build_system(dir)
    assert restarted_system =~ "## Runtime status"
    assert restarted_system =~ "Mode: safe (entered manually"
    assert restarted_system =~ "Do not call `restart_full`"

    # restart_full clears the marker, restores full mode, and clears the safe-mode context note.
    assert {false, "Restarted in full mode."} = run_product_tool.(%{"action" => "restart_full"})
    refute File.exists?(root.safe_mode_file())
    assert %{mode: :full, running: true, last_error: nil} = ProductSupervisor.status(ps)
    assert plugin in Helyx.Core.plugins(core, Helyx.Tool)
    refute build_system(dir) =~ "## Runtime status"

    # Stopping Core after recovering from a safe-mode boot triggers :rest_for_one
    # restart of Hub, WebSocket, and ProductSupervisor, which must stay in :full mode
    # (not snap back to :safe mode). Use Supervisor.stop/2 so Core shuts down its
    # Store child cleanly before the parent supervisor restarts it.
    core_pid_after_recovery = Process.whereis(core)
    ps_pid_after_recovery = Process.whereis(ps)

    ExUnit.CaptureLog.capture_log(fn ->
      :ok = Supervisor.stop(core_pid_after_recovery, :shutdown)

      wait_until(fn ->
        Process.whereis(core) not in [nil, core_pid_after_recovery] and
          Process.whereis(ps) not in [nil, ps_pid_after_recovery]
      end)
    end)

    assert %{mode: :full, running: true, last_error: nil} = ProductSupervisor.status(ps)
    assert plugin in Helyx.Core.plugins(core, Helyx.Tool)
    Supervisor.stop(sup2)

    # Boot resilience: a broken product plugin (not a valid Helyx plugin) does NOT crash OTP boot;
    # instead it records .helyx/safe_mode, starts Core bare, keeps WebSocket up, and feeds the
    # boot error into ModelContext.ProductAgent automatically.
    File.write!(plugin_path, """
    defmodule #{inspect(plugin)} do
      def broken_non_plugin, do: :oops
      def children, do: []
    end
    """)

    ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_file(plugin_path) end)

    assert {:ok, sup3} = app_mod.start(:normal, [])
    assert File.regular?(root.safe_mode_file())
    assert %{mode: :safe, running: false, last_error: boot_err} = ProductSupervisor.status(ps)
    assert boot_err =~ "boot_plugins_invalid"
    refute plugin in Helyx.Core.plugins(core, Helyx.Tool)
    assert Helyx.Tool.Product in Helyx.Core.plugins(core, Helyx.Tool)
    socket3 = WireClient.open(root.port(), @token)
    assert %{"sessions" => []} = ok(socket3, "sessions.live", %{})
    assert build_system(dir) =~ "Last error: boot_plugins_invalid"
    Supervisor.stop(sup3)
    File.rm!(root.safe_mode_file())

    # Boot resilience: a product plugin that exports child_spec/1 (whether it succeeds or raises)
    # is rejected into safe mode so product processes never run under Core outside ProductSupervisor.
    File.write!(plugin_path, """
    defmodule #{inspect(plugin)} do
      @behaviour Helyx.Tool

      @impl true
      def name, do: "greet"

      @impl true
      def description, do: "Greets."

      @impl true
      def parameters, do: %{"type" => "object", "properties" => %{}}

      @impl true
      def run(_args, _cwd), do: {:ok, "hi"}

      def child_spec(_opts),
        do: %{id: __MODULE__, start: {Agent, :start_link, [fn -> :leaked end]}}

      def children, do: []
    end
    """)

    ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_file(plugin_path) end)
    assert :ok = ProductSupervisor.validate_plugins(root.plugins(false))

    # Even with safe_mode_file: nil, the boot error is preserved in memory and shown to the agent.
    Application.put_env(app, :safe_mode_file, nil)
    on_exit(fn -> Application.delete_env(app, :safe_mode_file) end)

    {start_result, _log} =
      ExUnit.CaptureLog.with_log(fn -> app_mod.start(:normal, []) end)

    assert {:ok, sup4} = start_result

    assert %{mode: :safe, running: false, last_error: child_spec_err} =
             ProductSupervisor.status(ps)

    assert child_spec_err =~ "boot_plugins_invalid"
    assert child_spec_err =~ "exports child_spec/1"
    refute plugin in Helyx.Core.plugins(core, Helyx.Tool)
    socket4 = WireClient.open(root.port(), @token)
    assert %{"sessions" => []} = ok(socket4, "sessions.live", %{})
    assert build_system(dir) =~ "Last error: boot_plugins_invalid"
    Supervisor.stop(sup4)

    # Startup preserves malformed :approval_hook (fail-closed) and omits default: :allow on rule-only configs.
    malformed = %{default: :deny}
    Application.put_env(:helyx_plugins, :approval_hook, malformed)
    assert {:ok, sup5} = app_mod.start(:normal, [])
    assert Application.get_env(:helyx_plugins, :approval_hook) == malformed
    Supervisor.stop(sup5)

    Application.put_env(:helyx_plugins, :approval_hook, rules: [[tool: "read", action: :allow]])
    assert {:ok, sup6} = app_mod.start(:normal, [])
    merged = Application.get_env(:helyx_plugins, :approval_hook)
    assert merged[:repo_root] == dir
    assert merged[:bash_outside_repo] == :ask
    refute Keyword.has_key?(merged, :default)
    Supervisor.stop(sup6)
  end

  defp build_system(dir) do
    Helyx.ModelContext.ProductAgent.build(%Helyx.Context{},
      cwd: dir,
      home: dir,
      model: %Helyx.ModelRef{provider: "fake", model: "m1"},
      session_id: "s1"
    ).system
  end

  defp wait_until(fun, attempts \\ 50)
  defp wait_until(_fun, 0), do: flunk("condition was not met in time")

  defp wait_until(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(20)
      wait_until(fun, attempts - 1)
    end
  end

  defp compile_and_purge(path) do
    modules = for {m, _} <- Code.compile_file(path), do: m

    on_exit(fn ->
      for m <- modules do
        :code.purge(m)
        :code.delete(m)
      end
    end)

    modules
  end

  # The compiler writes its diagnostics to stderr; a test that passes shows none.
  defp reload(ps, path) do
    {result, _diagnostics} =
      ExUnit.CaptureIO.with_io(:stderr, fn -> ProductSupervisor.reload_module(ps, path) end)

    result
  end

  # What a developer adds to serve a product op: an extension module, and
  # its name in the options of the generated listener.
  defp add_extension(dir, name, root) do
    File.write!(Path.join([dir, "lib", name, "wire.ex"]), """
    defmodule #{inspect(root)}.Wire do
      @moduledoc false
      @behaviour Helyx.Transport.WebSocket.Extension

      @impl true
      def ops(_opts),
        do: %{"#{name}.greet" => %{access: :credential, params: %{"name" => {:required, :string}}}}

      @impl true
      def run("#{name}.greet", %{"name" => ""}, _env, _opts),
        do: {:error, "#{name}.no_name", "say who"}

      def run("#{name}.greet", values, _env, _opts) do
        {:ok, greeting} = #{inspect(root)}.Plugin.run(values, #{inspect(root)}.root())
        {:ok, %{"greeting" => greeting}}
      end
    end
    """)

    path = Path.join([dir, "lib", name, "application.ex"])
    source = File.read!(path)

    listener =
      String.replace(
        source,
        "authority: Helyx.Hub.authority(#{inspect(root)}.Hub),",
        "authority: Helyx.Hub.authority(#{inspect(root)}.Hub), extensions: [#{inspect(root)}.Wire],"
      )

    assert listener != source
    File.write!(path, listener)
  end

  defp ok(socket, op, params) do
    assert %{"ok" => true, "result" => result} = WireClient.request(socket, op, op, params)
    result
  end

  # A client with no proof of the token gets no welcome.
  defp refused(port, token \\ "wrong") do
    {:ok, socket} = WireClient.upgrade(port)
    WireClient.send_frame(socket, WireClient.hello(WireClient.challenge(socket), token))
    WireClient.until_close(socket)
  end
end
