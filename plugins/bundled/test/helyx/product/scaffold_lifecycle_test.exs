defmodule Helyx.Product.ScaffoldLifecycleTest do
  # Not async: the repair composition sets the global `:approval_hook`, and
  # `Helyx.ProductSupervisor.reload_module/2` sets global compiler options.
  use ExUnit.Case, async: false

  alias Helyx.Product.Scaffold
  alias Helyx.ProductSupervisor
  alias Helyx.Test.WireClient

  @moduletag :tmp_dir
  @token "lifecycle-secret"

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
    Application.put_env(app, :providers, [Helyx.Provider.Fake])
    Application.put_env(app, :repair, true)
    Application.put_env(app, :server_token, @token)

    on_exit(fn ->
      for key <- [:providers, :repair, :server_token], do: Application.delete_env(app, key)

      if prev_approval == nil,
        do: Application.delete_env(:helyx_plugins, :approval_hook),
        else: Application.put_env(:helyx_plugins, :approval_hook, prev_approval)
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
    {_, listener, _, _} =
      List.keyfind(Supervisor.which_children(sup), Helyx.Transport.WebSocket, 0)

    port = Helyx.Transport.WebSocket.port(listener)
    assert {:close, 4401} = refused(port)
    socket = WireClient.open(port, @token)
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
  defp refused(port) do
    {:ok, socket} = WireClient.upgrade(port)
    WireClient.send_frame(socket, WireClient.hello(WireClient.challenge(socket), "wrong"))
    WireClient.until_close(socket)
  end
end
