defmodule Helyx.Product.ScaffoldLifecycleTest do
  # Not async: the test exercises legacy global `:approval_hook` fallback,
  # and `Helyx.ProductSupervisor.reload_module/2` sets global compiler options.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [with_io: 2]
  import ExUnit.CaptureLog, only: [capture_log: 1, with_log: 1]
  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2, wait_until: 1]

  alias Helyx.{Core, Message, ModelRef, ProductAgent, ProductSupervisor, Session}
  alias Helyx.Hook.Approval
  alias Helyx.Message.ToolCall
  alias Helyx.ModelContext.ProductAgent, as: ProductAgentContext
  alias Helyx.Product.Scaffold
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient
  alias Helyx.Tool.Product, as: ProductTool

  @moduletag :integration
  @moduletag :tmp_dir
  @token "lifecycle-secret"

  # One generated product from `helyx new` through wire extensions, live/failed
  # reloads, product-tool actions, durable safe mode, `:rest_for_one` recovery,
  # boot resilience, and `:approval_hook` preservation.
  test "generated product serves extensions through reloads, safe mode, and boot recovery",
       %{tmp_dir: dir} do
    name = "scaffold_life_#{System.unique_integer([:positive])}"
    app = String.to_atom(name)
    root = Module.concat([Macro.camelize(name)])
    app_mod = Module.concat(root, :Application)
    core = Module.concat(root, :Core)
    plugin = Module.concat(root, :Plugin)
    ps = Module.concat(root, :ProductSupervisor)
    plugin_path = Path.join([dir, "lib", name, "plugin.ex"])

    assert {:ok, _} = Scaffold.generate(dir, name: name, platforms: ["server"])
    add_extension(dir, name, root)

    for file <- ~w(#{name}/plugin.ex #{name}.ex #{name}/wire.ex #{name}/application.ex) do
      compiled = for {m, _} <- Code.compile_file(Path.join([dir, "lib", file])), do: m

      on_exit(fn ->
        for m <- compiled do
          :code.purge(m)
          :code.delete(m)
        end
      end)
    end

    saved = for k <- [:approval_hook, :product_tool], do: {k, helyx_env(k)}
    Application.put_env(app, :providers, [Fake])
    Application.put_env(app, :server_token, @token)
    for k <- [:approval_hook, :product_tool], do: Application.delete_env(:helyx_plugins, k)

    on_exit(fn ->
      for k <- [:providers, :server_token, :safe_mode_file], do: Application.delete_env(app, k)
      Enum.each(saved, &restore_helyx_env/1)
    end)

    sup = start_app!(app_mod)

    # Single Core holds both the product plugin and developer/product tools.
    tools = Core.plugins(core, Helyx.Tool)
    assert plugin in tools
    for tool <- ProductAgent.developer_tools(), do: assert(tool in tools)
    assert Core.plugins(core, Helyx.Hook) == [Approval]

    # The product extension answers over the authenticated wire.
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
    source = File.read!(plugin_path)
    reloaded = String.replace(source, ~s("Hello, ), ~s("Good day, ))
    assert reloaded != source
    File.write!(plugin_path, reloaded)
    assert {:ok, [^plugin]} = reload(ps, plugin_path)
    assert %{"greeting" => "Good day, Ada, from " <> _} = ok(socket, greet, %{"name" => "Ada"})

    # Failed reloads leave live code intact (syntax, compile, and partial-file compile).
    extra = Module.concat(root, :Extra)

    broken_cases = [
      {String.replace(reloaded, "def name, do:", "def name, do do:"), :syntax},
      {String.replace(reloaded, ~s(def name, do: "greet"), "def name, do: missing()"), :compile},
      {String.replace(reloaded, ~s("Good day, ), ~s("Bad day, )) <>
         "\ndefmodule #{inspect(extra)} do\n  missing()\nend\n", :compile}
    ]

    for {broken, reason} <- broken_cases do
      assert broken != reloaded
      File.write!(plugin_path, broken)
      assert {:error, error} = reload(ps, plugin_path)
      assert elem(error, 0) == reason
      assert %{mode: :full, last_error: {:reload, ^error}} = ProductSupervisor.status(ps)
      assert plugin.name() == "greet"
      refute Code.ensure_loaded?(extra)
      assert %{"greeting" => "Good day, Ada, from " <> _} = ok(socket, greet, %{"name" => "Ada"})
    end

    # Agent drives `product` actions on the single Core without nagging prompts.
    valid_plugin = String.replace(reloaded, ~s("Good day, ), ~s("Hi, ))
    File.write!(plugin_path, valid_plugin)
    assert {false, status_text} = run_product_tool(core, dir, %{"action" => "status"})
    assert %{"mode" => "full", "running" => true} = JSON.decode!(status_text)

    reload_args = %{"action" => "reload", "path" => "lib/#{name}/plugin.ex"}
    {reload_res, _} = with_io(:stderr, fn -> run_product_tool(core, dir, reload_args) end)
    assert {false, reload_text} = reload_res
    assert reload_text =~ inspect(plugin)
    assert {:ok, "Hi, Ada" <> _} = plugin.run(%{"name" => "Ada"}, dir)

    # Full mode omits Runtime status; enter_safe_mode persists marker and keeps the wire up.
    refute build_system(core, dir) =~ "## Runtime status"

    assert {false, "Entered safe mode."} =
             run_product_tool(core, dir, %{"action" => "enter_safe_mode"})

    assert File.regular?(root.safe_mode_file())
    assert %{mode: :safe, running: false} = ProductSupervisor.status(ps)
    refute plugin in Core.plugins(core, Helyx.Tool)
    assert ProductTool in Core.plugins(core, Helyx.Tool)
    assert Core.plugins(core, Helyx.Hook) == [Approval]
    assert %{"sessions" => _} = ok(socket, "sessions.live", %{})

    safe_system = build_system(core, dir)
    assert safe_system =~ "## Runtime status"
    assert safe_system =~ "Mode: safe"

    # Live full -> safe -> full recovery re-enables plugins on the same open wire connection.
    assert {false, "Restarted in full mode."} =
             run_product_tool(core, dir, %{"action" => "restart_full"})

    assert %{mode: :full, running: true} = ProductSupervisor.status(ps)
    assert Core.plugins(core, Helyx.Tool) == tools
    assert %{"greeting" => "Hi, Lin, from " <> _} = ok(socket, greet, %{"name" => "Lin"})

    # Re-enter safe mode so the marker persists across a full supervisor restart.
    assert {false, "Entered safe mode."} =
             run_product_tool(core, dir, %{"action" => "enter_safe_mode"})

    Supervisor.stop(sup)

    # Safe mode persists across a full restart; restart_full restores full mode on same socket.
    sup2 = start_app!(app_mod)
    assert %{mode: :safe, running: false, last_error: "manual"} = ProductSupervisor.status(ps)
    refute plugin in Core.plugins(core, Helyx.Tool)

    restarted_system = build_system(core, dir)
    assert restarted_system =~ "## Runtime status"
    assert restarted_system =~ "Mode: safe (entered manually"
    assert restarted_system =~ "Do not call `restart_full`"

    socket2 = WireClient.open(root.port(), @token)
    assert %{"sessions" => []} = ok(socket2, "sessions.live", %{})

    assert {false, "Restarted in full mode."} =
             run_product_tool(core, dir, %{"action" => "restart_full"})

    refute File.exists?(root.safe_mode_file())
    assert %{mode: :full, running: true, last_error: nil} = ProductSupervisor.status(ps)
    assert Core.plugins(core, Helyx.Tool) == tools
    refute build_system(core, dir) =~ "## Runtime status"
    assert %{"greeting" => "Hi, Lin, from " <> _} = ok(socket2, greet, %{"name" => "Lin"})

    # Stopping Core after recovery triggers :rest_for_one restart and stays in :full mode.
    core_pid = Process.whereis(core)
    ps_pid = Process.whereis(ps)

    capture_log(fn ->
      :ok = Supervisor.stop(core_pid, :shutdown)

      wait_until(fn ->
        Process.whereis(core) not in [nil, core_pid] and Process.whereis(ps) not in [nil, ps_pid]
      end)
    end)

    assert %{mode: :full, running: true, last_error: nil} = ProductSupervisor.status(ps)
    assert plugin in Core.plugins(core, Helyx.Tool)
    Supervisor.stop(sup2)

    # Boot resilience: a non-plugin drops to safe mode with marker instead of crashing OTP boot.
    recompile_plugin(plugin_path, """
    defmodule #{inspect(plugin)} do
      def broken_non_plugin, do: :oops
      def children, do: []
    end
    """)

    sup3 = start_app!(app_mod)
    assert File.regular?(root.safe_mode_file())
    assert_boot_safe_mode(root, core, ps, plugin, dir)
    Supervisor.stop(sup3)
    File.rm!(root.safe_mode_file())

    # Boot resilience: child_spec/1 plugins drop to safe mode even when safe_mode_file is nil.
    leaked = """
      def child_spec(_), do: %{id: __MODULE__, start: {Agent, :start_link, [fn -> :leaked end]}}
      def children, do: []
    """

    child_spec_plugin = String.replace(valid_plugin, "  def children, do: []\n", leaked)
    assert child_spec_plugin != valid_plugin
    recompile_plugin(plugin_path, child_spec_plugin)
    assert :ok = ProductSupervisor.validate_plugins(root.plugins(false))

    Application.put_env(app, :safe_mode_file, nil)
    {sup4, _log} = with_log(fn -> start_app!(app_mod) end)
    boot_note = assert_boot_safe_mode(root, core, ps, plugin, dir)
    assert boot_note =~ "exports child_spec/1"
    Supervisor.stop(sup4)

    # Startup scopes :approval_hook and :product_tool to Core without mutating global env,
    # preserving malformed :approval_hook and omitting :default on rule-only configs.
    assert helyx_env(:product_tool) == nil
    malformed = %{default: :deny}
    Application.put_env(:helyx_plugins, :approval_hook, malformed)
    sup5 = start_app!(app_mod)
    assert Core.plugin_config(core, :approval_hook) == malformed
    assert helyx_env(:product_tool) == nil
    Supervisor.stop(sup5)

    Application.put_env(:helyx_plugins, :approval_hook, rules: [[tool: "read", action: :allow]])
    sup6 = start_app!(app_mod)
    merged = Core.plugin_config(core, :approval_hook)
    assert merged[:repo_root] == dir
    assert merged[:bash_outside_repo] == :ask
    refute Keyword.has_key?(merged, :default)
    assert helyx_env(:approval_hook) == [rules: [[tool: "read", action: :allow]]]
    Supervisor.stop(sup6)

    # App-scoped :approval_hook takes precedence over legacy global :helyx_plugins config.
    Application.put_env(app, :approval_hook, default: :deny, repo_root: dir)
    on_exit(fn -> Application.delete_env(app, :approval_hook) end)
    sup7 = start_app!(app_mod)
    assert Core.plugin_config(core, :approval_hook) == [default: :deny, repo_root: dir]
    Supervisor.stop(sup7)
  end

  defp helyx_env(key), do: Application.get_env(:helyx_plugins, key)

  defp start_app!(app_mod) do
    assert {:ok, sup} = app_mod.start(:normal, [])
    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)
    sup
  end

  defp restore_helyx_env({key, nil}), do: Application.delete_env(:helyx_plugins, key)
  defp restore_helyx_env({key, val}), do: Application.put_env(:helyx_plugins, key, val)

  defp recompile_plugin(path, source) do
    File.write!(path, source)
    with_io(:stderr, fn -> Code.compile_file(path) end)
  end

  defp assert_boot_safe_mode(root, core, ps, plugin, dir) do
    assert %{mode: :safe, running: false, last_error: boot_err} = ProductSupervisor.status(ps)
    assert boot_err =~ "boot_plugins_invalid"
    refute plugin in Core.plugins(core, Helyx.Tool)
    assert ProductTool in Core.plugins(core, Helyx.Tool)
    socket = WireClient.open(root.port(), @token)
    assert %{"sessions" => []} = ok(socket, "sessions.live", %{})
    assert build_system(core, dir) =~ "Last error: boot_plugins_invalid"
    boot_err
  end

  defp run_product_tool(core, dir, args) do
    model = "prod_#{System.unique_integer([:positive])}"
    call = %ToolCall{id: "c1", name: "product", arguments: args}
    :ok = Fake.script(core, model, [[call], ["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
    {:ok, _, _} = Session.subscribe(session, answers: true)
    :ok = Session.prompt(session, "run product action")
    # Dev defaults allow `product` tool calls without prompting the user.
    events = collect_until(:turn_end)
    assert of_type(events, :ask) == []
    [%{message: %{tool_call_id: "c1"} = msg}] = of_type(events, :tool_execution_end)
    {msg.is_error, Message.text(msg)}
  end

  defp build_system(core, dir) do
    model = %ModelRef{provider: "fake", model: "m1"}
    opts = [core: core, cwd: dir, home: dir, model: model, session_id: "s1"]
    ProductAgentContext.build(%Helyx.Context{}, opts).system
  end

  # The compiler writes its diagnostics to stderr; a passing test shows none.
  defp reload(ps, path),
    do: elem(with_io(:stderr, fn -> ProductSupervisor.reload_module(ps, path) end), 0)

  # Adds a product wire extension module and registers it on the generated listener.
  defp add_extension(dir, name, root) do
    File.write!(Path.join([dir, "lib", name, "wire.ex"]), """
    defmodule #{inspect(root)}.Wire do
      @moduledoc false
      @behaviour Helyx.Transport.WebSocket.Extension
      @impl true
      def ops(_) do
        %{"#{name}.greet" => %{access: :credential, params: %{"name" => {:required, :string}}}}
      end
      @impl true
      def run("#{name}.greet", %{"name" => ""}, _, _), do: {:error, "#{name}.no_name", "say who"}
      def run("#{name}.greet", values, _, _) do
        {:ok, msg} = #{inspect(root)}.Plugin.run(values, #{inspect(root)}.root())
        {:ok, %{"greeting" => msg}}
      end
    end
    """)

    path = Path.join([dir, "lib", name, "application.ex"])
    source = File.read!(path)
    auth = "authority: Helyx.Hub.authority(#{inspect(root)}.Hub),"
    listener = String.replace(source, auth, "#{auth} extensions: [#{inspect(root)}.Wire],")
    assert listener != source
    File.write!(path, listener)
  end

  defp ok(socket, op, params) do
    assert %{"ok" => true, "result" => result} = WireClient.request(socket, op, op, params)
    result
  end

  # A client without proof of the server token is closed before welcome.
  defp refused(port) do
    {:ok, socket} = WireClient.upgrade(port)
    WireClient.send_frame(socket, WireClient.hello(WireClient.challenge(socket), "wrong"))
    WireClient.until_close(socket)
  end
end
