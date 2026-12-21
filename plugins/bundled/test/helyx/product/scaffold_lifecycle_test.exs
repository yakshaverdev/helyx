defmodule Helyx.Product.ScaffoldLifecycleTest do
  # Not async: the repair composition sets the global `:approval_hook`, and
  # `Helyx.ProductSupervisor.reload_module/2` sets global compiler options.
  use ExUnit.Case, async: false

  alias Helyx.Product.Scaffold
  alias Helyx.ProductSupervisor
  alias Helyx.Test.WireClient

  @moduletag :tmp_dir
  @token "lifecycle-secret"
  @repair_token "lifecycle-repair-secret"

  # One product from `helyx new` to a served wire op, with the edits that its
  # developer makes on the way: an ejected plugin, a wire extension, a live
  # reload, a reload that fails, safe mode, and the return to full mode.
  test "a generated product serves its extension through reloads and safe mode",
       %{tmp_dir: dir} do
    name = "scaffold_life_#{System.unique_integer([:positive])}"
    app = String.to_atom(name)
    root = Module.concat([Macro.camelize(name)])
    plugin = Module.concat(root, Plugin)
    core = Module.concat(root, Core)
    repair_core = Module.concat(root, RepairCore)
    ps = Module.concat(root, :ProductSupervisor)

    assert {:ok, _} = Scaffold.generate(dir, name: name, platforms: ["server"])

    {:ok, approval_entry} =
      Helyx.Eject.eject(dir, "hook/approval", approve: fn _ -> :allow end)

    add_extension(dir, name, root)

    compile_and_purge(Path.join(dir, approval_entry.destination))

    for file <- ~w(#{name}/plugin.ex #{name}.ex #{name}/wire.ex #{name}/application.ex) do
      compile_and_purge(Path.join([dir, "lib", file]))
    end

    approval = String.to_existing_atom("Elixir." <> approval_entry.module)
    prev_approval = Application.get_env(:helyx_plugins, :approval_hook)
    prev_product_tool = Application.get_env(:helyx_plugins, :product_tool)
    Application.put_env(app, :providers, [Helyx.Provider.Fake])
    Application.put_env(app, :repair, true)
    Application.put_env(app, :server_token, @token)
    Application.put_env(app, :repair_token, @repair_token)

    on_exit(fn ->
      for key <- [:providers, :repair, :server_token, :repair_token],
          do: Application.delete_env(app, key)

      if prev_approval == nil,
        do: Application.delete_env(:helyx_plugins, :approval_hook),
        else: Application.put_env(:helyx_plugins, :approval_hook, prev_approval)

      if prev_product_tool == nil,
        do: Application.delete_env(:helyx_plugins, :product_tool),
        else: Application.put_env(:helyx_plugins, :product_tool, prev_product_tool)
    end)

    assert {:ok, sup} = Module.concat(root, Application).start(:normal, [])

    # The domain Core holds the product tool and no developer tool; the
    # repair Core holds every developer tool and no product tool.
    domain_tools = Helyx.Core.plugins(core, Helyx.Tool)
    repair_tools = Helyx.Core.plugins(repair_core, Helyx.Tool)
    assert plugin in domain_tools
    refute plugin in repair_tools

    for tool <- Helyx.ProductAgent.developer_tools() do
      refute tool in domain_tools
      assert tool in repair_tools
    end

    assert Enum.sort(~w(bash edit write)) ==
             Enum.sort(
               for tool <- repair_tools, tool.name() in ~w(bash edit write), do: tool.name()
             )

    refute Enum.any?(domain_tools, &(&1.name() in ~w(bash edit write read)))
    assert Helyx.Core.plugins(core, Helyx.Hook) == [approval]
    assert Helyx.Core.plugins(repair_core, Helyx.Hook) == [Helyx.Hook.Approval]

    # The extension of the product answers over the wire, with the token.
    port = root.port()
    repair_port = root.repair_port()
    assert is_integer(port) and port > 0
    assert is_integer(repair_port) and repair_port > 0
    assert repair_port != port
    assert {:close, 4401} = refused(port)
    assert {:close, 4401} = refused(port, @repair_token)
    assert {:close, 4401} = refused(repair_port)
    assert {:close, 4401} = refused(repair_port, @token)
    socket = WireClient.open(port, @token)
    repair_socket = WireClient.open(repair_port, @repair_token)
    assert %{"sessions" => []} = ok(repair_socket, "sessions.live", %{})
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

    # Safe mode takes the product plugins from the domain Core and puts the
    # bare approval hook back; the listener and the repair Core stay.
    assert :ok = ProductSupervisor.enter_safe_mode(ps)
    assert %{mode: :safe, running: false} = ProductSupervisor.status(ps)
    refute plugin in Helyx.Core.plugins(core, Helyx.Tool)
    assert Helyx.Core.plugins(core, Helyx.Hook) == [Helyx.Hook.Approval]
    assert Helyx.Core.plugins(repair_core, Helyx.Tool) == repair_tools
    assert %{"sessions" => []} = ok(socket, "sessions.live", %{})

    assert :ok = ProductSupervisor.restart_full(ps)
    assert %{mode: :full, running: true} = ProductSupervisor.status(ps)
    assert Helyx.Core.plugins(core, Helyx.Tool) == domain_tools
    assert Helyx.Core.plugins(core, Helyx.Hook) == [approval]
    assert %{"greeting" => "Good day, Lin, from " <> _} = ok(socket, greet, %{"name" => "Lin"})
    Supervisor.stop(sup)
  end

  test "repair WebSocket stays isolated from domain Core failures, runs the product tool, persists safe mode across restart, and survives broken product plugins at boot",
       %{tmp_dir: dir} do
    name = "scaffold_repair_#{System.unique_integer([:positive])}"
    app = String.to_atom(name)
    root = Module.concat([Macro.camelize(name)])
    app_mod = Module.concat(root, Application)
    core = Module.concat(root, Core)
    repair_core = Module.concat(root, RepairCore)
    ps = Module.concat(root, :ProductSupervisor)
    plugin = Module.concat(root, Plugin)

    assert {:ok, _} = Scaffold.generate(dir, name: name, platforms: ["server"])

    for file <- ~w(#{name}/plugin.ex #{name}.ex #{name}/application.ex) do
      compile_and_purge(Path.join([dir, "lib", file]))
    end

    prev_approval = Application.get_env(:helyx_plugins, :approval_hook)
    prev_product_tool = Application.get_env(:helyx_plugins, :product_tool)
    Application.put_env(app, :providers, [Helyx.Provider.Fake])
    Application.put_env(app, :repair, true)
    Application.put_env(app, :server_token, @token)

    on_exit(fn ->
      for key <- [:providers, :repair, :server_token, :repair_token],
          do: Application.delete_env(app, key)

      if prev_approval == nil,
        do: Application.delete_env(:helyx_plugins, :approval_hook),
        else: Application.put_env(:helyx_plugins, :approval_hook, prev_approval)

      if prev_product_tool == nil,
        do: Application.delete_env(:helyx_plugins, :product_tool),
        else: Application.put_env(:helyx_plugins, :product_tool, prev_product_tool)
    end)

    # Without :repair_token configured, the repair listener generates its own independent
    # token and rejects the domain :server_token.
    assert {:ok, sup_default_token} = app_mod.start(:normal, [])
    default_repair_port = root.repair_port()
    assert is_integer(default_repair_port) and default_repair_port > 0
    assert {:close, 4401} = refused(default_repair_port, @token)
    Supervisor.stop(sup_default_token)

    Application.put_env(app, :repair_token, @repair_token)
    assert {:ok, sup} = app_mod.start(:normal, [])
    repair_port = root.repair_port()
    assert is_integer(repair_port) and repair_port > 0
    assert {:close, 4401} = refused(repair_port, @token)
    repair_core_pid = Process.whereis(repair_core)
    repair_socket = WireClient.open(repair_port, @repair_token)
    assert %{"sessions" => []} = ok(repair_socket, "sessions.live", %{})

    # Killing domain Core restarts only the domain subtree; RepairCore and repair WS stay up.
    old_core_pid = Process.whereis(core)
    old_ps_pid = Process.whereis(ps)

    ExUnit.CaptureLog.capture_log(fn ->
      Process.exit(old_core_pid, :kill)

      wait_until(fn ->
        Process.whereis(core) not in [nil, old_core_pid] and
          Process.whereis(ps) not in [nil, old_ps_pid]
      end)
    end)

    assert Process.whereis(repair_core) == repair_core_pid
    assert %{"sessions" => []} = ok(repair_socket, "sessions.live", %{})

    # A repair session can drive the `product` tool: status, reload, enter_safe_mode, restart_full.
    plugin_path = Path.join([dir, "lib", name, "plugin.ex"])
    updated_plugin = String.replace(File.read!(plugin_path), ~s("Hello, ), ~s("Hi, ))
    File.write!(plugin_path, updated_plugin)

    run_repair_tool = fn args ->
      model = "repair_#{System.unique_integer([:positive])}"
      call = %Helyx.Message.ToolCall{id: "c1", name: "product", arguments: args}
      :ok = Helyx.Provider.Fake.script(repair_core, model, [[call], ["Done."]])
      {:ok, session} = Helyx.Session.start(repair_core, model: "fake/#{model}", cwd: dir)
      {:ok, _, _} = Helyx.Session.subscribe(session, answers: true)
      :ok = Helyx.Session.prompt(session, "run product action")
      assert_receive {:helyx_event, %{type: :ask, data: %{ask_id: ask_id}}}, 5_000
      assert :ok = Helyx.Session.answer(session, ask_id, %{"decision" => "allow"})

      assert_receive {:helyx_event,
                      %{type: :tool_execution_end, data: %{message: %{tool_call_id: "c1"} = msg}}},
                     5_000

      assert_receive {:helyx_event, %{type: :turn_end}}, 5_000
      {msg.is_error, Helyx.Message.text(msg)}
    end

    assert {false, status_text} = run_repair_tool.(%{"action" => "status"})
    assert %{"mode" => "full", "running" => true} = JSON.decode!(status_text)

    {reload_res, _stderr} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        run_repair_tool.(%{"action" => "reload", "path" => "lib/#{name}/plugin.ex"})
      end)

    assert {false, reload_text} = reload_res
    assert reload_text =~ inspect(plugin)
    assert {:ok, "Hi, Ada" <> _} = plugin.run(%{"name" => "Ada"}, dir)

    # enter_safe_mode persists .helyx/safe_mode across a full application restart.
    assert {false, "Entered safe mode."} = run_repair_tool.(%{"action" => "enter_safe_mode"})
    assert File.regular?(root.safe_mode_file())
    Supervisor.stop(sup)

    assert {:ok, sup2} = app_mod.start(:normal, [])
    assert %{mode: :safe, running: false, last_error: "manual"} = ProductSupervisor.status(ps)
    refute plugin in Helyx.Core.plugins(core, Helyx.Tool)

    # Repair tool restart_full clears the marker and restores full mode.
    assert {false, "Restarted in full mode."} = run_repair_tool.(%{"action" => "restart_full"})
    refute File.exists?(root.safe_mode_file())
    assert %{mode: :full, running: true, last_error: nil} = ProductSupervisor.status(ps)
    assert plugin in Helyx.Core.plugins(core, Helyx.Tool)

    # Killing domain Core after recovering from a safe-mode boot restarts ProductSupervisor
    # via :rest_for_one, which must stay in :full mode (not snap back to :safe mode).
    core_pid_after_recovery = Process.whereis(core)
    ps_pid_after_recovery = Process.whereis(ps)

    ExUnit.CaptureLog.capture_log(fn ->
      Process.exit(core_pid_after_recovery, :kill)

      wait_until(fn ->
        Process.whereis(core) not in [nil, core_pid_after_recovery] and
          Process.whereis(ps) not in [nil, ps_pid_after_recovery]
      end)
    end)

    assert %{mode: :full, running: true, last_error: nil} = ProductSupervisor.status(ps)
    assert plugin in Helyx.Core.plugins(core, Helyx.Tool)
    Supervisor.stop(sup2)

    # Boot resilience: a broken product plugin (not a valid Helyx plugin) does NOT crash OTP boot;
    # instead it records .helyx/safe_mode, starts domain Core bare, and keeps RepairCore + WS up.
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
    assert is_pid(Process.whereis(repair_core))
    repair_socket3 = WireClient.open(root.repair_port(), @repair_token)
    assert %{"sessions" => []} = ok(repair_socket3, "sessions.live", %{})
    Supervisor.stop(sup3)
    File.rm!(root.safe_mode_file())

    # Boot resilience: a product plugin that passes static validation but raises in child_spec/1
    # still boots cleanly into :safe mode with RepairSupervisor and repair WS up.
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

      def child_spec(_opts), do: raise("child_spec exploded")
      def children, do: []
    end
    """)

    ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_file(plugin_path) end)
    assert :ok = ProductSupervisor.validate_plugins(root.plugins(false))

    {start_result, _log} =
      ExUnit.CaptureLog.with_log(fn -> app_mod.start(:normal, []) end)

    assert {:ok, sup4} = start_result
    assert File.regular?(root.safe_mode_file())

    assert %{mode: :safe, running: false, last_error: child_spec_err} =
             ProductSupervisor.status(ps)

    assert child_spec_err =~ "boot_plugins_invalid"
    refute plugin in Helyx.Core.plugins(core, Helyx.Tool)
    assert is_pid(Process.whereis(Module.concat(root, RepairSupervisor)))
    assert is_pid(Process.whereis(repair_core))
    repair_socket4 = WireClient.open(root.repair_port(), @repair_token)
    assert %{"sessions" => []} = ok(repair_socket4, "sessions.live", %{})
    Supervisor.stop(sup4)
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
