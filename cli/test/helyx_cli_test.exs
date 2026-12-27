defmodule HelyxCLITest do
  use ExUnit.Case, async: true

  alias HelyxCLI.{Catalog, CLI, CodeBridge, Scaffold, Wizard}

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
      assert length(files) == 20

      # AGENTS.md and CLAUDE.md point external and harness agents to versioned Helyx guides.
      agents_md = File.read!(Path.join(target, "AGENTS.md"))
      assert agents_md =~ "deps/helyx_plugins/priv/guides/"
      assert agents_md =~ ~s|action: "guide"|
      assert File.read!(Path.join(target, "CLAUDE.md")) == "@AGENTS.md\n"

      # Default mix.exs uses versioned Hex requirements (no local build paths).
      mix_exs = File.read!(Path.join(target, "mix.exs"))
      assert mix_exs =~ ~s|{:helyx, "~> 0.1.0"}|
      assert mix_exs =~ ~s|{:helyx_plugins, "~> 0.1.0"}|
      refute mix_exs =~ target

      # Runtime config uses a product-specific default data_dir and never embeds build paths.
      runtime_exs = File.read!(Path.join(target, "config/runtime.exs"))
      assert runtime_exs =~ "HELYX_DATA_DIR"
      assert runtime_exs =~ "~/.helyx/products/crm"
      assert runtime_exs =~ "HELYX_SOURCE_DIR"
      refute runtime_exs =~ target

      # Application configures path_boundary_hook and static product_tool metadata by default.
      app_ex = File.read!(Path.join(target, "lib/crm/application.ex"))
      assert app_ex =~ "path_boundary_hook:"
      assert app_ex =~ "app: :crm"
      assert app_ex =~ ~s|name: "Crm"|
      assert app_ex =~ "source_dir: source_dir"
      assert File.read!(Path.join(target, "lib/crm.ex")) =~ "Helyx.Hook.PathBoundary"

      # Packaged manifest distinguishes generator version from framework requirements.
      manifest = target |> Path.join("priv/helyx_manifest.json") |> File.read!() |> JSON.decode!()
      assert manifest["app"] == "crm"
      assert manifest["generator_version"] == Catalog.generator_version()

      assert manifest["dependency_requirements"] == %{
               "helyx" => "~> 0.1.0",
               "helyx_plugins" => "~> 0.1.0"
             }

      assert manifest["intent"] == "Remember people I meet and when to follow up."

      # Desktop imports fonts + neutral canvas; Mobile uses named HelyxApp export + lazy loader.
      assert File.read!(Path.join(target, "clients/desktop/index.ts")) =~ ~s|workspace: "canvas"|

      assert File.read!(Path.join(target, "clients/desktop/main.tsx")) =~
               "@fontsource/hanken-grotesk"

      mobile_app = File.read!(Path.join(target, "clients/mobile/App.tsx"))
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
      refute File.exists?(Path.join(server_dir, "clients/desktop/index.ts"))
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
      output = out_agent |> Agent.get(&Enum.reverse/1) |> Enum.join("\n")
      assert output =~ "Fieldnotes is ready"
      assert output =~ "'#{Path.relative_to_cwd(target)}'"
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

      # 3. Verify generated Desktop & Mobile UI templates type-check and bundle cleanly when node_modules exist.
      desktop_dir = Path.join([repo_root, "clients", "desktop"])

      if File.dir?(Path.join(desktop_dir, "node_modules")) do
        dist_out = Path.join(dir, "desktop_dist")

        {vite_out, vite_status} =
          System.cmd("npx", ["vite", "build", "--outDir", dist_out],
            cd: desktop_dir,
            env: [{"HELYX_ENTRY", Path.join(product_dir, "clients/desktop/main.tsx")}],
            stderr_to_stdout: true
          )

        assert vite_status == 0, vite_out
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
              Path.join(product_dir, "clients/mobile/**/*.ts"),
              Path.join(product_dir, "clients/mobile/**/*.tsx")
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
      :ok = Application.stop(:fieldnotes)
      still_running = Fieldnotes.Server.running?(#{inspect(data_dir)})
      IO.puts(JSON.encode!(%{
        app: manifest["app"],
        guide_ok: String.contains?(guide_text, "Helyx.Tool"),
        can_reload: psup_status.can_reload,
        helyx: versions.helyx,
        helyx_plugins: versions.helyx_plugins,
        port: port,
        db_exists: db_exists,
        srv_exists: srv_exists,
        still_running: still_running,
        mode: Atom.to_string(psup_status.mode),
        running: psup_status.running
      }))
      """

      {eval_out, eval_status} =
        System.cmd(bin, ["eval", eval_script],
          cd: dir,
          env: [{"HELYX_DATA_DIR", data_dir}, {"HELYX_MODEL", "fake/echo"}],
          stderr_to_stdout: true
        )

      assert eval_status == 0, eval_out
      # The original deleted build tree must NEVER be recreated.
      refute File.exists?(product_dir)

      json_line =
        eval_out
        |> String.split("\n", trim: true)
        |> Enum.reverse()
        |> Enum.find(&String.starts_with?(&1, "{"))

      assert is_binary(json_line), eval_out
      decoded = JSON.decode!(json_line)
      assert decoded["app"] == "fieldnotes"
      assert decoded["guide_ok"] == true
      assert decoded["can_reload"] == false
      assert decoded["helyx"] != "unknown"
      assert decoded["helyx_plugins"] != "unknown"
      assert decoded["port"] > 0
      assert decoded["db_exists"] == true
      assert decoded["srv_exists"] == true
      assert decoded["still_running"] == false
      assert decoded["mode"] == "full"
      assert decoded["running"] == true
      refute File.exists?(Path.join(data_dir, "server.json"))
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

    status =
      CLI.run(argv,
        write: fn line -> Agent.update(out, &[line | &1]) end,
        write_err: fn line -> Agent.update(err, &[line | &1]) end,
        get_env: fn
          "HELYX_CODE_CLI" -> code_cli
          _ -> nil
        end,
        find_executable: fn _ -> nil end,
        file_regular?: fn path -> path == code_cli end,
        run_cmd: run_cmd
      )

    out_str = out |> Agent.get(&Enum.reverse/1) |> Enum.join("\n")
    err_str = err |> Agent.get(&Enum.reverse/1) |> Enum.join("\n")
    Agent.stop(out)
    Agent.stop(err)
    {out_str, err_str, status}
  end
end
