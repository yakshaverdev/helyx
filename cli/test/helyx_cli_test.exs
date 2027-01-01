defmodule HelyxCLITest do
  use ExUnit.Case, async: true

  alias HelyxCLI.{
    Catalog,
    CLI,
    CodeBridge,
    ControlClient,
    DesktopRuntime,
    Dev,
    MCP,
    Scaffold,
    Wizard
  }

  @moduletag :tmp_dir

  describe "Catalog" do
    test "normalizes platform aliases and always includes server" do
      assert {:ok, ["server", "desktop", "mobile"]} = Catalog.parse_platforms("macos,ios")
      assert {:ok, ["server", "mobile"]} = Catalog.parse_platforms("android")
      assert {:ok, ["server"]} = Catalog.parse_platforms("server")
      assert {:error, msg} = Catalog.parse_platforms("toaster")
      assert msg =~ "unknown platform"
    end

    test "validates starter plugins, includes path_boundary by default, pairs MCP with ToolSearch, and matches real bundled modules" do
      assert "path_boundary" in Catalog.default_plugins()
      assert Catalog.plugin_modules(["mcp"]) == ["Helyx.Tool.MCP", "Helyx.Tool.ToolSearch"]
      assert Catalog.plugin_modules(["render_html"]) == ["Helyx.Tool.RenderHTML"]
      assert {:ok, ["skills", "mcp"]} = Catalog.parse_plugins("skills,mcp,skills")
      assert {:error, msg} = Catalog.parse_plugins("nonexistent")
      assert msg =~ "unknown plugin"

      # Every catalog module must exist as a real defmodule in plugins/bundled/lib.
      repo_root = Path.expand("../..", __DIR__)
      bundled_lib = Path.join([repo_root, "plugins", "bundled", "lib"])

      if File.dir?(bundled_lib) do
        defined_modules =
          bundled_lib
          |> Path.join("**/*.ex")
          |> Path.wildcard()
          |> Enum.flat_map(fn file ->
            content = File.read!(file)

            Regex.scan(~r/defmodule\s+([A-Z][A-Za-z0-9_.]+)/, content)
            |> Enum.map(&Enum.at(&1, 1))
          end)
          |> MapSet.new()

        for mod <- Catalog.plugin_modules(Catalog.supported_plugins()) do
          assert MapSet.member?(defined_modules, mod),
                 "Catalog module #{mod} not found in plugins/bundled/lib"
        end
      end

      assert %{label: "Claude Code", model: "claude-code/sonnet"} =
               Catalog.detect_provider(
                 find_executable: fn
                   "claude" -> "/usr/local/bin/claude"
                   _ -> nil
                 end,
                 get_env: fn _ -> nil end
               )

      assert %{label: "OpenAI API", model: "openai/gpt-5.1"} =
               Catalog.detect_provider(
                 find_executable: fn _ -> nil end,
                 get_env: fn
                   "OPENAI_API_KEY" -> "sk-test"
                   _ -> nil
                 end
               )

      assert nil ==
               Catalog.detect_provider(
                 find_executable: fn _ -> nil end,
                 get_env: fn _ -> nil end
               )
    end
  end

  describe "Scaffold" do
    test "generates a complete standalone product with per-app data_dir, path_boundary, manifest, and UI templates",
         %{tmp_dir: dir} do
      target = Path.join(dir, "crm")

      assert {:ok, %{spec: spec, files: files}} =
               Scaffold.generate("crm",
                 dir: target,
                 intent: "Remember people I meet and when to follow up."
               )

      assert spec.app == "crm"
      assert spec.module == "Crm"
      assert spec.platforms == ["server", "desktop", "mobile"]
      refute spec.custom_ui
      assert length(files) == 18

      # .tool-versions pins Erlang and Elixir so mise picks the right toolchain inside the new repo.
      tool_versions = File.read!(Path.join(target, ".tool-versions"))
      assert tool_versions =~ "erlang #{Catalog.erlang_version()}"
      assert tool_versions =~ "elixir #{Catalog.elixir_version()}"

      # AGENTS.md and CLAUDE.md point external and harness agents to versioned Helyx guides.
      agents_md = File.read!(Path.join(target, "AGENTS.md"))
      assert agents_md =~ "deps/helyx_plugins/plugins/bundled/priv/guides/"
      assert agents_md =~ ~s|action: "guide"|
      assert agents_md =~ "helyx_discover"
      assert File.read!(Path.join(target, "CLAUDE.md")) == "@AGENTS.md\n"

      # Default mix.exs uses GitHub deps on yakshaverdev/helyx (no local build paths).
      mix_exs = File.read!(Path.join(target, "mix.exs"))
      assert mix_exs =~ ~s|github: "yakshaverdev/helyx", branch: "master", override: true|

      assert mix_exs =~
               ~s|github: "yakshaverdev/helyx", subdir: "plugins/bundled", branch: "master"|

      refute mix_exs =~ target

      # --helyx-ref pins an explicit git ref and conflicts with --helyx-path.
      ref_target = Path.join(dir, "crm_ref")
      assert {:ok, _} = Scaffold.generate("crm_ref", dir: ref_target, helyx_ref: "v0.1.0")
      ref_mix = File.read!(Path.join(ref_target, "mix.exs"))
      assert ref_mix =~ ~s|github: "yakshaverdev/helyx", ref: "v0.1.0", override: true|
      assert ref_mix =~ ~s|subdir: "plugins/bundled", ref: "v0.1.0"|

      assert {:error, conflict_src} =
               Scaffold.generate("crm_bad",
                 dir: Path.join(dir, "crm_bad"),
                 helyx_path: Path.expand("../..", __DIR__),
                 helyx_ref: "v0.1.0"
               )

      assert conflict_src =~ "not both"

      # Overlong app name (> 63 chars) is rejected cleanly without raising SystemLimitError.
      assert {:error, too_long} = Scaffold.validate_name(String.duplicate("a", 250))
      assert too_long =~ "too long"

      # Runtime config uses a product-specific default data_dir and never embeds build paths.
      runtime_exs = File.read!(Path.join(target, "config/runtime.exs"))
      assert runtime_exs =~ "HELYX_DATA_DIR"
      assert runtime_exs =~ "~/.helyx/products/crm"
      assert runtime_exs =~ "HELYX_SOURCE_DIR"
      refute runtime_exs =~ target

      # Application configures path_boundary_hook, product_tool, and default product_db wiring.
      app_ex = File.read!(Path.join(target, "lib/crm/application.ex"))
      assert app_ex =~ "path_boundary_hook:"
      assert app_ex =~ "product_db: [db: Crm.db_name(core_name), data_dir: data_dir]"
      assert app_ex =~ "app: :crm"
      assert app_ex =~ ~s|name: "Crm"|
      assert app_ex =~ "source_dir: source_dir"

      crm_ex = File.read!(Path.join(target, "lib/crm.ex"))
      assert crm_ex =~ "Helyx.Hook.PathBoundary"
      assert crm_ex =~ "Helyx.Tool.DataQuery"
      assert crm_ex =~ "Helyx.Tool.DataWrite"

      assert crm_ex =~
               "{Helyx.DB.Server, data_dir: data_dir, name: db_name(core), migrations: []}"

      assert crm_ex =~ "Helyx.UI.Extension"
      assert crm_ex =~ "Crm.Screens.Home"

      # Default cross-platform scaffold generates a clean schema-free Helyx.UI screen without Node/TS boilerplate.
      home_ex = File.read!(Path.join(target, "lib/crm/screens/home.ex"))
      assert home_ex =~ "@behaviour Helyx.UI.Screen"
      assert home_ex =~ "Remember people I meet and when to follow up."
      assert home_ex =~ "Elixir.Crm.runtime_versions()"
      assert home_ex =~ "app.db (ready)"
      refute File.exists?(Path.join(target, "clients/desktop/index.tsx"))
      refute File.exists?(Path.join(target, "clients/desktop/tsconfig.json"))
      refute File.exists?(Path.join(target, "clients/mobile/App.tsx"))

      # Product names colliding with aliased Helyx modules (`UI`) stay fully qualified.
      ui_app_dir = Path.join(dir, "u_i")
      assert {:ok, _} = Scaffold.generate("u_i", dir: ui_app_dir)

      assert File.read!(Path.join(ui_app_dir, "lib/u_i/screens/home.ex")) =~
               "Elixir.UI.runtime_versions()"

      # Mobile-only `--custom-ui` README does not reference a non-existent Desktop template.
      mob_custom_dir = Path.join(dir, "mob_custom")

      assert {:ok, _} =
               Scaffold.generate("mob_custom",
                 dir: mob_custom_dir,
                 platforms: "mobile",
                 custom_ui: true
               )

      refute File.read!(Path.join(mob_custom_dir, "README.md")) =~ "clients/desktop/index.tsx"
      refute File.exists?(Path.join(mob_custom_dir, "clients/desktop/index.tsx"))
      assert File.regular?(Path.join(mob_custom_dir, "clients/mobile/App.tsx"))

      # CLI packaged UI catalog stays byte-identical to plugins/bundled/priv/ui/catalog.json.
      cli_catalog_path = Path.expand("../priv/ui/catalog.json", __DIR__)
      bundled_catalog_path = Path.expand("../../plugins/bundled/priv/ui/catalog.json", __DIR__)
      assert File.read!(cli_catalog_path) == File.read!(bundled_catalog_path)
      assert Catalog.ui_catalog()["version"] == 1
      assert "chart" in Catalog.ui_catalog()["node_types"]

      # --no-db omits Helyx.DB.Server, product_db config, and data tools while keeping stateless Helyx.UI.
      nodb_target = Path.join(dir, "crm_nodb")

      assert {:ok, %{spec: nodb_spec}} =
               Scaffold.generate("crm_nodb", dir: nodb_target, db: false)

      refute nodb_spec.db
      refute "product_db" in nodb_spec.plugins
      nodb_mod = File.read!(Path.join(nodb_target, "lib/crm_nodb.ex"))
      nodb_app = File.read!(Path.join(nodb_target, "lib/crm_nodb/application.ex"))
      nodb_home = File.read!(Path.join(nodb_target, "lib/crm_nodb/screens/home.ex"))
      refute nodb_mod =~ "Helyx.DB.Server"
      refute nodb_mod =~ "Helyx.Tool.DataQuery"
      refute nodb_app =~ "product_db:"
      assert nodb_mod =~ "def children(_ctx), do: []"
      assert nodb_mod =~ "Helyx.UI.Extension"
      assert nodb_home =~ "@behaviour Helyx.UI.Screen"
      assert nodb_home =~ ~s|"disabled"|

      assert {:error, conflict_db} =
               Scaffold.generate("crm_nodb_bad",
                 dir: Path.join(dir, "crm_nodb_bad"),
                 db: false,
                 plugins: "read,product_db"
               )

      assert conflict_db =~ "--no-db"

      assert {:error, conflict_custom_ui} =
               Scaffold.generate("server_custom_bad",
                 dir: Path.join(dir, "server_custom_bad"),
                 platforms: "server",
                 custom_ui: true
               )

      assert conflict_custom_ui =~ "--custom-ui"

      # Packaged manifest distinguishes generator version from framework requirements.
      manifest = target |> Path.join("priv/helyx_manifest.json") |> File.read!() |> JSON.decode!()
      assert manifest["app"] == "crm"
      assert manifest["generator_version"] == Catalog.generator_version()

      assert manifest["dependency_requirements"] == %{
               "helyx" => "github:yakshaverdev/helyx@master",
               "helyx_plugins" => "github:yakshaverdev/helyx@master"
             }

      assert manifest["intent"] == "Remember people I meet and when to follow up."

      # Opt-in --custom-ui generates live editable Desktop TSX + Mobile RN templates alongside Helyx.UI.
      custom_target = Path.join(dir, "crm_custom")

      assert {:ok, %{spec: custom_spec, files: custom_files}} =
               Scaffold.generate("crm_custom",
                 dir: custom_target,
                 custom_ui: true,
                 intent: "Remember people I meet and when to follow up."
               )

      assert custom_spec.custom_ui
      assert length(custom_files) == 22
      assert File.regular?(Path.join(custom_target, "lib/crm_custom/screens/home.ex"))

      desktop_ui = File.read!(Path.join(custom_target, "clients/desktop/index.tsx"))
      assert desktop_ui =~ ~s|workspace: "canvas"|
      assert desktop_ui =~ "function CustomScreen"
      assert desktop_ui =~ ~s|id: "custom"|
      assert desktop_ui =~ "screens: [customScreen]"
      refute File.exists?(Path.join(custom_target, "clients/desktop/main.tsx"))

      desktop_tsconfig_path = Path.join(custom_target, "clients/desktop/tsconfig.json")
      assert File.regular?(desktop_tsconfig_path)
      desktop_tsconfig = desktop_tsconfig_path |> File.read!() |> JSON.decode!()

      assert is_list(
               get_in(desktop_tsconfig, [
                 "compilerOptions",
                 "paths",
                 "@helyx/desktop-shell/shell/regions"
               ])
             )

      assert is_list(get_in(desktop_tsconfig, ["compilerOptions", "paths", "react-dom"]))
      assert Enum.any?(desktop_tsconfig["include"], &String.ends_with?(&1, "/assets.d.ts"))

      # Verify real tsc type-checks the starter screen (required on CI) and esbuild bundles if present.
      real_esbuild = Path.expand("../../clients/desktop/node_modules/.bin/esbuild", __DIR__)
      real_tsc = Path.expand("../../clients/desktop/node_modules/.bin/tsc", __DIR__)

      if System.get_env("CI") == "true" do
        assert File.regular?(real_tsc),
               "CI must install clients/desktop/node_modules for tsc check"
      end

      if File.regular?(real_tsc) do
        # Simulate `mix deps.get` GitHub checkout layout (`deps/helyx_plugins/plugins/bundled/priv/desktop_types`).
        deps_dir = Path.join(custom_target, "deps")
        File.mkdir_p!(deps_dir)
        File.ln_s!(Path.expand("../..", __DIR__), Path.join(deps_dir, "helyx_plugins"))

        # Confirm CSS/PNG imports type-check even in files that never import `regions`.
        asset_probe = Path.join(custom_target, "clients/desktop/asset_probe.tsx")

        File.write!(
          asset_probe,
          ~s(import "./panel.css";\nimport logo from "./logo.png";\nexport const img = <img src={logo} alt="logo" />;\n)
        )

        {tsc_out, tsc_status} =
          System.cmd(real_tsc, ["--noEmit", "-p", desktop_tsconfig_path], stderr_to_stdout: true)

        File.rm!(asset_probe)
        assert tsc_status == 0, "scaffolded Desktop tsconfig failed tsc:\n#{tsc_out}"
      end

      if File.regular?(real_esbuild) do
        out_js = Path.join(dir, "starter_bundle.js")

        {eb_out, eb_status} =
          System.cmd(
            real_esbuild,
            [
              Path.join(custom_target, "clients/desktop/index.tsx"),
              "--bundle",
              "--format=cjs",
              "--jsx=automatic",
              "--target=safari16",
              "--tsconfig-raw={}",
              "--external:react",
              "--external:react/jsx-runtime",
              "--external:react-dom",
              "--external:@helyx/desktop-shell/*",
              "--outfile=" <> out_js
            ],
            stderr_to_stdout: true
          )

        assert eb_status == 0, eb_out
        bundled = File.read!(out_js)
        assert bundled =~ ~s|require("react")|
        assert bundled =~ ~s|require("react/jsx-runtime")|
        assert bundled =~ ~s|require("@helyx/desktop-shell/shell/icons")|
      end

      mobile_app = File.read!(Path.join(custom_target, "clients/mobile/App.tsx"))
      assert mobile_app =~ "import { HelyxApp, type ProductLoader }"
      assert mobile_app =~ "loadProduct: ProductLoader"
    end

    test "supports server-only generation and rejects colliding stdlib/dep names or non-empty target before writing",
         %{tmp_dir: dir} do
      server_dir = Path.join(dir, "daemon_app")

      assert {:ok, %{spec: spec}} =
               Scaffold.generate("daemon_app",
                 dir: server_dir,
                 platforms: "server",
                 plugins: "read,schedule"
               )

      assert spec.platforms == ["server"]
      refute File.exists?(Path.join(server_dir, "lib/daemon_app/screens/home.ex"))

      assert File.read!(Path.join(server_dir, "lib/daemon_app.ex")) =~
               "def wire_extensions, do: []"

      refute File.read!(Path.join(server_dir, "README.md")) =~ "Your `Helyx.UI` screens"
      refute File.read!(Path.join(server_dir, "AGENTS.md")) =~ "lib/daemon_app/screens/"
      refute File.exists?(Path.join(server_dir, "clients/desktop/index.tsx"))
      refute File.exists?(Path.join(server_dir, "clients/desktop/tsconfig.json"))
      refute File.exists?(Path.join(server_dir, "clients/mobile/App.tsx"))

      # Non-empty directory rejected before writing.
      nonempty = Path.join(dir, "taken")
      File.mkdir_p!(nonempty)
      File.write!(Path.join(nonempty, "keep.txt"), "data")
      assert {:error, msg} = Scaffold.generate("fieldnotes", dir: nonempty)
      assert msg =~ "not empty"
      assert File.ls!(nonempty) == ["keep.txt"]

      # Reserved, keyword, dependency, invalid, and Elixir stdlib-colliding names rejected before writing.
      for bad <- [
            "",
            "123app",
            "nil",
            "true",
            "false",
            "hex",
            "helyx",
            "coding_agent",
            "calendar",
            "agent",
            "task",
            "registry",
            "jason",
            "finch",
            "bad__name",
            "bad_"
          ] do
        bad_dir = Path.join(dir, "never_created_#{:erlang.phash2(bad)}")
        assert {:error, _} = Scaffold.generate(bad, dir: bad_dir), "expected rejection for #{bad}"
        refute File.exists?(bad_dir)
      end
    end
  end

  describe "Wizard and CLI" do
    test "3-step wizard collects defaults, quotes cd path with spaces, and works without provider credentials",
         %{tmp_dir: dir} do
      target = Path.join(dir, "crm + notes")

      {:ok, agent} =
        Agent.start_link(fn -> ["fieldnotes\n", "\n", "Track field research notes.\n"] end)

      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      read = fn _prompt ->
        Agent.get_and_update(agent, fn
          [h | t] -> {h, t}
          [] -> {:eof, []}
        end)
      end

      {:ok, out_agent} = Agent.start_link(fn -> [] end)
      on_exit(fn -> if Process.alive?(out_agent), do: Agent.stop(out_agent) end)
      write = fn line -> Agent.update(out_agent, &[line | &1]) end

      assert {:ok, collected} =
               Wizard.collect(nil,
                 read: read,
                 write: write,
                 find_executable: fn _ -> nil end,
                 get_env: fn _ -> nil end
               )

      assert collected == %{
               name: "fieldnotes",
               platforms: ["server", "desktop", "mobile"],
               intent: "Track field research notes."
             }

      status =
        CLI.run(["new", "fieldnotes", "--dir", target, "--no-interactive"],
          write: write,
          write_err: write,
          find_executable: fn _ -> nil end,
          get_env: fn _ -> nil end,
          file_regular?: fn _ -> false end
        )

      assert status == 0
      assert File.regular?(Path.join(target, "mix.exs"))
      assert File.regular?(Path.join(target, "lib/fieldnotes/screens/home.ex"))
      refute File.exists?(Path.join(target, "clients/desktop/index.tsx"))
      output = out_agent |> Agent.get(&Enum.reverse/1) |> Enum.join("\n")
      assert output =~ "Fieldnotes is ready"
      assert output =~ "'#{Path.relative_to_cwd(target)}'"

      custom_target = Path.join(dir, "fieldnotes_custom")

      assert 0 ==
               CLI.run(
                 [
                   "new",
                   "fieldnotes_custom",
                   "--dir",
                   custom_target,
                   "--custom-ui",
                   "--no-interactive"
                 ],
                 write: write,
                 write_err: write,
                 find_executable: fn _ -> nil end,
                 get_env: fn _ -> nil end,
                 file_regular?: fn _ -> false end
               )

      assert File.regular?(Path.join(custom_target, "lib/fieldnotes_custom/screens/home.ex"))
      assert File.regular?(Path.join(custom_target, "clients/desktop/index.tsx"))
      assert File.regular?(Path.join(custom_target, "clients/mobile/App.tsx"))

      assert 1 ==
               CLI.run(
                 [
                   "new",
                   "bad_srv",
                   "--dir",
                   Path.join(dir, "bad_srv"),
                   "--platforms",
                   "server",
                   "--custom-ui",
                   "--no-interactive"
                 ],
                 write: write,
                 write_err: write,
                 find_executable: fn _ -> nil end,
                 get_env: fn _ -> nil end,
                 file_regular?: fn _ -> false end
               )
    end

    test "delegates Code invocations when helyx-code-cli is installed, hints without leaking args when absent, and checks PATH order",
         %{tmp_dir: dir} do
      {out_a, err_a, status_a} = run_cli(["--version"], code_cli: nil)
      assert status_a == 0
      assert out_a =~ "helyx_cli #{Catalog.generator_version()}"
      assert err_a == ""

      # With only helyx_cli installed: bare `helyx` shows help (exit 0); Code commands hint without leaking args.
      {out_help, _, status_help} = run_cli([], code_cli: nil)
      assert status_help == 0
      assert out_help =~ "helyx new"

      for argv <- [
            ["code"],
            ["--app", "code"],
            ["serve"],
            ["pair", "--token", "super-secret-link"],
            ["-p", "secret-prompt"],
            [dir]
          ] do
        {_out, err, status} = run_cli(argv, code_cli: nil)
        assert status == 1
        assert err =~ "helyx-code-cli"
        refute err =~ "super-secret-link"
        refute err =~ "secret-prompt"
      end

      # With helyx-code-cli installed: delegates Code commands and bare `helyx` preserving argv & exit status.
      delegated = Agent.start_link(fn -> [] end) |> elem(1)
      on_exit(fn -> if Process.alive?(delegated), do: Agent.stop(delegated) end)

      run_cmd = fn exe, argv ->
        Agent.update(delegated, &[{exe, argv} | &1])
        42
      end

      for argv <- [[], ["code", dir], ["--app", "code"], ["serve", "--port", "0"], ["-p", "hi"]] do
        {_out, _err, status} = run_cli(argv, code_cli: "/bin/helyx-code-cli", run_cmd: run_cmd)
        assert status == 42
      end

      assert Agent.get(delegated, &length/1) == 5

      # Legacy Code launcher warning triggers ONLY when earlier on PATH than self_path.
      legacy_dir = Path.join(dir, "legacy_bin")
      escript_dir = Path.join(dir, "escript_bin")
      File.mkdir_p!(legacy_dir)
      File.mkdir_p!(escript_dir)
      File.write!(Path.join(legacy_dir, "helyx"), "#!/bin/sh\nexec helyx-code-cli \"$@\"\n")
      self_bin = Path.join(escript_dir, "helyx")

      assert CodeBridge.legacy_launcher_warning(
               self_path: self_bin,
               get_env: fn
                 "PATH" -> "#{legacy_dir}:#{escript_dir}"
                 _ -> nil
               end
             ) =~ "legacy Helyx Code launcher"

      assert nil ==
               CodeBridge.legacy_launcher_warning(
                 self_path: self_bin,
                 get_env: fn
                   "PATH" -> "#{escript_dir}:#{legacy_dir}"
                   _ -> nil
                 end
               )

      # Burrito binaries installed via symlink (e.g. Homebrew bin -> Cellar) match via
      # `__BURRITO_BIN_PATH` file identity when running under Burrito (`RELEASE_ROOT == code_root`).
      cellar_dir = Path.join(dir, "cellar_bin")
      brew_dir = Path.join(dir, "brew_bin")
      burrito_root = Path.join(dir, "burrito_root")
      File.mkdir_p!(cellar_dir)
      File.mkdir_p!(brew_dir)
      real_burrito = Path.join(cellar_dir, "helyx")
      File.write!(real_burrito, <<0x7F, "ELF">>)
      File.ln_s!(real_burrito, Path.join(brew_dir, "helyx"))

      assert nil ==
               CodeBridge.legacy_launcher_warning(
                 mix_loaded?: false,
                 code_root: burrito_root,
                 get_env: fn
                   "PATH" -> "#{brew_dir}:#{legacy_dir}"
                   "__BURRITO" -> "1"
                   "RELEASE_ROOT" -> burrito_root
                   "__BURRITO_BIN_PATH" -> real_burrito
                   _ -> nil
                 end
               )

      assert CodeBridge.legacy_launcher_warning(
               mix_loaded?: false,
               code_root: burrito_root,
               get_env: fn
                 "PATH" -> "#{legacy_dir}:#{brew_dir}"
                 "__BURRITO" -> "1"
                 "RELEASE_ROOT" -> burrito_root
                 "__BURRITO_BIN_PATH" -> real_burrito
                 _ -> nil
               end
             ) =~ "legacy Helyx Code launcher"

      # Scrubbing Burrito PATH removes embedded release/ERTS bin dirs while keeping user PATH intact.
      assert CodeBridge.scrub_burrito_path(
               "#{burrito_root}/erts-16.4.0.6/bin:#{burrito_root}/bin:/opt/homebrew/bin:/usr/bin",
               burrito_root
             ) == "/opt/homebrew/bin:/usr/bin"

      # Standalone Burrito mode activates only when `__BURRITO` is set outside Mix and
      # `RELEASE_ROOT` matches `:code.root_dir()` (ignoring leaked env vars in escripts/tests).
      assert HelyxCLI.Application.standalone_burrito?(
               get_env: fn
                 "__BURRITO" -> "1"
                 "RELEASE_ROOT" -> burrito_root
                 _ -> nil
               end,
               mix_loaded?: false,
               code_root: burrito_root
             )

      refute HelyxCLI.Application.standalone_burrito?(
               get_env: fn
                 "__BURRITO" -> "1"
                 "RELEASE_ROOT" -> burrito_root
                 _ -> nil
               end,
               mix_loaded?: true,
               code_root: burrito_root
             )

      refute HelyxCLI.Application.standalone_burrito?(
               get_env: fn
                 "__BURRITO" -> "1"
                 "RELEASE_ROOT" -> burrito_root
                 _ -> nil
               end,
               mix_loaded?: false,
               code_root: "/usr/local/lib/erlang"
             )

      refute HelyxCLI.Application.standalone_burrito?(
               get_env: fn _ -> nil end,
               mix_loaded?: false,
               code_root: burrito_root
             )
    end

    test "ControlClient resolves targets, signs HMAC proofs, rejects non-loopback server.json, and MCP handles stdio JSON-RPC",
         %{tmp_dir: dir} do
      products_root = Path.join(dir, "products")
      fn_dir = Path.join(products_root, "fieldnotes")
      File.mkdir_p!(fn_dir)

      token = "top-secret-token"

      File.write!(
        Path.join(fn_dir, "server.json"),
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_234, "token" => token})
      )

      # Resolves from explicit --product, checkout manifest, and single-product fallback; rejects ambiguity.
      assert {:ok, %{app: "fieldnotes", data_dir: ^fn_dir}} =
               ControlClient.resolve_target(
                 product: "fieldnotes",
                 products_root: products_root,
                 cwd: dir,
                 get_env: fn _ -> nil end
               )

      assert {:ok, %{app: "fieldnotes", data_dir: ^fn_dir}} =
               ControlClient.resolve_target(
                 products_root: products_root,
                 cwd: dir,
                 get_env: fn _ -> nil end
               )

      other_dir = Path.join(products_root, "crm")
      File.mkdir_p!(other_dir)

      File.write!(
        Path.join(other_dir, "server.json"),
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_235, "token" => "tok2"})
      )

      assert {:error, ambig} =
               ControlClient.resolve_target(
                 products_root: products_root,
                 cwd: dir,
                 get_env: fn _ -> nil end
               )

      assert ambig =~ "multiple Helyx products"

      # Refuses non-loopback address in server.json.
      bad_dir = Path.join(dir, "remote_srv")
      File.mkdir_p!(bad_dir)

      File.write!(
        Path.join(bad_dir, "server.json"),
        JSON.encode!(%{"address" => "203.0.113.10", "port" => 4040, "token" => "t"})
      )

      assert {:error, non_loop} = ControlClient.call("status", %{}, data_dir: bad_dir)
      assert non_loop =~ "non-loopback"

      # Rejects conflicting or empty --product / --data-dir selectors (never falls back to env).
      assert {:error, conflict} =
               ControlClient.resolve_target(product: "fieldnotes", data_dir: fn_dir)

      assert conflict =~ "not both"

      assert {:error, empty_prod} =
               ControlClient.resolve_target(
                 product: "",
                 get_env: fn "HELYX_DATA_DIR" -> fn_dir end
               )

      assert empty_prod =~ "invalid `--product`"

      {_empty_out, empty_err, empty_code} =
        run_cli(["reload", "--product", ""],
          get_env: fn "HELYX_DATA_DIR" -> fn_dir end,
          http_post: fn _url, _h, _b, _t -> flunk("must not hit server on empty --product") end
        )

      assert empty_code == 1
      assert empty_err =~ "invalid `--product`"

      # Normalizes wildcard 0.0.0.0 to 127.0.0.1 and supports live IPv6 ::1 via :httpc.
      wild_dir = Path.join(dir, "wild_srv")
      File.mkdir_p!(wild_dir)

      File.write!(
        Path.join(wild_dir, "server.json"),
        JSON.encode!(%{"address" => "0.0.0.0", "port" => 41_236, "token" => token})
      )

      assert {:ok, %{"app" => "wild"}} =
               ControlClient.call("status", %{},
                 data_dir: wild_dir,
                 http_post: fn url, _headers, _body, _timeout ->
                   assert url == "http://127.0.0.1:41236/control"

                   {:ok, 200,
                    JSON.encode!(%{
                      "ok" => true,
                      "result" => %{"app" => "wild", "mode" => "full"}
                    })}
                 end
               )

      case :gen_tcp.listen(0, [:inet6, :binary, active: false, ip: {0, 0, 0, 0, 0, 0, 0, 1}]) do
        {:ok, v6_listen} ->
          {:ok, v6_port} = :inet.port(v6_listen)

          v6_task =
            Task.async(fn ->
              {:ok, sock} = :gen_tcp.accept(v6_listen, 5_000)
              {:ok, _req} = :gen_tcp.recv(sock, 0, 5_000)
              body = JSON.encode!(%{"ok" => true, "result" => %{"app" => "v6app"}})

              :gen_tcp.send(
                sock,
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
                  body
              )

              :gen_tcp.close(sock)
              :gen_tcp.close(v6_listen)
            end)

          v6_dir = Path.join(dir, "v6_srv")
          File.mkdir_p!(v6_dir)

          File.write!(
            Path.join(v6_dir, "server.json"),
            JSON.encode!(%{"address" => "::1", "port" => v6_port, "token" => token})
          )

          assert {:ok, %{"app" => "v6app"}} = ControlClient.call("status", %{}, data_dir: v6_dir)
          Task.await(v6_task, 5_000)

        {:error, _no_ipv6} ->
          :ok
      end

      # Discovery includes explicit --data-dir and distinguishes timeout ("unknown") from econnrefused (false).
      discovered =
        ControlClient.discover_products(
          products_root: products_root,
          data_dir: wild_dir,
          cwd: dir,
          get_env: fn _ -> nil end,
          http_post: fn url, _headers, _body, _timeout ->
            cond do
              String.contains?(url, ":41234/") ->
                {:ok, 200,
                 JSON.encode!(%{
                   "ok" => true,
                   "result" => %{"app" => "fieldnotes", "mode" => "full"}
                 })}

              String.contains?(url, ":41235/") ->
                {:error, :timeout}

              true ->
                {:error, :econnrefused}
            end
          end
        )

      by_dir = Map.new(discovered, &{&1["data_dir"], &1})
      assert by_dir[fn_dir]["running"] == true
      assert by_dir[other_dir]["running"] == "unknown"
      assert by_dir[other_dir]["error"] =~ "timed out"
      assert by_dir[wild_dir]["running"] == false

      # Verifies HMAC-SHA256 proof headers and never sends the raw token.
      http_post = fn url, headers, body, _timeout ->
        assert url in ["http://127.0.0.1:41234/control", "http://127.0.0.1:41235/control"]
        header_map = Map.new(headers)
        nonce = header_map["x-helyx-nonce"]
        proof = header_map["x-helyx-proof"]
        refute proof == token
        expected_tok = if String.contains?(url, ":41235/"), do: "tok2", else: token

        expected =
          Base.encode64(:crypto.mac(:hmac, :sha256, :crypto.hash(:sha256, expected_tok), nonce))

        assert proof == expected

        case JSON.decode!(body) do
          %{"action" => "status"} ->
            if String.contains?(url, ":41235/") do
              # Simulate an older server that omits guide_topics/api_modules.
              {:ok, 200,
               JSON.encode!(%{
                 "ok" => true,
                 "result" => %{"app" => "crm", "mode" => "full", "running" => true}
               })}
            else
              {:ok, 200,
               JSON.encode!(%{
                 "ok" => true,
                 "result" => %{
                   "app" => "fieldnotes",
                   "mode" => "full",
                   "running" => true,
                   "guide_topics" => ["extend", "ui_screens", "reload_and_safety"],
                   "api_modules" => ["Helyx.Changes", "Helyx.Transport.WebSocket.Extension"]
                 }
               })}
            end

          %{"action" => "guide", "topic" => "extend"} ->
            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{"topic" => "extend", "content" => "# Extending Helyx"}
             })}

          %{"action" => "reload"} = req ->
            refute Map.has_key?(req, "scope")

            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{
                 "loaded" => [],
                 "unloaded" => [],
                 "plugins" => [],
                 "scope" => "all"
               }
             })}

          %{"action" => "reload_scoped", "scope" => scope} ->
            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{
                 "loaded" => [],
                 "unloaded" => [],
                 "plugins" => [],
                 "scope" => scope,
                 "ui" => %{"status" => "ready", "sha" => "abcdef1234567890"}
               }
             })}

          %{"action" => "ops"} ->
            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{
                 "ops" => [%{"name" => "items.list", "access" => "credential", "params" => %{}}]
               }
             })}

          %{"action" => "invoke", "op" => "items.list", "params" => p} ->
            {:ok, 200,
             JSON.encode!(%{"ok" => true, "result" => %{"items" => ["a"], "echo" => p}})}
        end
      end

      assert {:ok, %{"app" => "fieldnotes"}} =
               ControlClient.call("status", %{},
                 data_dir: fn_dir,
                 http_post: http_post
               )

      # CLI commands format JSON/plain output cleanly (including `ops` and `op`).
      {status_out, status_err, status_code} =
        run_cli(["status", "--data-dir", fn_dir, "--json"], http_post: http_post)

      assert status_code == 0
      assert status_err == ""
      assert %{"app" => "fieldnotes", "mode" => "full"} = JSON.decode!(status_out)

      {ops_out, "", 0} = run_cli(["ops", "--data-dir", fn_dir, "--json"], http_post: http_post)
      assert %{"ops" => [%{"name" => "items.list"}]} = JSON.decode!(ops_out)

      {op_out, "", 0} =
        run_cli(["op", "items.list", ~s({"limit":1}), "--data-dir", fn_dir], http_post: http_post)

      assert %{"items" => ["a"], "echo" => %{"limit" => 1}} = JSON.decode!(op_out)

      {rel_out, "", 0} =
        run_cli(["reload", "--scope", "ui", "--data-dir", fn_dir, "--json"], http_post: http_post)

      assert %{"scope" => "ui"} = JSON.decode!(rel_out)

      {rel_plain, "", 0} =
        run_cli(["reload", "--scope", "ui", "--data-dir", fn_dir], http_post: http_post)

      assert rel_plain =~ "ui: ready (abcdef12)"

      {"", bad_scope_err, 1} =
        run_cli(["reload", "--scope", "bogus", "--data-dir", fn_dir], http_post: http_post)

      assert bad_scope_err =~ "invalid `--scope`"

      # 2-tool progressive MCP stdio server (`helyx_discover` + `helyx_run`).
      new_mcp_dir = Path.join(dir, "mcp_created_app")

      inputs = [
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize",
          "params" => %{"protocolVersion" => "2025-06-18"}
        }),
        JSON.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"}),
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "ping"}),
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => 3, "method" => "tools/list"}),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 4,
          "method" => "tools/call",
          "params" => %{"name" => "helyx_discover", "arguments" => %{"query" => "items"}}
        }),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 5,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{"action" => "guide", "params" => %{"topic" => "extend"}}
          }
        }),
        # Per-call `product` MUST override startup `--data-dir` (never hit fieldnotes!).
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 6,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{"action" => "status", "params" => %{"product" => "crm"}}
          }
        }),
        # `helyx_run` invokes live product wire_extensions ops and scaffolds new products via `new`.
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 13,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{
              "action" => "op",
              "params" => %{"op" => "items.list", "params" => %{"limit" => 2}}
            }
          }
        }),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 14,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{
              "action" => "new",
              "params" => %{"name" => "mcp_demo", "dir" => new_mcp_dir}
            }
          }
        }),
        # Malformed params / non-map arguments / invalid target args must fail without mutating startup target.
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 7,
          "method" => "tools/call",
          "params" => [1]
        }),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 8,
          "method" => "tools/call",
          "params" => %{"name" => "helyx_run", "arguments" => false}
        }),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 9,
          "method" => "tools/call",
          "params" => %{"name" => "helyx_run", "arguments" => nil}
        }),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 10,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{"action" => "reload", "params" => %{"product" => false}}
          }
        }),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 11,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{"action" => "reload", "params" => %{"data_dir" => ""}}
          }
        }),
        # Misplaced top-level `product` or unknown param key MUST fail instead of hitting startup target.
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 15,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{
              "action" => "safe_mode",
              "product" => "crm",
              "params" => %{"mode" => "enter"}
            }
          }
        }),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 16,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{"action" => "reload", "params" => %{"prodcut" => "crm"}}
          }
        }),
        # Invalid explicit target in `helyx_discover` MUST return an error instead of empty ops.
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 17,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_discover",
            "arguments" => %{"product" => "my-app"}
          }
        }),
        # Scoped UI reload works and invalid scope is rejected before hitting the server.
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 18,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{"action" => "reload", "params" => %{"scope" => "ui"}}
          }
        }),
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 19,
          "method" => "tools/call",
          "params" => %{
            "name" => "helyx_run",
            "arguments" => %{"action" => "reload", "params" => %{"scope" => "bogus"}}
          }
        }),
        # JSON-RPC response frame must produce no reply.
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => 12, "result" => %{}}),
        "{not json"
      ]

      {:ok, in_agent} = Agent.start_link(fn -> inputs end)
      {:ok, out_agent} = Agent.start_link(fn -> [] end)
      on_exit(fn -> if Process.alive?(in_agent), do: Agent.stop(in_agent) end)
      on_exit(fn -> if Process.alive?(out_agent), do: Agent.stop(out_agent) end)

      read_line = fn ->
        Agent.get_and_update(in_agent, fn
          [h | t] -> {h <> "\n", t}
          [] -> {:eof, []}
        end)
      end

      assert 0 ==
               MCP.serve(
                 data_dir: fn_dir,
                 products_root: products_root,
                 http_post: http_post,
                 read_line: read_line,
                 write_line: fn line -> Agent.update(out_agent, &[line | &1]) end
               )

      replies = out_agent |> Agent.get(&Enum.reverse/1) |> Enum.map(&JSON.decode!/1)
      # Notification + response frame produced no replies -> 19 replies for 21 inputs.
      assert length(replies) == 19
      assert %{"id" => 1, "result" => %{"protocolVersion" => "2025-06-18"}} = Enum.at(replies, 0)
      assert %{"id" => 2, "result" => %{}} = Enum.at(replies, 1)
      assert %{"id" => 3, "result" => %{"tools" => tools}} = Enum.at(replies, 2)
      assert Enum.map(tools, & &1["name"]) == ["helyx_discover", "helyx_run"]

      assert %{
               "id" => 4,
               "result" => %{"isError" => false, "content" => [%{"text" => disc_text}]}
             } =
               Enum.at(replies, 3)

      assert %{
               "ops_target" => "fieldnotes",
               "product_ops" => [%{"name" => "items.list"}],
               "guide_topics" => ["extend", "ui_screens", "reload_and_safety"],
               "api_modules" => ["Helyx.Changes", "Helyx.Transport.WebSocket.Extension"],
               "ui_catalog" => %{"version" => 1, "icons" => icons},
               "ui_catalog_source" => "helyx_cli",
               "pairing" => %{"command" => "helyx dev --public"}
             } = JSON.decode!(disc_text)

      assert length(icons) == 30

      assert %{
               "id" => 5,
               "result" => %{"isError" => false, "content" => [%{"text" => "# Extending Helyx"}]}
             } =
               Enum.at(replies, 4)

      assert %{"id" => 6, "result" => %{"isError" => false, "content" => [%{"text" => crm_text}]}} =
               Enum.at(replies, 5)

      assert %{"app" => "crm"} = JSON.decode!(crm_text)

      assert %{"id" => 13, "result" => %{"isError" => false, "content" => [%{"text" => op_text}]}} =
               Enum.at(replies, 6)

      assert %{"items" => ["a"], "echo" => %{"limit" => 2}} = JSON.decode!(op_text)

      assert %{
               "id" => 14,
               "result" => %{"isError" => false, "content" => [%{"text" => new_text}]}
             } =
               Enum.at(replies, 7)

      assert %{"app" => "mcp_demo", "dir" => ^new_mcp_dir, "next_steps" => mcp_next_steps} =
               JSON.decode!(new_text)

      assert [cd_step, "helyx dev"] = mcp_next_steps
      assert cd_step == "cd '#{new_mcp_dir}'" or cd_step == "cd #{new_mcp_dir}"
      assert File.regular?(Path.join(new_mcp_dir, ".tool-versions"))
      assert File.read!(Path.join(new_mcp_dir, "AGENTS.md")) =~ "mise x -- mix test"
      assert ["helyx dev"] == Scaffold.next_steps(%{dir: File.cwd!()})

      assert ["cd ../sibling", "helyx dev"] ==
               Scaffold.next_steps(%{dir: Path.expand("../sibling")})

      assert ["cd '/tmp/my app'", "helyx dev"] ==
               Scaffold.next_steps(%{dir: "/tmp/my app"}, relative?: false)

      # Discovering a legacy product without guide metadata must not leak another product's lists.
      {:reply, %{"result" => %{"isError" => false, "content" => [%{"text" => crm_disc_text}]}}} =
        MCP.handle_message(
          %{
            "jsonrpc" => "2.0",
            "id" => 99,
            "method" => "tools/call",
            "params" => %{"name" => "helyx_discover", "arguments" => %{"product" => "crm"}}
          },
          data_dir: fn_dir,
          products_root: products_root,
          http_post: http_post
        )

      crm_disc = JSON.decode!(crm_disc_text)
      assert crm_disc["ops_target"] == "crm"
      refute Map.has_key?(crm_disc, "guide_topics")
      refute Map.has_key?(crm_disc, "api_modules")
      assert crm_disc["ui_catalog"] == Catalog.ui_catalog()
      assert crm_disc["pairing"]["command"] == "helyx dev --public"
      new_action = Enum.find(crm_disc["actions"], &(&1["name"] == "new"))
      assert new_action["params"]["platforms"] =~ "server"
      assert new_action["params"]["plugins"] =~ "compaction"
      assert new_action["params"]["plugins"] =~ "web_fetch"
      assert new_action["params"]["custom_ui"] =~ "boolean"

      # Offline discovery (zero running products) still exposes ui_catalog and pairing guidance.
      empty_products_root = Path.join(dir, "empty_products")
      File.mkdir_p!(empty_products_root)

      {:reply, %{"result" => %{"isError" => false, "content" => [%{"text" => empty_disc_text}]}}} =
        MCP.handle_message(
          %{
            "jsonrpc" => "2.0",
            "id" => 100,
            "method" => "tools/call",
            "params" => %{"name" => "helyx_discover", "arguments" => %{}}
          },
          products_root: empty_products_root,
          http_post: http_post
        )

      empty_disc = JSON.decode!(empty_disc_text)
      assert empty_disc["products"] == []
      assert empty_disc["ui_catalog"] == Catalog.ui_catalog()
      assert empty_disc["pairing"]["command"] == "helyx dev --public"

      # MCP `new` supports `custom_ui: true` and rejects non-boolean `custom_ui`.
      custom_mcp_dir = Path.join(dir, "mcp_custom_demo")

      {:reply, %{"result" => %{"isError" => false, "content" => [%{"text" => custom_new_text}]}}} =
        MCP.handle_message(
          %{
            "jsonrpc" => "2.0",
            "id" => 101,
            "method" => "tools/call",
            "params" => %{
              "name" => "helyx_run",
              "arguments" => %{
                "action" => "new",
                "params" => %{
                  "name" => "mcp_custom_demo",
                  "dir" => custom_mcp_dir,
                  "custom_ui" => true
                }
              }
            }
          },
          products_root: empty_products_root
        )

      assert %{"app" => "mcp_custom_demo", "custom_ui" => true} = JSON.decode!(custom_new_text)
      assert File.regular?(Path.join(custom_mcp_dir, "clients/desktop/index.tsx"))

      {:reply, %{"result" => %{"isError" => true}}} =
        MCP.handle_message(
          %{
            "jsonrpc" => "2.0",
            "id" => 102,
            "method" => "tools/call",
            "params" => %{
              "name" => "helyx_run",
              "arguments" => %{
                "action" => "new",
                "params" => %{"name" => "mcp_bad_custom", "custom_ui" => "yes"}
              }
            }
          },
          products_root: empty_products_root
        )

      assert %{"id" => 7, "error" => %{"code" => -32_602}} = Enum.at(replies, 8)
      assert %{"id" => 8, "error" => %{"code" => -32_602}} = Enum.at(replies, 9)
      assert %{"id" => 9, "error" => %{"code" => -32_602}} = Enum.at(replies, 10)
      assert %{"id" => 10, "result" => %{"isError" => true}} = Enum.at(replies, 11)
      assert %{"id" => 11, "result" => %{"isError" => true}} = Enum.at(replies, 12)
      assert %{"id" => 15, "result" => %{"isError" => true}} = Enum.at(replies, 13)
      assert %{"id" => 16, "result" => %{"isError" => true}} = Enum.at(replies, 14)
      assert %{"id" => 17, "result" => %{"isError" => true}} = Enum.at(replies, 15)

      assert %{
               "id" => 18,
               "result" => %{"isError" => false, "content" => [%{"text" => scoped_rel_text}]}
             } = Enum.at(replies, 16)

      assert %{"scope" => "ui"} = JSON.decode!(scoped_rel_text)
      assert %{"id" => 19, "result" => %{"isError" => true}} = Enum.at(replies, 17)
      assert %{"error" => %{"code" => -32_700}} = Enum.at(replies, 18)
    end
  end

  describe "end-to-end escript" do
    @describetag :integration

    @tag timeout: 600_000
    test "delegates stdin/signals, scaffolds all plugins, checks UI, and boots a relocated release",
         %{tmp_dir: dir} do
      repo_root = Path.expand("../..", __DIR__)
      cli_dir = Path.expand("..", __DIR__)
      escript_path = Path.join(cli_dir, "helyx")

      assert {_, 0} =
               System.cmd("mix", ["escript.build"],
                 cd: cli_dir,
                 env: [{"MIX_ENV", "prod"}],
                 stderr_to_stdout: true
               )

      assert File.regular?(escript_path)

      {ver_out, 0} = System.cmd(escript_path, ["--version"], stderr_to_stdout: true)
      assert ver_out =~ "helyx_cli #{Catalog.generator_version()}"

      # Leaked Burrito env vars must not hijack an escript, and a legacy launcher
      # sitting AFTER the escript on PATH must not trigger a false warning.
      late_legacy_dir = Path.join(dir, "late_legacy")
      File.mkdir_p!(late_legacy_dir)
      File.write!(Path.join(late_legacy_dir, "helyx"), "#!/bin/sh\nexec helyx-code-cli \"$@\"\n")

      {escript_clean_out, 0} =
        System.cmd(escript_path, ["--version"],
          env: [
            {"__BURRITO", "1"},
            {"__BURRITO_BIN_PATH", Path.join(dir, "other_bin/helyx")},
            {"RELEASE_ROOT", Path.join(dir, "other_root")},
            {"PATH", "#{cli_dir}:#{late_legacy_dir}:#{System.get_env("PATH")}"}
          ],
          stderr_to_stdout: true
        )

      assert String.trim(escript_clean_out) == "helyx_cli #{Catalog.generator_version()}"

      # 1. Verify real subprocess delegation preserves piped stdin/EOF, slow SIGTERM exit status, and SIGINT cleanup.
      stub_code = Path.join(dir, "helyx-code-cli")

      File.write!(stub_code, """
      #!/bin/sh
      if [ "$1" = "-p" ]; then
        data=$(cat)
        printf 'stdin=%s arg=%s\\n' "$data" "$2"
        exit 0
      fi
      trap 'sleep 1.2; echo got_term > "$OUT/sig"; exit 13' TERM
      trap 'echo got_int > "$OUT/sig"; exit 130' INT
      echo "$$" > "$OUT/pid"
      while :; do sleep 0.05; done
      """)

      File.chmod!(stub_code, 0o755)

      {pipe_out, 0} =
        System.cmd(
          "sh",
          ["-c", ~s(printf 'hello-stdin' | "$0" -p prompt1), escript_path],
          env: [{"HELYX_CODE_CLI", stub_code}],
          stderr_to_stdout: false
        )

      assert pipe_out == "stdin=hello-stdin arg=prompt1\n"

      # Slow SIGTERM: escript must wait for child shutdown and return 13 (not 0).
      sig_dir = Path.join(dir, "sig_term_test")
      File.mkdir_p!(sig_dir)

      port =
        Port.open({:spawn_executable, escript_path}, [
          :exit_status,
          args: ["serve"],
          env: [
            {~c"HELYX_CODE_CLI", String.to_charlist(stub_code)},
            {~c"OUT", String.to_charlist(sig_dir)}
          ]
        ])

      {:os_pid, escript_pid} = Port.info(port, :os_pid)
      wait_for_file(Path.join(sig_dir, "pid"), 5_000)
      child_pid = sig_dir |> Path.join("pid") |> File.read!() |> String.trim()

      assert {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(escript_pid)])
      assert_receive {^port, {:exit_status, 13}}, 10_000
      assert File.read!(Path.join(sig_dir, "sig")) == "got_term\n"
      assert {_, code} = System.cmd("kill", ["-0", child_pid], stderr_to_stdout: true)
      assert code != 0

      # SIGINT: killing the escript must stop the child (zero orphan).
      int_dir = Path.join(dir, "sig_int_test")
      File.mkdir_p!(int_dir)

      int_port =
        Port.open({:spawn_executable, escript_path}, [
          :exit_status,
          args: ["serve"],
          env: [
            {~c"HELYX_CODE_CLI", String.to_charlist(stub_code)},
            {~c"OUT", String.to_charlist(int_dir)}
          ]
        ])

      {:os_pid, int_escript_pid} = Port.info(int_port, :os_pid)
      wait_for_file(Path.join(int_dir, "pid"), 5_000)
      int_child_pid = int_dir |> Path.join("pid") |> File.read!() |> String.trim()

      assert {_, 0} = System.cmd("kill", ["-INT", Integer.to_string(int_escript_pid)])
      assert_receive {^int_port, {:exit_status, _}}, 5_000
      wait_for_pid_exit(int_child_pid, 5_000)

      # 2. Generate a product enabling ALL catalog plugins to prove every plugin loads into Core.
      product_dir = Path.join(dir, "fieldnotes")
      all_plugins = Enum.join(Catalog.supported_plugins(), ",")

      {gen_out, 0} =
        System.cmd(
          escript_path,
          [
            "new",
            "fieldnotes",
            "--dir",
            product_dir,
            "--platforms",
            "server,desktop,mobile",
            "--plugins",
            all_plugins,
            "--helyx-path",
            repo_root,
            "--no-interactive"
          ],
          stderr_to_stdout: true
        )

      assert gen_out =~ "Fieldnotes is ready"

      deps_src = Path.join([repo_root, "plugins", "bundled", "deps"])
      if File.dir?(deps_src), do: File.cp_r!(deps_src, Path.join(product_dir, "deps"))

      {deps_out, deps_status} =
        System.cmd("mix", ["deps.get"], cd: product_dir, stderr_to_stdout: true)

      assert deps_status == 0, deps_out

      {fmt_out, fmt_status} =
        System.cmd("mix", ["format", "--check-formatted"],
          cd: product_dir,
          stderr_to_stdout: true
        )

      assert fmt_status == 0, fmt_out

      {test_out, test_status} =
        System.cmd("mix", ["test"],
          cd: product_dir,
          env: [{"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )

      assert test_status == 0, test_out
      assert test_out =~ "4 passed"

      # 3. Verify opt-in `--custom-ui` Desktop (esbuild runtime bundle) & Mobile UI templates compile cleanly.
      custom_product_dir = Path.join(dir, "fieldnotes_custom")

      {_, 0} =
        System.cmd(
          escript_path,
          [
            "new",
            "fieldnotes_custom",
            "--dir",
            custom_product_dir,
            "--platforms",
            "server,desktop,mobile",
            "--custom-ui",
            "--helyx-path",
            repo_root,
            "--no-interactive"
          ],
          stderr_to_stdout: true
        )

      desktop_dir = Path.join([repo_root, "clients", "desktop"])
      esbuild_bin = Path.join([desktop_dir, "node_modules", ".bin", "esbuild"])

      if File.regular?(esbuild_bin) do
        out_bundle = Path.join(dir, "desktop_bundle.js")

        {eb_out, eb_status} =
          System.cmd(
            esbuild_bin,
            [
              Path.join(custom_product_dir, "clients/desktop/index.tsx"),
              "--bundle",
              "--format=cjs",
              "--jsx=automatic",
              "--target=safari16",
              "--tsconfig-raw={}",
              "--external:react",
              "--external:react/jsx-runtime",
              "--external:react-dom",
              "--external:@helyx/desktop-shell/*",
              "--outfile=" <> out_bundle
            ],
            stderr_to_stdout: true
          )

        assert eb_status == 0, eb_out
        assert File.read!(out_bundle) =~ ~s|require("react")|
      end

      mobile_dir = Path.join([repo_root, "clients", "mobile"])

      if File.dir?(Path.join(mobile_dir, "node_modules")) do
        tsconfig_tmp = Path.join(dir, "mobile-check.tsconfig.json")

        File.write!(
          tsconfig_tmp,
          JSON.encode!(%{
            extends: Path.join(mobile_dir, "tsconfig.json"),
            compilerOptions: %{
              typeRoots: [Path.join(mobile_dir, "node_modules/@types")],
              paths: %{
                "@helyx/mobile-shell/*" => [Path.join(mobile_dir, "src/*")],
                "react" => [Path.join(mobile_dir, "node_modules/@types/react")],
                "react/*" => [Path.join(mobile_dir, "node_modules/@types/react/*")],
                "react-native" => [
                  Path.join(mobile_dir, "node_modules/react-native/types_generated/index.d.ts")
                ],
                "react-native-svg" => [Path.join(mobile_dir, "node_modules/react-native-svg")]
              }
            },
            include: [
              Path.join(custom_product_dir, "clients/mobile/**/*.ts"),
              Path.join(custom_product_dir, "clients/mobile/**/*.tsx")
            ]
          })
        )

        {tsc_out, tsc_status} =
          System.cmd("npx", ["tsc", "--noEmit", "-p", tsconfig_tmp],
            cd: mobile_dir,
            stderr_to_stdout: true
          )

        assert tsc_status == 0, tsc_out
      end

      # 4. Build a prod release, relocate it to a clean directory, and DELETE the original build tree.
      {rel_out, rel_status} =
        System.cmd("mix", ["release", "--overwrite"],
          cd: product_dir,
          env: [{"MIX_ENV", "prod"}],
          stderr_to_stdout: true
        )

      assert rel_status == 0, rel_out

      relocated = Path.join(dir, "relocated_release")
      File.cp_r!(Path.join(product_dir, "_build/prod/rel/fieldnotes"), relocated)
      File.rm_rf!(product_dir)
      refute File.exists?(product_dir)

      # 5. Boot the relocated release confined to an isolated data_dir and verify manifest, versions, and clean stop.
      data_dir = Path.join(dir, "prod_data")
      bin = Path.join(relocated, "bin/fieldnotes")

      eval_script = """
      {:ok, _apps} = Application.ensure_all_started(:fieldnotes)
      {:ok, manifest} = Fieldnotes.manifest()
      {:ok, guide_text} = Helyx.Tool.Product.read_guide("extend")
      versions = Fieldnotes.runtime_versions()
      port = Fieldnotes.Server.port()
      db_exists = File.regular?(Path.join(#{inspect(data_dir)}, "helyx.db"))
      srv_exists = File.regular?(Path.join(#{inspect(data_dir)}, "server.json"))
      psup_status = Helyx.ProductSupervisor.status(Fieldnotes.ProductSupervisor)
      IO.puts(JSON.encode!(%{
        app: manifest["app"],
        guide_ok: String.contains?(guide_text, "Helyx.Tool"),
        can_reload: psup_status.can_reload,
        helyx: versions.helyx,
        helyx_plugins: versions.helyx_plugins,
        port: port,
        db_exists: db_exists,
        srv_exists: srv_exists,
        mode: Atom.to_string(psup_status.mode),
        running: psup_status.running
      }))
      stop_flag = Path.join(#{inspect(data_dir)}, "stop.flag")
      wait_stop = fn f ->
        if File.exists?(stop_flag), do: :ok, else: (Process.sleep(50); f.(f))
      end
      wait_stop.(wait_stop)
      :ok = Application.stop(:fieldnotes)
      still_running = Fieldnotes.Server.running?(#{inspect(data_dir)})
      IO.puts(JSON.encode!(%{still_running: still_running}))
      """

      rel_port =
        Port.open({:spawn_executable, bin}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["eval", eval_script],
          cd: dir,
          env: [
            {~c"HELYX_DATA_DIR", String.to_charlist(data_dir)},
            {~c"HELYX_MODEL", ~c"fake/echo"}
          ]
        ])

      wait_for_file(Path.join(data_dir, "server.json"), 15_000)

      # Exercise the real compiled `helyx` escript (`status`, `mcp`, `safe-mode`) against the live release.
      {cli_st_out, 0} =
        System.cmd(escript_path, ["status", "--data-dir", data_dir, "--json"],
          stderr_to_stdout: false
        )

      cli_st = JSON.decode!(String.trim(cli_st_out))
      assert cli_st["app"] == "fieldnotes"
      assert cli_st["mode"] == "full"
      assert cli_st["can_reload"] == false

      mcp_in =
        Enum.join(
          [
            JSON.encode!(%{
              "jsonrpc" => "2.0",
              "id" => 1,
              "method" => "initialize",
              "params" => %{"protocolVersion" => "2025-06-18"}
            }),
            JSON.encode!(%{"jsonrpc" => "2.0", "id" => "ping-—é日", "method" => "ping"}),
            JSON.encode!(%{
              "jsonrpc" => "2.0",
              "id" => 2,
              "method" => "tools/call",
              "params" => %{
                "name" => "helyx_run",
                "arguments" => %{
                  "action" => "guide",
                  "params" => %{"topic" => "reload_and_safety"}
                }
              }
            }),
            JSON.encode!(%{
              "jsonrpc" => "2.0",
              "id" => 3,
              "method" => "tools/call",
              "params" => %{
                "name" => "helyx_run",
                "arguments" => %{"action" => "safe_mode", "params" => %{"mode" => "enter"}}
              }
            })
          ],
          "\n"
        ) <> "\n"

      # Run under BOTH LC_ALL=C and LC_ALL=C.UTF-8 to ensure non-ASCII UTF-8
      # survives in both requests (id: "ping-—é日") and responses (em dash "—").
      for locale <- ["C", "C.UTF-8"] do
        {help_out, 0} =
          System.cmd(escript_path, ["--help"],
            env: [{"LC_ALL", locale}, {"LANG", locale}],
            stderr_to_stdout: false
          )

        assert help_out =~ "— create and manage Helyx products"

        {mcp_out, 0} =
          System.cmd(
            "sh",
            ["-c", ~s(printf '%s' "$MCP_IN" | "$0" mcp --data-dir "$1"), escript_path, data_dir],
            env: [{"MCP_IN", mcp_in}, {"LC_ALL", locale}, {"LANG", locale}],
            stderr_to_stdout: false
          )

        mcp_replies = mcp_out |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
        assert length(mcp_replies) == 4
        assert %{"id" => "ping-—é日", "result" => %{}} = Enum.at(mcp_replies, 1)

        assert %{
                 "id" => 2,
                 "result" => %{"isError" => false, "content" => [%{"text" => guide_body}]}
               } = Enum.at(mcp_replies, 2)

        assert guide_body =~ "—"
        assert guide_body =~ "safe"
        assert %{"id" => 3, "result" => %{"isError" => false}} = Enum.at(mcp_replies, 3)
      end

      {safe_st_out, 0} =
        System.cmd(escript_path, ["status", "--data-dir", data_dir, "--json"],
          stderr_to_stdout: false
        )

      assert %{"mode" => "safe"} = JSON.decode!(String.trim(safe_st_out))

      {_, 0} =
        System.cmd(escript_path, ["safe-mode", "exit", "--data-dir", data_dir],
          stderr_to_stdout: true
        )

      {full_st_out, 0} =
        System.cmd(escript_path, ["status", "--data-dir", data_dir, "--json"],
          stderr_to_stdout: false
        )

      assert %{"mode" => "full"} = JSON.decode!(String.trim(full_st_out))

      # Signal clean stop and collect release output.
      File.write!(Path.join(data_dir, "stop.flag"), "stop")
      {eval_out, eval_status} = collect_port(rel_port, "", 15_000)

      assert eval_status == 0, eval_out
      # The original deleted build tree must NEVER be recreated.
      refute File.exists?(product_dir)

      json_lines =
        eval_out
        |> String.split("\n", trim: true)
        |> Enum.filter(&String.starts_with?(&1, "{"))
        |> Enum.map(&JSON.decode!/1)

      assert [decoded, %{"still_running" => false}] = json_lines
      assert decoded["app"] == "fieldnotes"
      assert decoded["guide_ok"] == true
      assert decoded["can_reload"] == false
      assert decoded["helyx"] != "unknown"
      assert decoded["helyx_plugins"] != "unknown"
      assert decoded["port"] > 0
      assert decoded["db_exists"] == true
      assert decoded["srv_exists"] == true
      assert decoded["mode"] == "full"
      assert decoded["running"] == true
      refute File.exists?(Path.join(data_dir, "server.json"))
    end
  end

  defp collect_port(port, acc, timeout_ms) do
    receive do
      {^port, {:data, chunk}} ->
        collect_port(port, acc <> chunk, timeout_ms)

      {^port, {:exit_status, status}} ->
        {acc, status}
    after
      timeout_ms ->
        Port.close(port)
        flunk("timed out waiting for relocated release to stop; output:\n#{acc}")
    end
  end

  defp wait_for_pid_exit(pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_pid_exit(pid, deadline)
  end

  defp do_wait_for_pid_exit(pid, deadline) do
    case System.cmd("kill", ["-0", pid], stderr_to_stdout: true) do
      {_, 0} ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("child process #{pid} remained alive after SIGINT")
        else
          Process.sleep(50)
          do_wait_for_pid_exit(pid, deadline)
        end

      _ ->
        :ok
    end
  end

  describe "DesktopRuntime and helyx dev" do
    test "resolves platform triples, verifies SHA-256 and tar safety, falls back to desktop-v tag, and caches binary",
         %{tmp_dir: dir} do
      assert {:ok, %{triple: "aarch64-apple-darwin", kind: :macos}} =
               DesktopRuntime.target_triple(os_type: {:unix, :darwin}, arch: "aarch64")

      assert {:ok, %{triple: "x86_64-apple-darwin", kind: :macos}} =
               DesktopRuntime.target_triple(os_type: {:unix, :darwin}, arch: "x86_64")

      assert {:ok, %{triple: "x86_64-unknown-linux-gnu", kind: :linux}} =
               DesktopRuntime.target_triple(os_type: {:unix, :linux}, arch: "x86_64")

      assert {:error, unsupported} =
               DesktopRuntime.target_triple(os_type: {:unix, :linux}, arch: "aarch64")

      assert unsupported =~ "--no-desktop"

      # Tar traversal, absolute path entries, newline/dot tags, and curl HTTP code parsing.
      assert :ok =
               DesktopRuntime.validate_tar_entries(
                 ["helyx-desktop-v0.1.0-x86_64-unknown-linux-gnu/helyx-desktop"],
                 "helyx-desktop-v0.1.0-x86_64-unknown-linux-gnu"
               )

      assert {:error, _} =
               DesktopRuntime.validate_tar_entries(
                 ["../evil"],
                 "helyx-desktop-v0.1.0-x86_64-unknown-linux-gnu"
               )

      assert {:error, _} =
               DesktopRuntime.validate_tar_entries(
                 ["/etc/passwd"],
                 "helyx-desktop-v0.1.0-x86_64-unknown-linux-gnu"
               )

      for bad_tag <- ["v0.1.0\n", ".", "..", "a/b"] do
        assert {:error, _} =
                 DesktopRuntime.ensure_installed(
                   os_type: {:unix, :linux},
                   arch: "x86_64",
                   desktop_tag: bad_tag,
                   get_env: fn _ -> nil end
                 )
      end

      assert "000" ==
               DesktopRuntime.parse_curl_http_code(
                 "curl: (28) Operation timed out after 4042 milliseconds\n__HELYX_HTTP__:000\n"
               )

      assert "404" == DesktopRuntime.parse_curl_http_code("\n__HELYX_HTTP__:404\n")

      # Burrito `clean_cmd_env_opts` produces valid binary/nil env accepted by `System.cmd/3`.
      burrito_env =
        CodeBridge.clean_cmd_env_opts([],
          mix_loaded?: false,
          code_root: "/tmp/burrito_root",
          get_env: fn
            "__BURRITO" -> "1"
            "RELEASE_ROOT" -> "/tmp/burrito_root"
            "PATH" -> "/tmp/burrito_root/bin:/usr/bin:/bin"
            _ -> nil
          end
        )

      assert {"", 0} = System.cmd("true", [], burrito_env)

      # Stale stage sweep deletes dead-PID stages (both embedded-PID and legacy `.owner_pid`)
      # and preserves live-PID stages with zero race window.
      sweep_dir = Path.join(dir, "sweep_cache")
      dead_stage = Path.join(sweep_dir, ".stage-99999999-deadbeef")
      live_stage = Path.join(sweep_dir, ".stage-#{System.pid()}-cafebabe")
      legacy_dead = Path.join(sweep_dir, ".stage-legacydead")
      File.mkdir_p!(dead_stage)
      File.mkdir_p!(live_stage)
      File.mkdir_p!(legacy_dead)
      File.write!(Path.join(legacy_dead, ".owner_pid"), "99999999")
      DesktopRuntime.sweep_stale_stages(sweep_dir)
      refute File.exists?(dead_stage)
      refute File.exists?(legacy_dead)
      assert File.exists?(live_stage)

      # Cached `<tag>` directory that is itself a symlink to an external directory is rejected.
      ext_dir = Path.join(dir, "ext_desktop_dir")
      File.mkdir_p!(ext_dir)
      ext_bin = Path.join(ext_dir, "helyx-desktop")
      File.write!(ext_bin, "#!/bin/sh\nexit 0\n")
      File.chmod!(ext_bin, 0o755)
      symlink_cache = Path.join(dir, "symlink_tag_cache")
      File.mkdir_p!(symlink_cache)
      File.ln_s!(ext_dir, Path.join(symlink_cache, "v9.9.9-linkroot"))

      assert {:error, _} =
               DesktopRuntime.ensure_installed(
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 desktop_tag: "v9.9.9-linkroot",
                 cache_dir: symlink_cache,
                 download: fn _url, _dest -> {:error, :not_found, "404"} end,
                 write: fn _ -> :ok end,
                 get_env: fn _ -> nil end
               )

      # Archive whose executable is a symlink to an external binary is rejected even with valid SHA.
      sym_tag = "v9.9.9-sym"
      sym_root = "helyx-desktop-#{sym_tag}-x86_64-unknown-linux-gnu"
      sym_src = Path.join(dir, sym_root)
      File.mkdir_p!(sym_src)
      File.ln_s!("/bin/sh", Path.join(sym_src, "helyx-desktop"))
      sym_tar = Path.join(dir, "#{sym_root}.tar.gz")
      {_, 0} = System.cmd("tar", ["-czf", sym_tar, "-C", dir, sym_root])
      {:ok, sym_sha} = DesktopRuntime.sha256_file(sym_tar)

      sym_dl = fn url, dest ->
        if String.ends_with?(url, "DESKTOP-SHA256SUMS.txt") do
          File.write!(dest, "#{sym_sha}  #{sym_root}.tar.gz\n")
        else
          File.cp!(sym_tar, dest)
        end

        :ok
      end

      assert {:error, sym_err} =
               DesktopRuntime.ensure_installed(
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 desktop_tag: sym_tag,
                 cache_dir: Path.join(dir, "sym_cache"),
                 download: sym_dl,
                 write: fn _ -> :ok end,
                 get_env: fn _ -> nil end
               )

      assert sym_err =~ "missing safe executable"

      # Build a real release tarball; verify download, desktop-v fallback on 404,
      # SHA-256 mismatch rejection, and cache hit.
      ver = Catalog.generator_version()
      tag = "desktop-v#{ver}"
      triple = "x86_64-unknown-linux-gnu"
      root_name = "helyx-desktop-#{tag}-#{triple}"
      stage_src = Path.join(dir, root_name)
      File.mkdir_p!(stage_src)
      fake_bin = Path.join(stage_src, "helyx-desktop")
      File.write!(fake_bin, "#!/bin/sh\nexit 0\n")
      File.chmod!(fake_bin, 0o755)

      archive_file = Path.join(dir, "#{root_name}.tar.gz")
      {_, 0} = System.cmd("tar", ["-czf", archive_file, "-C", dir, root_name])
      {:ok, good_sha} = DesktopRuntime.sha256_file(archive_file)
      good_sums = "#{good_sha}  #{root_name}.tar.gz\n"
      bad_sums = "#{String.duplicate("0", 64)}  #{root_name}.tar.gz\n"

      cache_dir = Path.join(dir, "desktop_cache")
      {:ok, dl_counter} = Agent.start_link(fn -> 0 end)
      on_exit(fn -> if Process.alive?(dl_counter), do: Agent.stop(dl_counter) end)

      # Corrupted SHA-256 must be rejected before extraction.
      bad_dl = fn url, dest ->
        cond do
          String.ends_with?(url, "/#{tag}/DESKTOP-SHA256SUMS.txt") ->
            File.write!(dest, bad_sums)
            :ok

          String.ends_with?(url, "/#{tag}/#{root_name}.tar.gz") ->
            File.cp!(archive_file, dest)
            :ok

          true ->
            {:error, :not_found, "404"}
        end
      end

      assert {:error, sha_err} =
               DesktopRuntime.ensure_installed(
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 cache_dir: cache_dir,
                 download: bad_dl,
                 write: fn _ -> :ok end,
                 get_env: fn _ -> nil end
               )

      assert sha_err =~ "SHA-256 mismatch"
      refute File.exists?(Path.join(cache_dir, tag))

      # Valid download: v<ver> returns 404, falls back to desktop-v<ver>, installs atomically, and caches.
      good_dl = fn url, dest ->
        Agent.update(dl_counter, &(&1 + 1))

        cond do
          String.ends_with?(url, "/#{tag}/DESKTOP-SHA256SUMS.txt") ->
            File.write!(dest, good_sums)
            :ok

          String.ends_with?(url, "/#{tag}/#{root_name}.tar.gz") ->
            File.cp!(archive_file, dest)
            :ok

          true ->
            {:error, :not_found, "404"}
        end
      end

      assert {:ok, %{executable: installed_bin, kind: :linux, tag: ^tag}} =
               DesktopRuntime.ensure_installed(
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 cache_dir: cache_dir,
                 download: good_dl,
                 write: fn _ -> :ok end,
                 get_env: fn _ -> nil end
               )

      assert File.regular?(installed_bin)
      calls_after_first = Agent.get(dl_counter, & &1)
      assert calls_after_first >= 2

      # Second call hits cache with zero downloads.
      assert {:ok, %{executable: ^installed_bin, tag: ^tag}} =
               DesktopRuntime.ensure_installed(
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 cache_dir: cache_dir,
                 download: good_dl,
                 write: fn _ -> :ok end,
                 get_env: fn _ -> nil end
               )

      assert Agent.get(dl_counter, & &1) == calls_after_first

      # Explicit --desktop-app override resolves without downloading.
      assert {:ok, %{executable: ^fake_bin, tag: :custom}} =
               DesktopRuntime.ensure_installed(desktop_app: fake_bin, get_env: fn _ -> nil end)
    end

    test "helyx dev checks toolchain hints, classifies file changes, and triggers scoped reloads in watcher",
         %{tmp_dir: dir} do
      assert {:error, mise_hint} =
               Dev.check_mix_toolchain(
                 find_executable: fn
                   "mix" -> nil
                   "mise" -> "/usr/local/bin/mise"
                 end
               )

      assert mise_hint =~ "mise install"

      assert {:error, install_hint} =
               Dev.check_mix_toolchain(find_executable: fn _ -> nil end)

      assert install_hint =~ "brew install elixir"

      # Outside a Helyx product directory -> crisp error exit 1.
      empty_dir = Path.join(dir, "not_a_product")
      File.mkdir_p!(empty_dir)
      {_out, err, code} = run_cli(["dev", "--dir", empty_dir, "--no-desktop"], [])
      assert code == 1
      assert err =~ "no Helyx product found"

      # Pure change classification across UI, server, both, and deps.
      s0 = %{
        "lib/app.ex" => {100, 10},
        "clients/desktop/index.tsx" => {100, 20},
        "mix.exs" => {100, 30}
      }

      assert :none == Dev.classify_changes(s0, s0)
      assert :ui == Dev.classify_changes(s0, Map.put(s0, "clients/desktop/index.tsx", {101, 22}))
      assert :server == Dev.classify_changes(s0, Map.put(s0, "lib/app.ex", {101, 15}))

      assert :all ==
               Dev.classify_changes(
                 s0,
                 s0
                 |> Map.put("lib/app.ex", {101, 15})
                 |> Map.put("clients/desktop/index.tsx", {101, 22})
               )

      assert :deps_changed == Dev.classify_changes(s0, Map.put(s0, "mix.exs", {101, 31}))

      # UTF-8 multi-byte characters split across port chunks reconstruct cleanly.
      <<part1::binary-size(2), part2::binary>> = "✓ ok\nnext"
      assert {[], ^part1} = Dev.consume_lines("", part1)
      assert {["✓ ok"], "next"} = Dev.consume_lines(part1, part2)

      # Long 5,000-char intent with interpolation syntax encodes safely in Elixir and TSX (no inspect truncation).
      long_dir = Path.join(dir, "long_intent_app")
      long_intent = String.duplicate("a", 5_000) <> ~S|#{System.halt(1)}|

      assert {:ok, _} =
               Scaffold.generate("long_intent_app",
                 dir: long_dir,
                 platforms: "server,desktop",
                 custom_ui: true,
                 intent: long_intent
               )

      long_ex = File.read!(Path.join(long_dir, "lib/long_intent_app/screens/home.ex"))

      [subtitle_line] =
        Enum.filter(
          String.split(long_ex, "\n"),
          &String.starts_with?(String.trim(&1), "@subtitle ")
        )

      assert subtitle_line =~ String.duplicate("a", 5_000)
      assert subtitle_line =~ ~S|\#{System.halt(1)}|
      refute subtitle_line =~ " <> "

      long_tsx = File.read!(Path.join(long_dir, "clients/desktop/index.tsx"))
      assert long_tsx =~ long_intent
      refute long_tsx =~ " <> "

      # Same-second equal-size edits are detected on text sources; binary assets use {mtime, size}
      # without hashing; directory symlinks do not loop.
      proj_dir = Path.join(dir, "watch_app")

      assert {:ok, _} =
               Scaffold.generate("watch_app",
                 dir: proj_dir,
                 platforms: "server,desktop",
                 custom_ui: true
               )

      File.ln_s!(proj_dir, Path.join(proj_dir, "clients/desktop/loop_link"))
      snap_a = Dev.snapshot_files(proj_dir)
      refute Enum.any?(Map.keys(snap_a), &String.contains?(&1, "loop_link"))
      eq_file = Path.join(proj_dir, "clients/desktop/eq.ts")
      File.write!(eq_file, "export const x = 1;\n")
      snap_eq1 = Dev.snapshot_files(proj_dir)
      File.write!(eq_file, "export const x = 2;\n")
      snap_eq2 = Dev.snapshot_files(proj_dir)
      assert :ui == Dev.classify_changes(snap_eq1, snap_eq2)

      png_file = Path.join(proj_dir, "clients/desktop/logo.png")
      File.write!(png_file, <<137, 80, 78, 71, 1, 2, 3, 4>>)
      snap_png = Dev.snapshot_files(proj_dir)
      assert {mtime, 8} = snap_png["clients/desktop/logo.png"]
      assert is_integer(mtime)

      # POSIX process-group wrapper starts child in its own group without `set -m` tty warnings
      # and terminates grandchild processes on SIGTERM even under dash with no TTY.
      sh = System.find_executable("sh") || "/bin/sh"
      gc_pid_file = Path.join(dir, "grandchild.pid")

      gc_port =
        Port.open(
          {:spawn_executable, sh},
          [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: [
              "-c",
              CodeBridge.child_wrapper(),
              "helyx-wrapper-test",
              System.pid(),
              sh,
              "-c",
              "sleep 30 & echo $! > \"$1\"; sleep 30 & wait",
              "gc-child",
              gc_pid_file
            ]
          ]
        )

      wait_for_file(gc_pid_file, 2_000)
      gc_pid = gc_pid_file |> File.read!() |> String.trim()
      {:os_pid, wrapper_os_pid} = Port.info(gc_port, :os_pid)
      {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(wrapper_os_pid)])
      {wrapper_out, _status} = collect_port(gc_port, "", 5_000)
      refute wrapper_out =~ "can't access tty"
      wait_for_pid_exit(gc_pid, 3_000)

      # Ready dependencies (`mix deps.loadpaths --no-compile` exits 0) skip `mix deps.get`.
      fake_bin_dir = Path.join(dir, "fake_mix_bin")
      File.mkdir_p!(fake_bin_dir)
      mix_log = Path.join(dir, "fake_mix.log")
      fake_mix = Path.join(fake_bin_dir, "mix")

      File.write!(
        fake_mix,
        """
        #!/bin/sh
        echo "$@" >> "#{mix_log}"
        case "$1" in
          --version) echo "Mix 1.20.5 (compiled with Erlang/OTP 28)"; exit 0 ;;
          local.hex|local.rebar) exit 0 ;;
          deps.loadpaths) exit 0 ;;
          *) exit 9 ;;
        esac
        """
      )

      File.chmod!(fake_mix, 0o755)
      deps_data_dir = Path.join(dir, "deps_check_data")
      File.mkdir_p!(deps_data_dir)

      assert 1 ==
               Dev.run(["--dir", proj_dir, "--data-dir", deps_data_dir, "--no-desktop"],
                 find_executable: fn
                   "mix" -> fake_mix
                   _ -> nil
                 end,
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      mix_calls = mix_log |> File.read!() |> String.split("\n", trim: true)
      assert "deps.loadpaths --no-compile" in mix_calls
      refute Enum.any?(mix_calls, &String.starts_with?(&1, "deps.get"))

      data_dir = Path.join(dir, "watch_data")
      File.mkdir_p!(data_dir)

      File.write!(
        Path.join(data_dir, "server.json"),
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_999, "token" => "watch-tok"})
      )

      # Refuses attaching when an existing server belongs to another checkout OR cannot reload.
      mismatch_post = fn _url, _headers, _body, _timeout ->
        {:ok, 200,
         JSON.encode!(%{
           "ok" => true,
           "result" => %{
             "app" => "watch_app",
             "source_dir" => "/tmp/some_other_checkout",
             "can_reload" => true,
             "mode" => "full",
             "running" => true
           }
         })}
      end

      assert 1 ==
               Dev.run(["--dir", proj_dir, "--data-dir", data_dir, "--no-desktop"],
                 http_post: mismatch_post,
                 write: fn _ -> :ok end,
                 write_err: fn msg -> send(self(), {:mismatch_err, msg}) end
               )

      assert_receive {:mismatch_err, mismatch_msg}
      assert mismatch_msg =~ "another checkout"

      release_post = fn _url, _headers, _body, _timeout ->
        {:ok, 200,
         JSON.encode!(%{
           "ok" => true,
           "result" => %{
             "app" => "watch_app",
             "source_dir" => nil,
             "can_reload" => false,
             "mode" => "full",
             "running" => true
           }
         })}
      end

      assert 1 ==
               Dev.run(["--dir", proj_dir, "--data-dir", data_dir, "--no-desktop"],
                 http_post: release_post,
                 write: fn _ -> :ok end,
                 write_err: fn msg -> send(self(), {:release_err, msg}) end
               )

      assert_receive {:release_err, release_msg}
      assert release_msg =~ "live reload"

      # Attaches cleanly when the same checkout is accessed through a symlinked parent dir,
      # survives a transient status timeout, and triggers scoped reloads on file edits.
      parent_link = Path.join(dir, "symlink_parent")
      File.ln_s!(dir, parent_link)
      linked_proj_dir = Path.join(parent_link, "watch_app")

      test_pid = self()
      {:ok, status_calls} = Agent.start_link(fn -> 0 end)
      on_exit(fn -> if Process.alive?(status_calls), do: Agent.stop(status_calls) end)

      http_post = fn _url, _headers, body, _timeout ->
        req = JSON.decode!(body)

        case req do
          %{"action" => "status"} ->
            n = Agent.get_and_update(status_calls, &{&1 + 1, &1 + 1})

            if n == 2 do
              # Simulate one transient timeout during a liveness probe.
              {:error, :timeout}
            else
              {:ok, 200,
               JSON.encode!(%{
                 "ok" => true,
                 "result" => %{
                   "app" => "watch_app",
                   "source_dir" => proj_dir,
                   "can_reload" => true,
                   "mode" => "full",
                   "running" => true
                 }
               })}
            end

          %{"action" => "reload_scoped", "scope" => scope} ->
            send(test_pid, {:watched_reload, scope})

            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{"loaded" => [], "unloaded" => [], "ui" => %{"sha" => "12345678abcd"}}
             })}
        end
      end

      dev_task =
        Task.async(fn ->
          Dev.run(["--dir", linked_proj_dir, "--data-dir", data_dir, "--no-desktop"],
            http_post: http_post,
            poll_ms: 25,
            debounce_ms: 20,
            write: fn _ -> :ok end,
            write_err: fn _ -> :ok end
          )
        end)

      # Wait past the 10th poll (transient status timeout) so we verify the watcher stays alive.
      Process.sleep(320)
      assert Agent.get(status_calls, & &1) >= 2
      assert Process.alive?(dev_task.pid)

      ui_file = Path.join(proj_dir, "clients/desktop/index.tsx")
      File.write!(ui_file, File.read!(ui_file) <> "\n// edited ui\n")
      assert_receive {:watched_reload, "ui"}, 2_000

      ex_file = Path.join(proj_dir, "lib/watch_app.ex")
      File.write!(ex_file, File.read!(ex_file) <> "\n# edited server\n")
      assert_receive {:watched_reload, "server"}, 2_000

      send(dev_task.pid, {:dev_signal, :sigterm})
      assert 0 == Task.await(dev_task, 2_000)

      # Server replacement between polls: when server.json changes to a server from another
      # checkout, an edit must re-verify and exit 1 WITHOUT sending `reload_scoped` to it.
      swap_data_dir = Path.join(dir, "swap_data")
      File.mkdir_p!(swap_data_dir)
      swap_srv_file = Path.join(swap_data_dir, "server.json")

      File.write!(
        swap_srv_file,
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_998, "token" => "tok-a"})
      )

      {:ok, swapped?} = Agent.start_link(fn -> false end)
      on_exit(fn -> if Process.alive?(swapped?), do: Agent.stop(swapped?) end)

      swap_post = fn _url, _headers, body, _timeout ->
        case JSON.decode!(body) do
          %{"action" => "status"} ->
            dir_for_status =
              if Agent.get(swapped?, & &1), do: "/tmp/other_checkout_b", else: proj_dir

            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{
                 "app" => "watch_app",
                 "source_dir" => dir_for_status,
                 "can_reload" => true,
                 "mode" => "full",
                 "running" => true
               }
             })}

          %{"action" => action} ->
            send(test_pid, {:unexpected_reload_after_swap, action})
            {:ok, 200, JSON.encode!(%{"ok" => true, "result" => %{}})}
        end
      end

      swap_task =
        Task.async(fn ->
          Dev.run(["--dir", proj_dir, "--data-dir", swap_data_dir, "--no-desktop"],
            http_post: swap_post,
            poll_ms: 40,
            debounce_ms: 20,
            write: fn _ -> :ok end,
            write_err: fn msg -> send(test_pid, {:swap_err, msg}) end
          )
        end)

      Process.sleep(80)
      # Replace server A with server B (new token in server.json, different source_dir) then edit.
      Agent.update(swapped?, fn _ -> true end)

      File.write!(
        swap_srv_file,
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_997, "token" => "tok-b"})
      )

      File.write!(ui_file, File.read!(ui_file) <> "\n// edited after server swap\n")
      assert 1 == Task.await(swap_task, 2_000)
      assert_receive {:swap_err, swap_err_msg}
      assert swap_err_msg =~ "another checkout"
      refute_receive {:unexpected_reload_after_swap, _}, 100

      # Startup identity check: if initial probe times out and another checkout answers during
      # wait_for_server_ready, managed startup rejects it with exit 1.
      boot_data_dir = Path.join(dir, "boot_mismatch_data")
      File.mkdir_p!(boot_data_dir)

      File.write!(
        Path.join(boot_data_dir, "server.json"),
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_996, "token" => "tok-boot"})
      )

      boot_mix = Path.join(fake_bin_dir, "boot_mix")

      File.write!(
        boot_mix,
        """
        #!/bin/sh
        case "$1" in
          --version) echo "Mix 1.20.5 (compiled with Erlang/OTP 28)"; exit 0 ;;
          local.hex|local.rebar) exit 0 ;;
          deps.loadpaths) exit 0 ;;
          *) sleep 30 ;;
        esac
        """
      )

      File.chmod!(boot_mix, 0o755)
      {:ok, boot_calls} = Agent.start_link(fn -> 0 end)
      on_exit(fn -> if Process.alive?(boot_calls), do: Agent.stop(boot_calls) end)

      boot_post = fn _url, _headers, _body, _timeout ->
        n = Agent.get_and_update(boot_calls, &{&1 + 1, &1 + 1})

        if n == 1 do
          {:error, :timeout}
        else
          {:ok, 200,
           JSON.encode!(%{
             "ok" => true,
             "result" => %{
               "app" => "watch_app",
               "source_dir" => "/tmp/other_checkout_during_boot",
               "can_reload" => true,
               "mode" => "full",
               "running" => true
             }
           })}
        end
      end

      assert 1 ==
               Dev.run(["--dir", proj_dir, "--data-dir", boot_data_dir, "--no-desktop"],
                 find_executable: fn
                   "mix" -> boot_mix
                   _ -> nil
                 end,
                 http_post: boot_post,
                 write: fn _ -> :ok end,
                 write_err: fn msg -> send(test_pid, {:boot_mismatch_err, msg}) end
               )

      assert_receive {:boot_mismatch_err, boot_err_msg}
      assert boot_err_msg =~ "another checkout"

      # Initial probe retries when server.json changes mid-status and rejects replacement server
      # instead of attaching with an unverified/nil fingerprint.
      race_data_dir = Path.join(dir, "race_attach_data")
      File.mkdir_p!(race_data_dir)
      race_srv_file = Path.join(race_data_dir, "server.json")

      File.write!(
        race_srv_file,
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_995, "token" => "tok-race-a"})
      )

      race_post = fn url, _headers, _body, _timeout ->
        if String.contains?(url, ":41995") do
          File.write!(
            race_srv_file,
            JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_994, "token" => "tok-race-b"})
          )

          {:ok, 200,
           JSON.encode!(%{
             "ok" => true,
             "result" => %{
               "app" => "watch_app",
               "source_dir" => proj_dir,
               "can_reload" => true,
               "mode" => "full",
               "running" => true
             }
           })}
        else
          {:ok, 200,
           JSON.encode!(%{
             "ok" => true,
             "result" => %{
               "app" => "watch_app",
               "source_dir" => "/tmp/replaced_checkout",
               "can_reload" => true,
               "mode" => "full",
               "running" => true
             }
           })}
        end
      end

      assert 1 ==
               Dev.run(["--dir", proj_dir, "--data-dir", race_data_dir, "--no-desktop"],
                 http_post: race_post,
                 write: fn _ -> :ok end,
                 write_err: fn msg -> send(test_pid, {:race_attach_err, msg}) end
               )

      assert_receive {:race_attach_err, race_err_msg}
      assert race_err_msg =~ "another checkout"

      # Pinned server target: `reload_scoped` uses the exact verified server address/token
      # without re-reading server.json, so a swap after verification cannot redirect the reload.
      pin_data_dir = Path.join(dir, "pin_reload_data")
      File.mkdir_p!(pin_data_dir)
      pin_srv_file = Path.join(pin_data_dir, "server.json")

      File.write!(
        pin_srv_file,
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_993, "token" => "tok-pin-a"})
      )

      pin_post = fn url, _headers, body, _timeout ->
        case JSON.decode!(body) do
          %{"action" => "status"} ->
            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{
                 "app" => "watch_app",
                 "source_dir" => proj_dir,
                 "can_reload" => true,
                 "mode" => "full",
                 "running" => true
               }
             })}

          %{"action" => "reload_scoped"} ->
            send(test_pid, {:pinned_reload_url, url})

            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{"loaded" => [], "unloaded" => [], "ui" => %{"sha" => "deadbeef1234"}}
             })}
        end
      end

      assert {:ok, pinned} = ControlClient.read_server(pin_data_dir)

      File.write!(
        pin_srv_file,
        JSON.encode!(%{"address" => "127.0.0.1", "port" => 41_992, "token" => "tok-pin-b"})
      )

      assert {:ok, _} =
               ControlClient.call_server(
                 pinned,
                 "reload_scoped",
                 %{"scope" => "ui"},
                 http_post: pin_post
               )

      assert_receive {:pinned_reload_url, "http://127.0.0.1:41993/control"}

      # Toolchain honors `.tool-versions` via `mise`, parses real `Mix x.y.z` output,
      # rejects old/unparseable versions, preserves mise `ELIXIR_ERL_OPTIONS`, and installs
      # Hex/Rebar non-interactively when `mise` points to an empty `MIX_HOME`.
      mise_mix_dir = Path.join(dir, "mise_elixir_bin")
      File.mkdir_p!(mise_mix_dir)
      mise_mix = Path.join(mise_mix_dir, "mix")
      mise_erl_log = Path.join(dir, "mise_erl.log")
      mise_mix_home = Path.join(dir, "empty_mise_mix_home")
      File.mkdir_p!(mise_mix_home)

      File.write!(
        mise_mix,
        """
        #!/bin/sh
        echo "$@ | ERL=$ELIXIR_ERL_OPTIONS" >> "#{mise_erl_log}"
        case "$1" in
          --version) printf 'Erlang/OTP 28\\n\\nMix 1.20.5 (compiled with Erlang/OTP 28)\\n'; exit 0 ;;
          local.hex|local.rebar|deps.loadpaths) exit 0 ;;
          *) exit 9 ;;
        esac
        """
      )

      File.chmod!(mise_mix, 0o755)

      old_mix_dir = Path.join(dir, "old_elixir_bin")
      File.mkdir_p!(old_mix_dir)
      old_mix = Path.join(old_mix_dir, "mix")
      File.write!(old_mix, "#!/bin/sh\necho 'Mix 1.19.5 (compiled with Erlang/OTP 27)'\n")
      File.chmod!(old_mix, 0o755)

      assert {:ok, %{mix: ^mise_mix, env: mise_env}} =
               HelyxCLI.Toolchain.resolve_mix(proj_dir,
                 find_executable: fn
                   "mise" -> "/usr/local/bin/mise"
                   "mix" -> old_mix
                 end,
                 run_cmd: fn
                   "/usr/local/bin/mise", ["-q", "env", "--json"], _opts ->
                     {JSON.encode!(%{
                        "PATH" => "#{mise_mix_dir}:/usr/bin",
                        "ELIXIR_ERL_OPTIONS" => "+S 2:2",
                        "MIX_HOME" => mise_mix_home
                      }), 0}

                   ^mise_mix, ["--version"], _opts ->
                     {"Erlang/OTP 28\n\nMix 1.20.5 (compiled with Erlang/OTP 28)\n", 0}
                 end
               )

      assert {"PATH", "#{mise_mix_dir}:/usr/bin"} in mise_env

      assert {:error, ver_err} =
               HelyxCLI.Toolchain.resolve_mix(proj_dir,
                 find_executable: fn
                   "mise" -> "/usr/local/bin/mise"
                   "mix" -> old_mix
                 end,
                 run_cmd: fn
                   "/usr/local/bin/mise", ["-q", "env", "--json"], _opts ->
                     {"not installed", 1}

                   ^old_mix, ["--version"], _opts ->
                     {"Mix 1.19.5 (compiled with Erlang/OTP 27)\n", 0}
                 end
               )

      assert ver_err =~ "found Elixir 1.19.5"
      assert ver_err =~ "mise install"

      assert {:error, unparseable_err} =
               HelyxCLI.Toolchain.resolve_mix(proj_dir,
                 find_executable: fn
                   "mix" -> old_mix
                   _ -> nil
                 end,
                 run_cmd: fn ^old_mix, ["--version"], _opts -> {"unexpected banner\n", 0} end
               )

      assert unparseable_err =~ "could not determine Elixir version"

      assert :error = HelyxCLI.Toolchain.parse_elixir_version("Mix 1.20.5oops")
      assert :error = HelyxCLI.Toolchain.parse_elixir_version("Mix 1.20.05")

      assert {:ok, "1.20.5"} =
               HelyxCLI.Toolchain.parse_elixir_version(
                 "warning: the VM is running with native name encoding of latin1 which may cause Elixir to malfunction\nMix 1.20.5 (compiled with Erlang/OTP 28)\n"
               )

      commented_dir = Path.join(dir, "commented_mix_exs")
      File.mkdir_p!(commented_dir)

      File.write!(
        Path.join(commented_dir, "mix.exs"),
        """
        defmodule Commented.MixProject do
          def project do
            [
              # elixir: "~> 1.19.0",
              elixir: ">= 1.20.5"
            ]
          end
        end
        """
      )

      assert ">= 1.20.5" == HelyxCLI.Toolchain.read_elixir_requirement(commented_dir)

      assert {:ok, %{mix: ^mise_mix, env: []}} =
               HelyxCLI.Toolchain.resolve_mix(proj_dir,
                 find_executable: fn
                   "mise" -> "/usr/local/bin/mise"
                   "mix" -> mise_mix
                 end,
                 run_cmd: fn
                   "/usr/local/bin/mise", ["-q", "env", "--json"], _opts ->
                     {"not installed", 1}

                   ^mise_mix, ["--version"], _opts ->
                     {"Mix 1.20.5 (compiled with Erlang/OTP 28)\n", 0}
                 end
               )

      # End-to-end Dev.run with fake mise preserves ELIXIR_ERL_OPTIONS alongside +Bi and installs Hex/Rebar.
      fake_mise = Path.join(fake_bin_dir, "mise")

      File.write!(
        fake_mise,
        """
        #!/bin/sh
        printf '{"PATH":"%s:/usr/bin:/bin","ELIXIR_ERL_OPTIONS":"+S 2:2","MIX_HOME":"%s"}\\n' "#{mise_mix_dir}" "#{mise_mix_home}"
        """
      )

      File.chmod!(fake_mise, 0o755)
      mise_data_dir = Path.join(dir, "mise_dev_data")
      File.mkdir_p!(mise_data_dir)

      assert 1 ==
               Dev.run(["--dir", proj_dir, "--data-dir", mise_data_dir, "--no-desktop"],
                 find_executable: fn
                   "mise" -> fake_mise
                   "mix" -> old_mix
                   _ -> nil
                 end,
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      mise_log_lines = mise_erl_log |> File.read!() |> String.split("\n", trim: true)
      assert Enum.any?(mise_log_lines, &String.starts_with?(&1, "local.hex --force --if-missing"))

      assert Enum.any?(
               mise_log_lines,
               &String.starts_with?(&1, "local.rebar --force --if-missing")
             )

      assert Enum.any?(mise_log_lines, &(&1 =~ "run --no-halt | ERL=+S 2:2 +Bi"))

      # ControlClient "not running" error directs users to `helyx dev`.
      missing_data_dir = Path.join(dir, "never_started_data")
      File.mkdir_p!(missing_data_dir)

      assert {:error, not_running_err} =
               ControlClient.call("status", %{}, data_dir: missing_data_dir)

      assert not_running_err =~ "helyx dev"
      refute not_running_err =~ "mix run --no-halt"

      # `helyx dev --public` validates flags, passes HELYX_PUBLIC_* env vars to the server,
      # and refuses to attach silently to an already-running server.
      for bad_argv <- [
            ["--public-address", "0.0.0.0:7878"],
            ["--public-address", "[::]:7878"],
            ["--public-address", "192.168.1.5:0"],
            ["--public-port", "0"],
            ["--public-port", "70000"]
          ] do
        assert 1 ==
                 Dev.run(bad_argv ++ ["--dir", proj_dir, "--no-desktop"],
                   write: fn _ -> :ok end,
                   write_err: fn msg -> send(test_pid, {:bad_pub_err, msg}) end
                 )

        assert_receive {:bad_pub_err, msg}
        assert msg =~ "error:"
      end

      pub_env_log = Path.join(dir, "pub_env.log")
      pub_mix = Path.join(dir, "pub_mix")

      File.write!(
        pub_mix,
        """
        #!/bin/sh
        case "$1" in
          --version) printf 'Mix 1.20.5 (compiled with Erlang/OTP 28)\\n'; exit 0 ;;
          deps.loadpaths) exit 0 ;;
          run)
            printf 'LISTEN=%s|ADDR=%s|PORT=%s\\n' "$HELYX_PUBLIC_LISTEN" "$HELYX_PUBLIC_ADDRESS" "$HELYX_PUBLIC_PORT" > "#{pub_env_log}"
            exit 9
            ;;
          *) exit 0 ;;
        esac
        """
      )

      File.chmod!(pub_mix, 0o755)
      pub_data_dir = Path.join(dir, "pub_dev_data")
      File.mkdir_p!(pub_data_dir)

      assert 1 ==
               Dev.run(
                 [
                   "--dir",
                   proj_dir,
                   "--data-dir",
                   pub_data_dir,
                   "--no-desktop",
                   "--public",
                   "--public-address",
                   "mybox.ts.net:7443",
                   "--public-port",
                   "8443"
                 ],
                 get_env: fn _ -> nil end,
                 find_executable: fn
                   "mix" -> pub_mix
                   _ -> nil
                 end,
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      assert String.trim(File.read!(pub_env_log)) ==
               "LISTEN=auto|ADDR=mybox.ts.net:7443|PORT=8443"

      # Preserves an explicit HELYX_PUBLIC_LISTEN bind IP when --public-port is passed.
      assert 1 ==
               Dev.run(
                 [
                   "--dir",
                   proj_dir,
                   "--data-dir",
                   pub_data_dir,
                   "--no-desktop",
                   "--public-port",
                   "8444"
                 ],
                 get_env: fn
                   "HELYX_PUBLIC_LISTEN" -> "127.0.0.1:8443"
                   _ -> nil
                 end,
                 find_executable: fn
                   "mix" -> pub_mix
                   _ -> nil
                 end,
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      pub_port_log = String.trim(File.read!(pub_env_log))
      assert pub_port_log =~ "LISTEN=127.0.0.1:8443|"
      assert pub_port_log =~ "|PORT=8444"

      # Explicit --no-public / --public=false overrides inherited HELYX_PUBLIC_* vars.
      for flag <- ["--no-public", "--public=false"] do
        assert 1 ==
                 Dev.run(
                   ["--dir", proj_dir, "--data-dir", pub_data_dir, "--no-desktop", flag],
                   get_env: fn
                     "HELYX_PUBLIC_LISTEN" -> "auto"
                     "HELYX_PUBLIC_PORT" -> "4444"
                     _ -> nil
                   end,
                   find_executable: fn
                     "mix" -> pub_mix
                     _ -> nil
                   end,
                   write: fn _ -> :ok end,
                   write_err: fn _ -> :ok end
                 )

        assert String.trim(File.read!(pub_env_log)) == "LISTEN=false|ADDR=|PORT="
      end

      assert 1 ==
               Dev.run(["--no-public", "--public-port", "8444"],
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      # Rejects missing-port, wildcard, or invalid-port --public-address values up front.
      for bad_addr <- ["0.0.0.0:443", "[::]:443", "mybox.ts.net", "mybox.ts.net:0"] do
        assert 1 ==
                 Dev.run(["--public-address", bad_addr],
                   write: fn _ -> :ok end,
                   write_err: fn _ -> :ok end
                 )
      end

      # Refuses `--public` and `--no-public` when a server is already running instead of attaching silently.
      for {flag, expected_msg} <- [
            {"--public", "cannot apply --public to an already-running server"},
            {"--no-public", "cannot apply --no-public to an already-running server"}
          ] do
        assert 1 ==
                 Dev.run(
                   ["--dir", proj_dir, "--data-dir", pin_data_dir, "--no-desktop", flag],
                   http_post: pin_post,
                   write: fn _ -> :ok end,
                   write_err: fn msg -> send(test_pid, {:attach_pub_err, msg}) end
                 )

        assert_receive {:attach_pub_err, attach_err}
        assert attach_err =~ expected_msg
      end

      # Warns when --public targets a pre-PR product whose server.ex lacks PublicListener.
      legacy_server_file = Path.join(proj_dir, "lib/watch_app/server.ex")
      original_server = File.read!(legacy_server_file)

      try do
        File.write!(legacy_server_file, "defmodule WatchApp.Server do\nend\n")

        assert 1 ==
                 Dev.run(
                   ["--dir", proj_dir, "--data-dir", pub_data_dir, "--no-desktop", "--public"],
                   find_executable: fn
                     "mix" -> pub_mix
                     _ -> nil
                   end,
                   write: fn _ -> :ok end,
                   write_err: fn msg -> send(test_pid, {:legacy_pub_warn, msg}) end
                 )

        assert_receive {:legacy_pub_warn, legacy_warn}
        assert legacy_warn =~ "does not configure Helyx.Transport.WebSocket.PublicListener"
      after
        File.write!(legacy_server_file, original_server)
      end

      # Scaffolded runtime.exs reads HELYX_PUBLIC_* outside :test; server delegates to PublicListener.
      assert File.read!(Path.join(proj_dir, "config/runtime.exs")) =~ "config_env() != :test"

      assert File.read!(Path.join(proj_dir, "lib/watch_app/server.ex")) =~
               "PublicListener.resolve("

      assert File.read!(Path.join(proj_dir, "README.md")) =~ "helyx dev --public"
    end
  end

  describe "ServerRuntime" do
    alias HelyxCLI.ServerRuntime

    test "resolves targets, validates tarballs/checksums/symlinks, inspects mix.exs safely, compiles, and wires Dev launch modes",
         %{tmp_dir: dir} do
      # 1. Platform triple matrix
      assert {:ok, %{triple: "aarch64-apple-darwin", kind: :macos}} =
               ServerRuntime.target_triple(os_type: {:unix, :darwin}, arch: "aarch64")

      assert {:ok, %{triple: "x86_64-apple-darwin", kind: :macos}} =
               ServerRuntime.target_triple(os_type: {:unix, :darwin}, arch: "x86_64")

      assert {:ok, %{triple: "x86_64-unknown-linux-gnu", kind: :linux}} =
               ServerRuntime.target_triple(os_type: {:unix, :linux}, arch: "x86_64")

      assert {:ok, %{triple: "aarch64-unknown-linux-gnu", kind: :linux}} =
               ServerRuntime.target_triple(os_type: {:unix, :linux}, arch: "aarch64")

      assert {:error, msg} =
               ServerRuntime.target_triple(os_type: {:win32, :nt}, arch: "x86_64")

      assert msg =~ "not available"

      # 2. Checksum and tar entry validation
      valid_sha = String.duplicate("a", 64)
      sums = "#{valid_sha}  helyx-runtime-v0.1.5-x86_64-unknown-linux-gnu.tar.gz\n"

      assert {:ok, ^valid_sha} =
               ServerRuntime.parse_checksum(
                 sums,
                 "helyx-runtime-v0.1.5-x86_64-unknown-linux-gnu.tar.gz"
               )

      assert {:error, _} = ServerRuntime.parse_checksum(sums, "missing.tar.gz")

      assert :ok =
               ServerRuntime.validate_tar_entries(
                 ["helyx-runtime-v0.1.5-x86_64-unknown-linux-gnu/boot.exs"],
                 "helyx-runtime-v0.1.5-x86_64-unknown-linux-gnu"
               )

      for bad <- [
            "/etc/passwd",
            "helyx-runtime-v0.1.5-x86_64-unknown-linux-gnu/../escape",
            "other-root/boot.exs",
            ""
          ] do
        assert {:error, _} =
                 ServerRuntime.validate_tar_entries(
                   [bad],
                   "helyx-runtime-v0.1.5-x86_64-unknown-linux-gnu"
                 )
      end

      # 3. Download, SHA-256 verification, atomic cache install, and symlink-escape rejection
      tag = "v9.9.9"
      triple = "x86_64-unknown-linux-gnu"
      root_name = "helyx-runtime-#{tag}-#{triple}"
      src_parent = Path.join(dir, "tar_src")
      src_root = Path.join(src_parent, root_name)
      create_fake_runtime_tree(src_root)

      good_tar = Path.join(dir, "#{root_name}.tar.gz")
      {_, 0} = System.cmd("tar", ["-C", src_parent, "-czf", good_tar, root_name])
      {:ok, good_sha} = ServerRuntime.sha256_file(good_tar)

      cache_dir = Path.join(dir, "rt_cache")
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      download_good = fn url, dest ->
        Agent.update(calls, &(&1 + 1))

        if String.ends_with?(url, "RUNTIME-SHA256SUMS.txt") do
          File.write!(dest, "#{good_sha}  #{root_name}.tar.gz\n")
        else
          File.cp!(good_tar, dest)
        end

        :ok
      end

      assert {:ok, resolved} =
               ServerRuntime.ensure_installed(
                 cache_dir: cache_dir,
                 runtime_tag: tag,
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 download: download_good,
                 write: fn _ -> :ok end
               )

      assert resolved.tag == tag
      assert resolved.root == Path.join([cache_dir, tag, triple])
      assert Agent.get(calls, & &1) == 2

      # Second call hits cache with zero downloads.
      assert {:ok, ^resolved} =
               ServerRuntime.ensure_installed(
                 cache_dir: cache_dir,
                 runtime_tag: tag,
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 download: fn _url, _dest -> flunk("unexpected download on cache hit") end,
                 write: fn _ -> :ok end
               )

      Agent.stop(calls)

      # SHA mismatch is rejected and leaves cache untouched.
      bad_cache = Path.join(dir, "bad_sha_cache")

      assert {:error, sha_err} =
               ServerRuntime.ensure_installed(
                 cache_dir: bad_cache,
                 runtime_tag: tag,
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 download: fn url, dest ->
                   if String.ends_with?(url, "RUNTIME-SHA256SUMS.txt"),
                     do: File.write!(dest, "#{String.duplicate("0", 64)}  #{root_name}.tar.gz\n"),
                     else: File.cp!(good_tar, dest)

                   :ok
                 end,
                 write: fn _ -> :ok end
               )

      assert sha_err =~ "SHA-256 mismatch"
      refute File.exists?(Path.join(bad_cache, tag))

      # Escaping symlink inside tarball is rejected.
      esc_parent = Path.join(dir, "esc_src")
      esc_root = Path.join(esc_parent, root_name)
      create_fake_runtime_tree(esc_root)
      File.ln_s!("/etc/hosts", Path.join(esc_root, "framework/lib/escape"))
      esc_tar = Path.join(dir, "esc.tar.gz")
      {_, 0} = System.cmd("tar", ["-C", esc_parent, "-czf", esc_tar, root_name])
      {:ok, esc_sha} = ServerRuntime.sha256_file(esc_tar)

      assert {:error, esc_err} =
               ServerRuntime.ensure_installed(
                 cache_dir: Path.join(dir, "esc_cache"),
                 runtime_tag: tag,
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 download: fn url, dest ->
                   if String.ends_with?(url, "RUNTIME-SHA256SUMS.txt"),
                     do: File.write!(dest, "#{esc_sha}  #{root_name}.tar.gz\n"),
                     else: File.cp!(esc_tar, dest)

                   :ok
                 end,
                 write: fn _ -> :ok end
               )

      assert esc_err =~ "symlink escaping runtime root"

      # Chained symlink where NEITHER link escapes lexically, but filesystem resolution escapes:
      # `framework/lib/sub/a/b/up -> ../../..` (lands on runtime root, strictly inside!)
      # `framework/lib/hop -> sub/a/b/up/../etc/hosts` (lexical expand looks inside `sub/a/b/etc/hosts`,
      # real filesystem resolution steps above runtime root!).
      chain_parent = Path.join(dir, "chain_src")
      chain_root = Path.join(chain_parent, root_name)
      create_fake_runtime_tree(chain_root)
      File.mkdir_p!(Path.join(chain_root, "framework/lib/sub/a/b"))
      File.ln_s!("../../../../..", Path.join(chain_root, "framework/lib/sub/a/b/up"))
      File.ln_s!("sub/a/b/up/../etc/hosts", Path.join(chain_root, "framework/lib/hop"))
      chain_tar = Path.join(dir, "chain.tar.gz")
      {_, 0} = System.cmd("tar", ["-C", chain_parent, "-czf", chain_tar, root_name])
      {:ok, chain_sha} = ServerRuntime.sha256_file(chain_tar)

      assert {:error, chain_err} =
               ServerRuntime.ensure_installed(
                 cache_dir: Path.join(dir, "chain_cache"),
                 runtime_tag: tag,
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 download: fn url, dest ->
                   if String.ends_with?(url, "RUNTIME-SHA256SUMS.txt"),
                     do: File.write!(dest, "#{chain_sha}  #{root_name}.tar.gz\n"),
                     else: File.cp!(chain_tar, dest)

                   :ok
                 end,
                 write: fn _ -> :ok end
               )

      assert chain_err =~ "symlink escaping runtime root"

      # Override validation accepts complete dir and rejects incomplete dir.
      assert {:ok, %{tag: :custom}} = ServerRuntime.ensure_installed(runtime_dir: src_root)
      assert {:error, _} = ServerRuntime.ensure_installed(runtime_dir: Path.join(dir, "empty"))

      # 4. Safe AST inspection of mix.exs (never executes side effects; enforces deps, version, and project shape)
      marker = Path.join(dir, "must_not_eval")
      rt_ver = HelyxCLI.Catalog.generator_version()

      cases = [
        {"default_scaffold", ~s|defmodule A.MixProject do
           use Mix.Project
           def project, do: [app: :a, version: "0.1.0", elixir: ">= 1.20.5 and < 2.0.0", deps: deps()]
           def application, do: [extra_applications: [:logger, :crypto], mod: {A.Application, []}]
           defp deps do
             [
               {:helyx, github: "yakshaverdev/helyx", branch: "master", override: true},
               {:helyx_plugins, github: "yakshaverdev/helyx", branch: "master", subdir: "plugins/bundled"}
             ]
           end
         end|, true},
        {"hex_versions_matching", ~s|defmodule B.MixProject do
           use Mix.Project
           def project, do: [app: :b, deps: deps()]
           defp deps, do: [{:helyx, "~> #{rt_ver}", override: true}, {:helyx_plugins, "~> #{rt_ver}"}]
         end|, true},
        {"hex_version_mismatch", ~s|defmodule B2.MixProject do
           use Mix.Project
           def project, do: [app: :b2, deps: deps()]
           defp deps, do: [{:helyx, "== 0.0.9"}]
         end|, false},
        {"elixir_version_mismatch", ~s|defmodule B3.MixProject do
           use Mix.Project
           def project, do: [app: :b3, elixir: ">= 1.99.0", deps: deps()]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"concat_extra_dep_in_project", ~s|defmodule B4.MixProject do
           use Mix.Project
           def project, do: [app: :b4, deps: deps() ++ [{:decimal, "~> 2.0"}]]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"local_path", ~s|defmodule C.MixProject do
           def project, do: [app: :c, deps: deps()]
           defp deps, do: [{:helyx, path: "../helyx"}, {:helyx_plugins, path: "../helyx/plugins/bundled"}]
         end|, false},
        {"custom_ref", ~s|defmodule D.MixProject do
           def project, do: [app: :d, deps: deps()]
           defp deps, do: [{:helyx, github: "yakshaverdev/helyx", ref: "abc123"}]
         end|, false},
        {"fork_repo", ~s|defmodule E.MixProject do
           def project, do: [app: :e, deps: deps()]
           defp deps, do: [{:helyx, github: "someone/helyx", branch: "master"}]
         end|, false},
        {"extra_hex_dep", ~s|defmodule F.MixProject do
           def project, do: [app: :f, deps: deps()]
           defp deps do
             [
               {:helyx, github: "yakshaverdev/helyx", branch: "master", override: true},
               {:helyx_plugins, github: "yakshaverdev/helyx", branch: "master", subdir: "plugins/bundled"},
               {:jason, "~> 1.4"}
             ]
           end
         end|, false},
        {"custom_elixirc_paths", ~s|defmodule G.MixProject do
           def project, do: [app: :g, elixirc_paths: ["lib", "extra"], deps: deps()]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"custom_elixirc_options", ~s|defmodule G2.MixProject do
           def project, do: [app: :g2, elixirc_options: [warnings_as_errors: true], deps: deps()]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"application_env_or_mod_args", ~s|defmodule G3.MixProject do
           def project, do: [app: :g3, deps: deps()]
           def application, do: [env: [foo: :bar], mod: {G3.Application, [:extra]}]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"alias_in_mix_exs", ~s|defmodule G4.MixProject do
           alias G4.Application, as: App
           def project, do: [app: :g4, version: "0.1.0", deps: deps()]
           def application, do: [mod: {App, []}]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"require_as_in_mix_exs", ~s|defmodule G4b.MixProject do
           require G4b.Application, as: App
           def project, do: [app: :g4b, version: "0.1.0", deps: deps()]
           def application, do: [mod: {App, []}]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"dynamic_version_expr", ~s|defmodule G5.MixProject do
           def project, do: [app: :g5, version: String.trim("1.3.0\n"), deps: deps()]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"stripped_otp_app", ~s|defmodule G6.MixProject do
           def project, do: [app: :g6, version: "0.1.0", deps: deps()]
           def application, do: [extra_applications: [:logger, :observer]]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, false},
        {"side_effect_untrusted", ~s|File.write!(#{inspect(marker)}, "pwned")
         defmodule H.MixProject do
           def project, do: [app: :h, deps: deps()]
           defp deps, do: [{:helyx, "~> #{rt_ver}"}]
         end|, true}
      ]

      for {name, content, expected} <- cases do
        pdir = Path.join(dir, "ast_#{name}")
        File.mkdir_p!(pdir)
        File.write!(Path.join(pdir, "mix.exs"), content)

        assert ServerRuntime.product_uses_only_framework_deps?(pdir) == expected,
               "expected #{expected} for #{name}"
      end

      refute File.exists?(marker)

      # 5. compile_product validates app name, loads config/config.exs for compile_env,
      # builds isolated per-launch output, and bounds compiler timeouts.
      comp_proj = Path.join(dir, "comp_proj")
      File.mkdir_p!(Path.join(comp_proj, "lib/comp_app"))
      File.mkdir_p!(Path.join(comp_proj, "config"))
      File.mkdir_p!(Path.join(comp_proj, "priv"))
      File.write!(Path.join(comp_proj, "priv/hello.txt"), "hi")

      File.write!(
        Path.join(comp_proj, "config/config.exs"),
        "import Config\nconfig :comp_app, region: :east\n"
      )

      File.write!(
        Path.join(comp_proj, "mix.exs"),
        """
        defmodule CompApp.MixProject do
          use Mix.Project
          @version "0.4.2"
          def project do
            [
              app: :comp_app,
              version: @version,
              deps: deps(),
              releases: [comp_app: [version: "9.9.9"]]
            ]
          end
          def application, do: [extra_applications: [:logger, :crypto, :inets], mod: {CompApp.Application, []}]
          defp deps, do: [{:helyx, github: "yakshaverdev/helyx", branch: "master", override: true}]
        end
        """
      )

      File.write!(
        Path.join(comp_proj, "lib/comp_app.ex"),
        """
        defmodule CompApp do
          @region Application.compile_env(:comp_app, :region, :fallback)
          @env Mix.env()
          @greeting File.read!(Application.app_dir(:comp_app, "priv/hello.txt"))
          def info, do: "\#{@region}:\#{@env}:\#{@greeting}"
        end
        """
      )

      File.write!(
        Path.join(comp_proj, "lib/comp_app/application.ex"),
        "defmodule CompApp.Application do\n  def start(_, _), do: {:ok, self()}\nend\n"
      )

      real_elixir = System.find_executable("elixir")
      assert is_binary(real_elixir)
      comp_rt_root = Path.join(dir, "comp_rt_empty")
      File.mkdir_p!(Path.join(comp_rt_root, "framework/lib"))
      comp_compile_exs = Path.join(comp_rt_root, "compile.exs")
      File.write!(comp_compile_exs, real_compile_exs_source())

      comp_rt = %{
        resolved
        | root: comp_rt_root,
          elixir: real_elixir,
          compile_exs: comp_compile_exs
      }

      # Rejects path-traversal and >255-byte app names before touching the filesystem or atoms.
      for bad_app <- ["../../../tmp/victim", String.duplicate("a", 256)] do
        assert {:error, bad_app_err} =
                 ServerRuntime.compile_product(
                   comp_rt,
                   comp_proj,
                   %{app: bad_app, module: "Victim"}
                 )

        assert bad_app_err =~ "invalid OTP application name"
      end

      assert {:ok, ebin} =
               ServerRuntime.compile_product(
                 comp_rt,
                 comp_proj,
                 %{app: "comp_app", module: "CompApp"}
               )

      assert File.regular?(Path.join(ebin, "Elixir.CompApp.beam"))
      assert File.regular?(Path.join(ebin, "Elixir.CompApp.Application.beam"))
      assert File.read!(Path.join(Path.dirname(ebin), "priv/hello.txt")) == "hi"

      # Verify compile_env, Mix.env(), and Application.app_dir/2 all worked during compile.
      {info_out, 0} =
        System.cmd(real_elixir, ["-pa", ebin, "-e", "IO.write(CompApp.info())"])

      assert info_out == "east:dev:hi"

      {:ok, [{:application, :comp_app, app_props}]} =
        :file.consult(String.to_charlist(Path.join(ebin, "comp_app.app")))

      assert app_props[:vsn] == ~c"0.4.2"
      assert app_props[:mod] == {CompApp.Application, []}
      assert :inets in app_props[:applications]
      assert :helyx_plugins in app_props[:applications]
      assert CompApp in app_props[:modules]

      # A failed subsequent compilation in another run never deletes the first launch's ebin/.app.
      File.write!(Path.join(comp_proj, "lib/broken.ex"), "defmodule CompApp.Broken do (\n")

      assert {:error, _} =
               ServerRuntime.compile_product(
                 comp_rt,
                 comp_proj,
                 %{app: "comp_app", module: "CompApp"}
               )

      assert File.regular?(Path.join(ebin, "comp_app.app"))
      File.rm!(Path.join(comp_proj, "lib/broken.ex"))

      # Bounded compile timeout kills hung compiler cleanly.
      hang_exe = Path.join(dir, "hang_elixir")
      File.write!(hang_exe, "#!/bin/sh\nsleep 30\n")
      File.chmod!(hang_exe, 0o755)

      assert {:error, timeout_err} =
               ServerRuntime.compile_product(
                 %{comp_rt | elixir: hang_exe},
                 comp_proj,
                 %{app: "comp_app", module: "CompApp"},
                 compile_timeout_ms: 150
               )

      assert timeout_err =~ "timed out"

      # Multi-byte UTF-8 compiler error exceeding 16 KiB tail limit stays valid UTF-8.
      utf8_err_exe = Path.join(dir, "utf8_err_elixir")

      File.write!(
        utf8_err_exe,
        """
        #!/bin/sh
        python3 -c 'import sys; sys.stdout.write("│" * 7000)'
        exit 1
        """
      )

      File.chmod!(utf8_err_exe, 0o755)

      assert {:error, utf8_err} =
               ServerRuntime.compile_product(
                 %{comp_rt | elixir: utf8_err_exe},
                 comp_proj,
                 %{app: "comp_app", module: "CompApp"}
               )

      assert String.valid?(utf8_err)

      # runtime_env vs bundled_mix_toolchain env isolation
      rt_env =
        Map.new(
          ServerRuntime.runtime_env(resolved,
            get_env: fn
              "HOME" -> dir
              _ -> nil
            end
          )
        )

      assert rt_env["ERL_LIBS"] == resolved.framework_lib
      assert rt_env["HELYX_RUNTIME_FRAMEWORK_DIR"] == resolved.framework_dir
      assert rt_env["HEX_HOME"] == Path.join([dir, ".helyx", "hex"])

      mix_tc =
        ServerRuntime.bundled_mix_toolchain(resolved,
          get_env: fn
            "HOME" -> dir
            _ -> nil
          end
        )

      assert mix_tc.mix == resolved.mix
      mix_env = Map.new(mix_tc.env)
      assert mix_env["ERL_LIBS"] == nil
      assert mix_env["HELYX_RUNTIME_FRAMEWORK_DIR"] == nil
      assert mix_env["MIX_HOME"] == resolved.mix_home

      # 6. Dev.run with --runtime-dir launches Runtime Mode for framework-only products
      # and bundled Mix Mode for custom-dep products (with ERL_LIBS unset).
      launch_rt = Path.join(dir, "launch_rt")
      launch_log = Path.join(dir, "launch_rt.log")
      create_fake_runtime_tree(launch_rt, log_file: launch_log)

      fw_proj = Path.join(dir, "fw_proj")
      File.mkdir_p!(Path.join(fw_proj, "lib"))
      File.mkdir_p!(Path.join(fw_proj, "priv"))

      File.write!(
        Path.join(fw_proj, "priv/helyx_manifest.json"),
        JSON.encode!(%{"app" => "fw_app", "module" => "FwApp", "name" => "FW"})
      )

      File.write!(Path.join(fw_proj, "lib/fw_app.ex"), "defmodule FwApp do end\n")

      File.write!(
        Path.join(fw_proj, "mix.exs"),
        """
        defmodule FwApp.MixProject do
          def project, do: [app: :fw_app, deps: deps()]
          defp deps, do: [{:helyx, github: "yakshaverdev/helyx", branch: "master", override: true}]
        end
        """
      )

      assert 1 ==
               Dev.run(
                 [
                   "--dir",
                   fw_proj,
                   "--data-dir",
                   Path.join(dir, "fw_data"),
                   "--no-desktop",
                   "--runtime-dir",
                   launch_rt
                 ],
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      fw_log = File.read!(launch_log)
      assert fw_log =~ "elixir:-e 1 = byte_size(:crypto.strong_rand_bytes(1))"
      assert fw_log =~ "compile.exs #{fw_proj}"
      assert fw_log =~ "elixir:--no-halt -pa "
      assert fw_log =~ "boot.exs fw_app "
      assert fw_log =~ "ERL_LIBS=#{Path.join(launch_rt, "framework/lib")}"

      # Explicit --runtime-dir classifies against THAT runtime's manifest.json version, not CLI's default.
      older_rt = Path.join(dir, "older_rt")
      older_log = Path.join(dir, "older_rt.log")
      create_fake_runtime_tree(older_rt, log_file: older_log, version: "0.1.3")

      older_proj = Path.join(dir, "older_proj")
      File.mkdir_p!(Path.join(older_proj, "lib"))
      File.mkdir_p!(Path.join(older_proj, "priv"))

      File.write!(
        Path.join(older_proj, "priv/helyx_manifest.json"),
        JSON.encode!(%{"app" => "older_app", "module" => "OlderApp", "name" => "Older"})
      )

      File.write!(Path.join(older_proj, "lib/older_app.ex"), "defmodule OlderApp do end\n")

      File.write!(
        Path.join(older_proj, "mix.exs"),
        """
        defmodule OlderApp.MixProject do
          def project, do: [app: :older_app, version: "0.1.0", deps: deps()]
          defp deps, do: [{:helyx, "== 0.1.3"}]
        end
        """
      )

      assert 1 ==
               Dev.run(
                 [
                   "--dir",
                   older_proj,
                   "--data-dir",
                   Path.join(dir, "older_data"),
                   "--no-desktop",
                   "--runtime-dir",
                   older_rt
                 ],
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      older_out = File.read!(older_log)
      assert older_out =~ "compile.exs #{older_proj}"
      refute older_out =~ "mix:"

      # Host-incompatible runtime (e.g. GLIBC_2.38 missing on older Linux) falls back to local `mix`.
      fallback_cache = Path.join(dir, "fallback_rt_cache")
      fallback_tag = "v#{HelyxCLI.Catalog.generator_version()}"
      create_fake_runtime_tree(Path.join([fallback_cache, fallback_tag, triple]))
      fallback_mix_log = Path.join(dir, "fallback_mix.log")
      fallback_mix = Path.join(dir, "fallback_mix")

      File.write!(
        fallback_mix,
        """
        #!/bin/sh
        echo "$@" >> "#{fallback_mix_log}"
        case "$1" in
          --version) echo "Mix 1.20.5 (compiled with Erlang/OTP 28)"; exit 0 ;;
          local.hex|local.rebar|deps.loadpaths) exit 0 ;;
          *) exit 9 ;;
        esac
        """
      )

      File.chmod!(fallback_mix, 0o755)

      assert 1 ==
               Dev.run(
                 [
                   "--dir",
                   fw_proj,
                   "--data-dir",
                   Path.join(dir, "fw_data_fallback"),
                   "--no-desktop"
                 ],
                 cache_dir: fallback_cache,
                 os_type: {:unix, :linux},
                 arch: "x86_64",
                 verify_runtime: fn _ -> {:error, "GLIBC_2.38 not found"} end,
                 find_executable: fn
                   "mix" -> fallback_mix
                   _ -> nil
                 end,
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      assert File.read!(fallback_mix_log) =~ "run --no-halt"

      # Adding a custom Hex dep switches --runtime-dir to bundled Mix Mode with ERL_LIBS unset.
      File.write!(launch_log, "")

      File.write!(
        Path.join(fw_proj, "mix.exs"),
        """
        defmodule FwApp.MixProject do
          def project, do: [app: :fw_app, deps: deps()]
          defp deps do
            [
              {:helyx, github: "yakshaverdev/helyx", branch: "master", override: true},
              {:jason, "~> 1.4"}
            ]
          end
        end
        """
      )

      assert 1 ==
               Dev.run(
                 [
                   "--dir",
                   fw_proj,
                   "--data-dir",
                   Path.join(dir, "fw_data2"),
                   "--no-desktop",
                   "--runtime-dir",
                   launch_rt
                 ],
                 write: fn _ -> :ok end,
                 write_err: fn _ -> :ok end
               )

      mix_log = File.read!(launch_log)
      assert mix_log =~ "mix:deps.loadpaths --no-compile"
      assert mix_log =~ "mix:run --no-halt"
      assert mix_log =~ "ERL_LIBS=UNSET"
      assert mix_log =~ "HELYX_RUNTIME_FRAMEWORK_DIR=UNSET"

      # Mix mode: `mix deps.get` creating mix.lock + a lib/ edit during startup must reload lib/
      # and never emit a false "mix.exs or mix.lock changed" message.
      lock_proj = Path.join(dir, "lock_proj")
      lock_data = Path.join(dir, "lock_data")
      File.mkdir_p!(Path.join(lock_proj, "lib"))
      File.mkdir_p!(Path.join(lock_proj, "priv"))
      File.mkdir_p!(lock_data)

      File.write!(
        Path.join(lock_proj, "priv/helyx_manifest.json"),
        JSON.encode!(%{"app" => "lock_app", "module" => "LockApp", "name" => "Lock"})
      )

      File.write!(
        Path.join(lock_proj, "lib/lock_app.ex"),
        "defmodule LockApp do\n  def v, do: 1\nend\n"
      )

      File.write!(
        Path.join(lock_proj, "mix.exs"),
        """
        defmodule LockApp.MixProject do
          def project, do: [app: :lock_app, version: "0.1.0", deps: deps()]
          defp deps, do: [{:jason, "~> 1.4"}]
        end
        """
      )

      lock_mix = Path.join(dir, "lock_mix")

      File.write!(
        lock_mix,
        """
        #!/bin/sh
        case "$1" in
          --version) echo "Mix 1.20.5 (compiled with Erlang/OTP 28)"; exit 0 ;;
          local.hex|local.rebar) exit 0 ;;
          deps.loadpaths) exit 1 ;;
          deps.get)
            printf '%%{}\\n' > "#{Path.join(lock_proj, "mix.lock")}"
            printf 'defmodule LockApp do\\n  def v, do: 2\\nend\\n' > "#{Path.join(lock_proj, "lib/lock_app.ex")}"
            exit 0
            ;;
          run)
            printf '{"address":"127.0.0.1","port":41988,"token":"lock-tok"}' > "#{Path.join(lock_data, "server.json")}"
            sleep 10
            exit 0
            ;;
          *) exit 9 ;;
        esac
        """
      )

      File.chmod!(lock_mix, 0o755)
      test_pid = self()

      lock_post = fn _url, _headers, body, _timeout ->
        req = JSON.decode!(body)

        case req["action"] do
          "status" ->
            {:ok, 200,
             JSON.encode!(%{
               "ok" => true,
               "result" => %{
                 "app" => "lock_app",
                 "source_dir" => lock_proj,
                 "can_reload" => true,
                 "mode" => "full",
                 "running" => true
               }
             })}

          "reload_scoped" ->
            send(test_pid, {:lock_reload, req["scope"]})
            {:ok, 200, JSON.encode!(%{"ok" => true, "result" => %{"loaded" => ["LockApp"]}})}
        end
      end

      dev_task =
        Task.async(fn ->
          Dev.run(
            ["--dir", lock_proj, "--data-dir", lock_data, "--no-desktop"],
            find_executable: fn
              "mix" -> lock_mix
              _ -> nil
            end,
            http_post: lock_post,
            poll_ms: 40,
            debounce_ms: 20,
            write: fn msg -> send(test_pid, {:lock_out, msg}) end,
            write_err: fn msg -> send(test_pid, {:lock_err, msg}) end
          )
        end)

      assert_receive {:lock_reload, "server"}, 5_000
      send(dev_task.pid, {:dev_signal, :sigterm})
      assert 0 == Task.await(dev_task, 5_000)

      refute_received {:lock_out, "mix.exs or mix.lock changed" <> _}
    end
  end

  defp real_compile_exs_source do
    """
    [project_dir, out_ebin | sources] = System.argv()
    {:ok, _} = Application.ensure_all_started(:mix)
    Mix.env(:dev)
    :code.add_patha(String.to_charlist(out_ebin))
    app_name = out_ebin |> Path.dirname() |> Path.basename()
    if File.regular?(Path.join(out_ebin, "\#{app_name}.app")) do
      _ = Application.load(String.to_atom(app_name))
    end
    config_path = Path.join([project_dir, "config", "config.exs"])
    if File.regular?(config_path) do
      config_path
      |> Config.Reader.read!(env: :dev, target: :host)
      |> Application.put_all_env(persistent: true)
    end
    Code.compiler_options(ignore_module_conflict: true)
    case Kernel.ParallelCompiler.compile_to_path(sources, out_ebin, return_diagnostics: true) do
      {:ok, _, _} -> :ok
      {:error, _, _} -> System.halt(1)
    end
    """
  end

  defp create_fake_runtime_tree(root, opts \\ []) do
    log_file = Keyword.get(opts, :log_file)
    version = Keyword.get(opts, :version, HelyxCLI.Catalog.generator_version())

    for rel <- ["bin", "elixir/bin", "otp/bin", "framework/lib", "mix_home/archives/hex-2.8.0"] do
      File.mkdir_p!(Path.join(root, rel))
    end

    File.write!(Path.join(root, "compile.exs"), "# compile\n")
    File.write!(Path.join(root, "boot.exs"), "# boot\n")

    File.write!(
      Path.join(root, "manifest.json"),
      JSON.encode!(%{
        "version" => version,
        "elixir" => "1.20.5"
      })
    )

    elixirc_script =
      if is_binary(log_file) do
        """
        #!/bin/sh
        echo "elixirc:$*" >> "#{log_file}"
        exit 0
        """
      else
        "#!/bin/sh\nexit 0\n"
      end

    elixir_script =
      if is_binary(log_file) do
        """
        #!/bin/sh
        echo "elixir:$*" >> "#{log_file}"
        echo "ERL_LIBS=${ERL_LIBS:-UNSET}" >> "#{log_file}"
        case "$1" in
          -e) exit 0 ;;
          *compile.exs) exit 0 ;;
          *) exit 9 ;;
        esac
        """
      else
        "#!/bin/sh\nexit 0\n"
      end

    mix_script =
      if is_binary(log_file) do
        """
        #!/bin/sh
        echo "mix:$*" >> "#{log_file}"
        echo "ERL_LIBS=${ERL_LIBS:-UNSET}" >> "#{log_file}"
        echo "HELYX_RUNTIME_FRAMEWORK_DIR=${HELYX_RUNTIME_FRAMEWORK_DIR:-UNSET}" >> "#{log_file}"
        case "$1" in
          deps.loadpaths) exit 0 ;;
          *) exit 9 ;;
        esac
        """
      else
        "#!/bin/sh\nexit 0\n"
      end

    for {rel, body} <- [
          {"elixir/bin/elixir", elixir_script},
          {"elixir/bin/elixirc", elixirc_script},
          {"elixir/bin/mix", mix_script},
          {"otp/bin/erl", "#!/bin/sh\nexit 0\n"},
          {"bin/esbuild", "#!/bin/sh\nexit 0\n"}
        ] do
      path = Path.join(root, rel)
      File.write!(path, body)
      File.chmod!(path, 0o755)
    end
  end

  defp wait_for_file(path, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_file(path, deadline)
  end

  defp do_wait_for_file(path, deadline) do
    cond do
      File.regular?(path) and String.trim(File.read!(path)) != "" ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("timed out waiting for #{path}")

      true ->
        Process.sleep(25)
        do_wait_for_file(path, deadline)
    end
  end

  defp run_cli(argv, opts) do
    {:ok, out} = Agent.start_link(fn -> [] end)
    {:ok, err} = Agent.start_link(fn -> [] end)

    code_cli = Keyword.get(opts, :code_cli)
    run_cmd = Keyword.get(opts, :run_cmd, fn _exe, _argv -> 0 end)
    extra = Keyword.take(opts, [:http_post, :products_root, :cwd])

    status =
      CLI.run(
        argv,
        [
          write: fn line -> Agent.update(out, &[line | &1]) end,
          write_err: fn line -> Agent.update(err, &[line | &1]) end,
          get_env: fn
            "HELYX_CODE_CLI" -> code_cli
            _ -> nil
          end,
          find_executable: fn _ -> nil end,
          file_regular?: fn path -> path == code_cli end,
          run_cmd: run_cmd
        ] ++ extra
      )

    out_str = out |> Agent.get(&Enum.reverse/1) |> Enum.join("\n")
    err_str = err |> Agent.get(&Enum.reverse/1) |> Enum.join("\n")
    Agent.stop(out)
    Agent.stop(err)
    {out_str, err_str, status}
  end
end
