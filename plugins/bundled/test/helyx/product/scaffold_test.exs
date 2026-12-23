defmodule Helyx.Product.ScaffoldTest do
  # Not async: the boot tests start generated applications which configure the
  # global `:approval_hook` and `:product_tool` app envs.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Helyx.{Core, ProductAgent, ProductSupervisor}
  alias Helyx.ModelContext.ProductAgent, as: ProductAgentContext
  alias Helyx.Product.Scaffold
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient
  alias Helyx.Tool.Product, as: ProductTool
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @common ~w(.formatter.exs .gitignore .helyx/product.json README.md
             config/config.exs mix.exs test/test_helper.exs)

  defp app_files(name) do
    ~w(lib/#{name}.ex lib/#{name}/application.ex lib/#{name}/plugin.ex test/#{name}_test.exs)
  end

  defp listed(root) do
    Path.wildcard(Path.join(root, "**/*"), match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.sort()
  end

  describe "bad input" do
    test "rejects invalid names, platforms, plugins, deps, and targets before writing",
         %{tmp_dir: dir} do
      target = Path.join(dir, "out")

      for name <- ["", "1abc", "Abc", "a-b", "a b", String.duplicate("a", 64), "_a", "café"] do
        assert {:error, text} = Scaffold.generate(target, name: name)
        assert text =~ "not a valid app name", name
      end

      for name <- ~w(helyx helyx_plugins elixir kernel test),
          do: assert({:error, "the name " <> _} = Scaffold.generate(target, name: name))

      bad_opts = [
        {[], "a product needs a name"},
        {[name: :crm], "the name must be a string"},
        {[name: "crm", platforms: ["server", "ios"]],
         ~s(unknown platform "ios"; the platforms are "server", "desktop", "mobile")},
        {[name: "crm", platforms: []], "pick at least one platform"},
        {[name: "crm", helyx_dep: {:path, "rel/helyx"}], "the Helyx path must be absolute"},
        {[name: "crm", helyx_dep: {:hex, "soon"}], "not a version requirement"},
        {[name: "crm", helyx_dep: :git], "bad Helyx dependency"}
      ]

      for {opts, expected} <- bad_opts do
        assert {:error, text} = Scaffold.generate(target, opts)
        assert text =~ expected, inspect(opts)
      end

      assert {:error, "unknown plugin \"bogus\"; the plugins are " <> names} =
               Scaffold.generate(target, name: "crm", plugins: ["memory", "bogus"])

      assert names =~ ~s("memory")
      assert {:ok, _} = Scaffold.name(String.duplicate("a", 63))
      refute File.exists?(target)

      file = Path.join(dir, "keep.txt")
      File.write!(file, "mine")
      assert {:error, text} = Scaffold.generate(dir, name: "crm")
      assert text =~ "is not empty"
      assert File.ls!(dir) == ["keep.txt"]
      assert {:error, text} = Scaffold.generate(file, name: "crm")
      assert text =~ "is a file"
    end
  end

  describe "the generated repo" do
    test "generates formatted repos, platform UI contributions, deps, and ProductAgent manifest",
         %{tmp_dir: dir} do
      # Generates into an existing empty folder and writes all platform files.
      assert {:ok, files} = Scaffold.generate(dir, name: "crm")
      ui_files = ["ui/desktop/product.ts", "ui/mobile/product.ts"]
      expected = Enum.sort(@common ++ app_files("crm") ++ ui_files)
      assert files == expected
      assert listed(dir) == expected

      # Default hex dependencies only, never copied bare-layer source.
      mix = File.read!(Path.join(dir, "mix.exs"))
      assert mix =~ ~s({:helyx, "~> 0.1"})
      assert mix =~ ~s({:helyx_plugins, "~> 0.1"})
      refute Enum.any?(files, &String.starts_with?(&1, ["lib/helyx", "deps/", "plugins/"]))

      desktop = File.read!(Path.join(dir, "ui/desktop/product.ts"))
      assert desktop =~ ~s(from "../../shell/regions")
      assert desktop =~ "export const product: Product = {"
      assert desktop =~ "stageView: [overview]"
      assert desktop =~ "commands: [askAgent]"
      assert desktop =~ ~s(id: "crm.overview")

      mobile = File.read!(Path.join(dir, "ui/mobile/product.ts"))
      assert mobile =~ ~s(from "../../shell/contributions")
      assert mobile =~ "export const product: Product = {"
      assert mobile =~ ~s(word: "Crm")
      assert mobile =~ "tabular-nums"

      # Picked platforms write only their own client contributions.
      for {platforms, ui} <- [
            {["server"], []},
            {["desktop"], ["ui/desktop/product.ts"]},
            {["mobile", "server"], ["ui/mobile/product.ts"]},
            {["mobile", "desktop", "mobile"], ui_files}
          ] do
        target = Path.join([dir, "sub", Enum.join(platforms, "_")])
        assert {:ok, sub_files} = Scaffold.generate(target, name: "notes", platforms: platforms)
        assert sub_files == Enum.sort(@common ++ app_files("notes") ++ ui)
      end

      # Path deps, deduplicated plugins in manifest, ProductAgent context, and formatted Elixir.
      manifest_dir = Path.join([dir, "sub", "manifest"])

      assert {:ok, m_files} =
               Scaffold.generate(manifest_dir,
                 name: "crm",
                 platforms: ["mobile", "server"],
                 plugins: ["push", "memory", "push"],
                 helyx_dep: {:path, "/src/helyx"}
               )

      path_mix = File.read!(Path.join(manifest_dir, "mix.exs"))
      assert path_mix =~ ~s({:helyx, path: "/src/helyx"})
      assert path_mix =~ ~s({:helyx_plugins, path: "/src/helyx/plugins/bundled"})

      assert {:ok, manifest} = ProductAgent.read_manifest(manifest_dir)

      assert {manifest.name, manifest.platforms, manifest.plugins} ==
               {"crm", ["server", "mobile"], ["push", "memory"]}

      assert manifest.helyx_version == to_string(Application.spec(:helyx, :vsn))
      assert ProductAgent.find_root(Path.join(manifest_dir, "lib")) == manifest_dir

      model = %Helyx.ModelRef{provider: "fake", model: "m"}
      ctx_opts = [cwd: manifest_dir, home: manifest_dir, model: model, session_id: "s1"]
      system = ProductAgentContext.build(%Helyx.Context{}, ctx_opts).system
      assert system =~ "Product: crm\n"
      assert system =~ "Plugins: push, memory\n"

      for file <- m_files, Path.extname(file) in [".ex", ".exs"] do
        code = File.read!(Path.join(manifest_dir, file))
        assert match?({:ok, _}, Code.string_to_quoted(code, file: file)), file
        assert code == IO.iodata_to_binary([Code.format_string!(code), "\n"]), file
      end
    end

    # Compiles the generated code into this VM and boots its application: the
    # same check as `mix test` in the product, with no dependency fetch.
    @tag :integration
    test "the product compiles and boots the bare Core and the product supervisor",
         %{tmp_dir: dir} do
      p = setup_product(dir, "scaffold_smoke", plugins: ["skills"], server_token: "scaffold-sec")

      assert p.mod.root() == dir
      assert p.mod.mode().model_context_opts == [product_root: dir]
      assert Helyx.Tool.Skill in p.mod.plugins()
      for tool <- ProductAgent.developer_tools(), do: assert(tool in p.mod.plugins())
      assert p.mod.approval_config() == [default: :allow, repo_root: dir, bash_outside_repo: :ask]

      config = File.read!(Path.join(dir, "config/config.exs"))
      assert config =~ "config :#{p.app}, :approval_hook"
      refute config =~ "config :helyx_plugins"
      assert config =~ "default: :allow"
      assert config =~ ~s|repo_root: Path.expand("..", __DIR__)|
      assert config =~ "bash_outside_repo: :ask"
      assert config =~ "safe_mode_file: nil"

      gitignore = File.read!(Path.join(dir, ".gitignore"))
      assert gitignore =~ "/.helyx/safe_mode*"
      refute gitignore =~ "/.helyx/repair/"

      readme = File.read!(Path.join(dir, "README.md"))
      assert readme =~ ":safe_mode_file"
      for removed <- [":repair_port", ":repair_token", "eject"], do: refute(readme =~ removed)

      # When :safe_mode_file is nil (e.g. :test), safe_mode?/0 ignores any live marker on disk.
      default_marker = Path.join(dir, ".helyx/safe_mode")
      assert p.mod.safe_mode_file() == default_marker
      File.mkdir_p!(Path.dirname(default_marker))
      File.write!(default_marker, ~s({"mode":"safe","reason":"live"}))
      assert p.mod.safe_mode?()

      for custom <- [nil, Path.join(dir, ".helyx/custom_safe_mode")] do
        Application.put_env(p.app, :safe_mode_file, custom)
        assert p.mod.safe_mode_file() == custom
        refute p.mod.safe_mode?()
      end

      Application.delete_env(p.app, :safe_mode_file)
      File.rm!(default_marker)
      refute p.mod.safe_mode?()

      sup = start_app!(p.mod)
      assert is_pid(Process.whereis(p.core))
      assert is_pid(Process.whereis(p.ps))
      assert is_pid(Process.whereis(Module.concat(p.mod, :Hub)))

      assert {:ok, "Hello, Ada, from Scaffold Smoke " <> _} =
               p.plugin.run(%{"name" => "Ada"}, dir)

      top_sup = Module.concat(p.mod, :Supervisor)
      assert {_, listener, _, _} = List.keyfind(Supervisor.which_children(top_sup), WebSocket, 0)
      port = p.mod.port()
      assert port > 0
      assert port == WebSocket.port(listener)

      # Generated non-coding products reject git, worktree, file, and checkpoint ops by default.
      socket = WireClient.open(port, "scaffold-sec")

      assert %{"ok" => true, "result" => %{"sessions" => []}} =
               WireClient.request(socket, "1", "sessions.live", %{})

      for {op, params} <- [
            {"git.diff", %{"cwd" => dir}},
            {"worktrees.list", %{"cwd" => dir}},
            {"files.tree", %{"cwd" => dir}},
            {"checkpoints.list", %{"session" => "AAAAAAAAAAAA"}}
          ] do
        assert %{"ok" => false, "error" => %{"code" => "unknown_op"}} =
                 WireClient.request(socket, op, op, params)
      end

      wt = %{"cwd" => dir, "worktree" => %{"branch" => "nope"}}

      assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
               WireClient.request(socket, "wt", "start", wt)

      outside = Path.join(dir, "outside.ex")
      File.write!(outside, "defmodule OtherProduct.Outside do\n  def nope, do: :no\nend\n")

      capture_log(fn ->
        assert {:error, {:forbidden_module, [OtherProduct.Outside]}} =
                 ProductSupervisor.reload_module(p.ps, outside)
      end)

      assert :ok = ProductSupervisor.enter_safe_mode(p.ps)
      assert Process.alive?(listener)
      refute p.plugin in Core.plugins(p.core, Helyx.Tool)
      :ok = Supervisor.terminate_child(top_sup, p.ps)
      assert is_pid(Process.whereis(p.core))
      Supervisor.stop(sup)
    end

    test "bare start with safe_mode: true skips broken child factory and omits product plugins",
         %{tmp_dir: dir} do
      p = setup_product(dir, "scaffold_bare", break_children?: true, safe_mode: true)
      sup = start_app!(p.mod)

      assert ProductSupervisor.status(p.ps) ==
               %{mode: :safe, running: false, children: [], last_error: nil}

      refute p.plugin in Core.plugins(p.core, Helyx.Tool)
      refute p.plugin in p.mod.plugins()
      assert ProductTool in Core.plugins(p.core, Helyx.Tool)
      Supervisor.stop(sup)
    end
  end

  defp setup_product(dir, prefix, opts) do
    name = "#{prefix}_#{System.unique_integer([:positive])}"
    app = String.to_atom(name)
    mod = Module.concat([Macro.camelize(name)])
    assert {:ok, _} = Scaffold.generate(dir, [name: name] ++ Keyword.take(opts, [:plugins]))

    if opts[:break_children?] do
      path = Path.join([dir, "lib", name, "plugin.ex"])
      src = File.read!(path)
      broken = String.replace(src, "def children, do: []", ~s(def children, do: raise "boom"))
      assert broken != src
      File.write!(path, broken)
    end

    # Compile in Mix order: root module before the application that calls it.
    for file <- ["#{name}/plugin.ex", "#{name}.ex", "#{name}/application.ex"] do
      compiled = for {m, _} <- Code.compile_file(Path.join([dir, "lib", file])), do: m
      on_exit(fn -> purge_modules(compiled) end)
    end

    saved =
      for k <- [:approval_hook, :product_tool], do: {k, Application.get_env(:helyx_plugins, k)}

    Application.put_env(app, :providers, [Fake])
    if token = opts[:server_token], do: Application.put_env(app, :server_token, token)
    if opts[:safe_mode], do: Application.put_env(app, :safe_mode, true)

    on_exit(fn ->
      for k <- [:providers, :server_token, :safe_mode, :safe_mode_file],
          do: Application.delete_env(app, k)

      Enum.each(saved, &restore_helyx_env/1)
    end)

    %{
      app: app,
      mod: mod,
      core: Module.concat(mod, :Core),
      plugin: Module.concat(mod, :Plugin),
      ps: Module.concat(mod, :ProductSupervisor)
    }
  end

  defp start_app!(mod) do
    assert {:ok, sup} = Module.concat(mod, :Application).start(:normal, [])
    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)
    sup
  end

  defp restore_helyx_env({key, nil}), do: Application.delete_env(:helyx_plugins, key)
  defp restore_helyx_env({key, val}), do: Application.put_env(:helyx_plugins, key, val)

  defp purge_modules(modules) do
    for m <- modules do
      :code.purge(m)
      :code.delete(m)
    end
  end
end
