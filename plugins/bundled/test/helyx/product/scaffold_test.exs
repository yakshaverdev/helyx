defmodule Helyx.Product.ScaffoldTest do
  # Not async: the boot tests start generated applications which configure the
  # global `:approval_hook` and `:product_tool` app envs.
  use ExUnit.Case, async: false

  alias Helyx.Product.Scaffold

  @moduletag :tmp_dir

  @common [
    ".formatter.exs",
    ".gitignore",
    ".helyx/product.json",
    "README.md",
    "config/config.exs",
    "mix.exs",
    "test/test_helper.exs"
  ]

  defp app_files(name),
    do: [
      "lib/#{name}.ex",
      "lib/#{name}/application.ex",
      "lib/#{name}/plugin.ex",
      "test/#{name}_test.exs"
    ]

  defp listed(root) do
    Path.wildcard(Path.join(root, "**/*"), match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.sort()
  end

  describe "bad input" do
    test "refuses a bad name before it writes a file", %{tmp_dir: dir} do
      target = Path.join(dir, "out")

      for name <- ["", "1abc", "Abc", "a-b", "a b", String.duplicate("a", 64), "_a", "café"] do
        assert {:error, text} = Scaffold.generate(target, name: name)
        assert text =~ "not a valid app name", name
      end

      for name <- ["helyx", "helyx_plugins", "elixir", "kernel", "test"],
          do: assert({:error, "the name " <> _} = Scaffold.generate(target, name: name))

      assert {:error, "a product needs a name"} = Scaffold.generate(target, [])
      assert {:error, "the name must be a string" <> _} = Scaffold.generate(target, name: :crm)
      assert {:ok, _} = Scaffold.name(String.duplicate("a", 63))
      refute File.exists?(target)
    end

    test "refuses unknown platforms and plugins, and a bad Helyx dependency", %{tmp_dir: dir} do
      target = Path.join(dir, "out")

      assert {:error,
              "unknown platform \"ios\"; the platforms are \"server\", \"desktop\", \"mobile\""} =
               Scaffold.generate(target, name: "crm", platforms: ["server", "ios"])

      assert {:error, "pick at least one platform" <> _} =
               Scaffold.generate(target, name: "crm", platforms: [])

      assert {:error, "unknown plugin \"bogus\"; the plugins are " <> names} =
               Scaffold.generate(target, name: "crm", plugins: ["memory", "bogus"])

      assert names =~ ~s("memory")

      assert {:error, "the Helyx path must be absolute" <> _} =
               Scaffold.generate(target, name: "crm", helyx_dep: {:path, "rel/helyx"})

      assert {:error, "not a version requirement" <> _} =
               Scaffold.generate(target, name: "crm", helyx_dep: {:hex, "soon"})

      assert {:error, "bad Helyx dependency" <> _} =
               Scaffold.generate(target, name: "crm", helyx_dep: :git)

      refute File.exists?(target)
    end

    test "refuses a folder that is not empty, and a file", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "keep.txt"), "mine")
      assert {:error, text} = Scaffold.generate(dir, name: "crm")
      assert text =~ "is not empty"
      assert File.ls!(dir) == ["keep.txt"]

      file = Path.join(dir, "keep.txt")
      assert {:error, text} = Scaffold.generate(file, name: "crm")
      assert text =~ "is a file"
    end
  end

  describe "the generated repo" do
    test "has every file for all platforms, and accepts an empty folder", %{tmp_dir: dir} do
      assert {:ok, files} = Scaffold.generate(dir, name: "crm")

      expected =
        Enum.sort(
          @common ++ app_files("crm") ++ ["ui/desktop/product.ts", "ui/mobile/product.ts"]
        )

      assert files == expected
      assert listed(dir) == expected
    end

    test "writes the client contribution of each picked platform only", %{tmp_dir: dir} do
      for {platforms, ui} <- [
            {["server"], []},
            {["desktop"], ["ui/desktop/product.ts"]},
            {["mobile", "server"], ["ui/mobile/product.ts"]},
            {["mobile", "desktop", "mobile"], ["ui/desktop/product.ts", "ui/mobile/product.ts"]}
          ] do
        target = Path.join(dir, Enum.join(platforms, "_"))
        assert {:ok, files} = Scaffold.generate(target, name: "notes", platforms: platforms)
        assert files == Enum.sort(@common ++ app_files("notes") ++ ui)
      end
    end

    test "writes the manifest that the product agent reads", %{tmp_dir: dir} do
      assert {:ok, _} =
               Scaffold.generate(dir,
                 name: "crm",
                 platforms: ["mobile", "server"],
                 plugins: ["push", "memory", "push"]
               )

      assert {:ok, manifest} = Helyx.ProductAgent.read_manifest(dir)
      assert manifest.name == "crm"
      assert manifest.platforms == ["server", "mobile"]
      assert manifest.plugins == ["push", "memory"]
      assert manifest.helyx_version == to_string(Application.spec(:helyx, :vsn))
      assert Helyx.ProductAgent.find_root(Path.join(dir, "lib")) == dir

      system =
        Helyx.ModelContext.ProductAgent.build(%Helyx.Context{},
          cwd: dir,
          home: dir,
          model: %Helyx.ModelRef{provider: "fake", model: "m"},
          session_id: "s1"
        ).system

      assert system =~ "Product: crm\n"
      assert system =~ "Plugins: push, memory\n"
    end

    test "depends on the bare layer as versioned or path dependencies, never source",
         %{tmp_dir: dir} do
      hex = Path.join(dir, "hex")
      assert {:ok, files} = Scaffold.generate(hex, name: "crm")
      mix = File.read!(Path.join(hex, "mix.exs"))
      assert mix =~ ~s({:helyx, "~> 0.1"})
      assert mix =~ ~s({:helyx_plugins, "~> 0.1"})
      refute Enum.any?(files, &String.starts_with?(&1, ["lib/helyx", "deps/", "plugins/"]))

      path = Path.join(dir, "path")
      assert {:ok, _} = Scaffold.generate(path, name: "crm", helyx_dep: {:path, "/src/helyx"})
      mix = File.read!(Path.join(path, "mix.exs"))
      assert mix =~ ~s({:helyx, path: "/src/helyx"})
      assert mix =~ ~s({:helyx_plugins, path: "/src/helyx/plugins/bundled"})
    end

    test "every Elixir file parses and is formatted", %{tmp_dir: dir} do
      assert {:ok, files} = Scaffold.generate(dir, name: "crm", plugins: ["skills", "memory"])

      for file <- files, Path.extname(file) in [".ex", ".exs"] do
        code = File.read!(Path.join(dir, file))
        assert {:ok, _} = Code.string_to_quoted(code, file: file), file
        assert code == IO.iodata_to_binary([Code.format_string!(code), "\n"]), file
      end
    end

    test "the client contributions are typed against the shell registries", %{tmp_dir: dir} do
      assert {:ok, _} = Scaffold.generate(dir, name: "crm")
      desktop = File.read!(Path.join(dir, "ui/desktop/product.ts"))
      mobile = File.read!(Path.join(dir, "ui/mobile/product.ts"))

      assert desktop =~ ~s(from "../../shell/regions")
      assert desktop =~ "export const product: Product = {"
      assert desktop =~ "stageView: [overview]"
      assert desktop =~ "commands: [askAgent]"
      assert desktop =~ ~s(id: "crm.overview")

      assert mobile =~ ~s(from "../../shell/contributions")
      assert mobile =~ "export const product: Product = {"
      assert mobile =~ ~s(word: "Crm")
      assert mobile =~ "tabular-nums"
    end

    # Compiles the generated code into this VM and boots its application: the
    # same check as `mix test` in the product, with no dependency fetch.
    @tag :integration
    test "the product compiles and boots the bare Core and the product supervisor",
         %{tmp_dir: dir} do
      name = "scaffold_smoke_#{System.unique_integer([:positive])}"
      mod = Module.concat([Macro.camelize(name)])
      assert {:ok, _} = Scaffold.generate(dir, name: name, plugins: ["skills"])

      # The order of a Mix build: the root module before the application that calls it.
      for file <- ["#{name}/plugin.ex", "#{name}.ex", "#{name}/application.ex"],
          do: Code.compile_file(Path.join([dir, "lib", file]))

      app = String.to_atom(name)
      prev_approval = Application.get_env(:helyx_plugins, :approval_hook)
      prev_product_tool = Application.get_env(:helyx_plugins, :product_tool)
      Application.put_env(app, :providers, [Helyx.Provider.Fake])
      Application.put_env(app, :server_token, "scaffold-secret")

      on_exit(fn ->
        Application.delete_env(app, :providers)
        Application.delete_env(app, :server_token)

        if prev_approval == nil,
          do: Application.delete_env(:helyx_plugins, :approval_hook),
          else: Application.put_env(:helyx_plugins, :approval_hook, prev_approval)

        if prev_product_tool == nil,
          do: Application.delete_env(:helyx_plugins, :product_tool),
          else: Application.put_env(:helyx_plugins, :product_tool, prev_product_tool)
      end)

      assert mod.root() == dir
      assert mod.mode().model_context_opts == [product_root: dir]
      assert Helyx.Tool.Skill in mod.plugins()

      # Single Core includes both the product plugin and developer/product tools.
      for tool <- Helyx.ProductAgent.developer_tools() do
        assert tool in mod.plugins()
      end

      assert mod.approval_config() == [
               default: :allow,
               repo_root: dir,
               bash_outside_repo: :ask
             ]

      config = File.read!(Path.join(dir, "config/config.exs"))
      assert config =~ "config :helyx_plugins, :approval_hook"
      assert config =~ "default: :allow"
      assert config =~ "repo_root: Path.expand(\"..\", __DIR__)"
      assert config =~ "bash_outside_repo: :ask"
      assert config =~ "safe_mode_file: nil"

      gitignore = File.read!(Path.join(dir, ".gitignore"))
      assert gitignore =~ "/.helyx/safe_mode*"
      refute gitignore =~ "/.helyx/repair/"

      readme = File.read!(Path.join(dir, "README.md"))
      assert readme =~ ":safe_mode_file"
      refute readme =~ ":repair_port"
      refute readme =~ ":repair_token"
      refute readme =~ "eject"

      assert mod.safe_mode_file() == Path.join(dir, ".helyx/safe_mode")

      # When :safe_mode_file is nil (e.g. in :test), safe_mode?/0 ignores any live marker on disk.
      File.mkdir_p!(Path.join(dir, ".helyx"))
      File.write!(Path.join(dir, ".helyx/safe_mode"), ~s({"mode":"safe","reason":"live"}))
      assert mod.safe_mode?()

      Application.put_env(app, :safe_mode_file, nil)
      assert mod.safe_mode_file() == nil
      refute mod.safe_mode?()

      custom_marker = Path.join(dir, ".helyx/custom_safe_mode")
      Application.put_env(app, :safe_mode_file, custom_marker)
      assert mod.safe_mode_file() == custom_marker
      refute mod.safe_mode?()

      Application.delete_env(app, :safe_mode_file)
      File.rm!(Path.join(dir, ".helyx/safe_mode"))
      refute mod.safe_mode?()

      assert {:ok, sup} = Module.concat(mod, Application).start(:normal, [])
      assert is_pid(Process.whereis(Module.concat(mod, Core)))
      assert is_pid(Process.whereis(Module.concat(mod, ProductSupervisor)))

      plugin = Module.concat(mod, Plugin)
      assert {:ok, "Hello, Ada, from Scaffold Smoke " <> _} = plugin.run(%{"name" => "Ada"}, dir)

      assert is_pid(Process.whereis(Module.concat(mod, Hub)))
      top_sup = Module.concat(mod, Supervisor)

      assert {_, listener, _, _} =
               List.keyfind(Supervisor.which_children(top_sup), Helyx.Transport.WebSocket, 0)

      port = mod.port()
      assert port > 0
      assert port == Helyx.Transport.WebSocket.port(listener)

      # A generated non-coding product rejects git, worktree, file, and checkpoint ops by default.
      socket = Helyx.Test.WireClient.open(port, "scaffold-secret")

      assert %{"ok" => true, "result" => %{"sessions" => []}} =
               Helyx.Test.WireClient.request(socket, "1", "sessions.live", %{})

      for {op, params} <- [
            {"git.diff", %{"cwd" => dir}},
            {"worktrees.list", %{"cwd" => dir}},
            {"files.tree", %{"cwd" => dir}},
            {"checkpoints.list", %{"session" => "AAAAAAAAAAAA"}}
          ] do
        assert %{"ok" => false, "error" => %{"code" => "unknown_op"}} =
                 Helyx.Test.WireClient.request(socket, op, op, params)
      end

      assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
               Helyx.Test.WireClient.request(socket, "wt", "start", %{
                 "cwd" => dir,
                 "worktree" => %{"branch" => "nope"}
               })

      ps = Module.concat(mod, ProductSupervisor)
      outside_path = Path.join(dir, "outside.ex")
      File.write!(outside_path, "defmodule OtherProduct.Outside do\n  def nope, do: :no\nend\n")

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:forbidden_module, [OtherProduct.Outside]}} =
                 Helyx.ProductSupervisor.reload_module(ps, outside_path)
      end)

      assert :ok = Helyx.ProductSupervisor.enter_safe_mode(ps)
      assert Process.alive?(listener)
      refute plugin in Helyx.Core.plugins(Module.concat(mod, Core), Helyx.Tool)
      :ok = Supervisor.terminate_child(top_sup, ps)
      assert is_pid(Process.whereis(Module.concat(mod, Core)))
      Supervisor.stop(sup)
    end

    test "bare start with safe_mode: true skips broken child factory and omits product plugins",
         %{tmp_dir: dir} do
      name = "scaffold_bare_#{System.unique_integer([:positive])}"
      mod = Module.concat([Macro.camelize(name)])
      assert {:ok, _} = Scaffold.generate(dir, name: name)

      # Break the generated product's child factory so evaluating it would crash boot.
      plugin_path = Path.join([dir, "lib", name, "plugin.ex"])

      broken =
        String.replace(
          File.read!(plugin_path),
          "def children, do: []",
          "def children, do: raise \"broken child factory\""
        )

      File.write!(plugin_path, broken)

      for file <- ["#{name}/plugin.ex", "#{name}.ex", "#{name}/application.ex"],
          do: Code.compile_file(Path.join([dir, "lib", file]))

      app = String.to_atom(name)
      prev_approval = Application.get_env(:helyx_plugins, :approval_hook)
      prev_product_tool = Application.get_env(:helyx_plugins, :product_tool)
      Application.put_env(app, :providers, [Helyx.Provider.Fake])
      Application.put_env(app, :safe_mode, true)

      on_exit(fn ->
        Application.delete_env(app, :providers)
        Application.delete_env(app, :safe_mode)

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

      assert Helyx.ProductSupervisor.status(ps) ==
               %{mode: :safe, running: false, children: [], last_error: nil}

      refute plugin in Helyx.Core.plugins(core, Helyx.Tool)
      refute plugin in mod.plugins()
      assert Helyx.Tool.Product in Helyx.Core.plugins(core, Helyx.Tool)
      Supervisor.stop(sup)
    end
  end
end
