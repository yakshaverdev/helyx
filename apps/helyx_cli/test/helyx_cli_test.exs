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

    test "validates starter plugins and detects local providers" do
      assert {:ok, ["memory", "skills"]} = Catalog.parse_plugins("memory,skills,memory")
      assert {:error, msg} = Catalog.parse_plugins("nonexistent")
      assert msg =~ "unknown plugin"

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
    test "generates a complete standalone product with defaults, manifest, and UI templates", %{
      tmp_dir: dir
    } do
      target = Path.join(dir, "crm")

      assert {:ok, %{spec: spec, files: files}} =
               Scaffold.generate("crm",
                 dir: target,
                 intent: "Remember people I meet and when to follow up."
               )

      assert spec.app == "crm"
      assert spec.module == "Crm"
      assert spec.platforms == ["server", "desktop", "mobile"]
      assert length(files) == 18

      # Default mix.exs uses versioned Hex requirements (no local build paths).
      mix_exs = File.read!(Path.join(target, "mix.exs"))
      assert mix_exs =~ ~s|{:helyx, "~> 0.1.0"}|
      assert mix_exs =~ ~s|{:helyx_plugins, "~> 0.1.0"}|
      refute mix_exs =~ target

      # Runtime config resolves paths from env and never embeds build paths.
      runtime_exs = File.read!(Path.join(target, "config/runtime.exs"))
      assert runtime_exs =~ "HELYX_DATA_DIR"
      assert runtime_exs =~ "HELYX_SOURCE_DIR"
      refute runtime_exs =~ target

      # Packaged manifest distinguishes generator version from framework requirements.
      manifest = target |> Path.join("priv/helyx_manifest.json") |> File.read!() |> JSON.decode!()
      assert manifest["app"] == "crm"
      assert manifest["generator_version"] == Catalog.generator_version()

      assert manifest["dependency_requirements"] == %{
               "helyx" => "~> 0.1.0",
               "helyx_plugins" => "~> 0.1.0"
             }

      assert manifest["intent"] == "Remember people I meet and when to follow up."

      # Desktop and Mobile templates boot into neutral blank-canvas bare shell with lazy mobile loader.
      assert File.read!(Path.join(target, "clients/desktop/index.ts")) =~ ~s|workspace: "canvas"|

      assert File.read!(Path.join(target, "clients/mobile/App.tsx")) =~
               "loadProduct: ProductLoader"
    end

    test "supports server-only generation and rejects bad input or non-empty target before writing",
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

      # Reserved or invalid app names rejected before creating target dir.
      for bad <- ["", "123app", "helyx", "coding_agent", "bad__name", "bad_"] do
        bad_dir = Path.join(dir, "never_created_#{:erlang.phash2(bad)}")
        assert {:error, _} = Scaffold.generate(bad, dir: bad_dir)
        refute File.exists?(bad_dir)
      end
    end
  end

  describe "Wizard and CLI" do
    test "3-step wizard collects defaults and generates without provider credentials", %{
      tmp_dir: dir
    } do
      target = Path.join(dir, "fieldnotes")

      answers =
        Agent.start_link(fn -> ["fieldnotes\n", "\n", "Track field research notes.\n"] end)

      {:ok, agent} = answers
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
    end

    test "delegates Code invocations when helyx-code-cli is installed and hints when absent", %{
      tmp_dir: dir
    } do
      {out_a, err_a, status_a} = run_cli(["--version"], code_cli: nil)
      assert status_a == 0
      assert out_a =~ "helyx_cli #{Catalog.generator_version()}"
      assert err_a == ""

      # With only helyx_cli installed: bare `helyx` shows help (exit 0); Code commands hint (exit 1).
      {out_help, _, status_help} = run_cli([], code_cli: nil)
      assert status_help == 0
      assert out_help =~ "helyx new"

      for argv <- [["code"], ["--app", "code"], ["serve"], ["pair"], ["-p", "hi"], [dir]] do
        {_out, err, status} = run_cli(argv, code_cli: nil)
        assert status == 1
        assert err =~ "helyx-code-cli"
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

      # Legacy Code launcher earlier on PATH emits a clear warning.
      legacy_dir = Path.join(dir, "legacy_bin")
      File.mkdir_p!(legacy_dir)
      File.write!(Path.join(legacy_dir, "helyx"), "#!/bin/sh\nCodingAgent.CLI.main\n")

      warning =
        CodeBridge.legacy_launcher_warning(
          get_env: fn
            "PATH" -> legacy_dir
            _ -> nil
          end
        )

      assert warning =~ "legacy Helyx Code launcher"
    end
  end

  describe "standalone escript, generated tests, and relocatable prod release" do
    @describetag :integration

    test "escript generates a product that passes mix test and boots as a relocated prod release",
         %{tmp_dir: dir} do
      repo_root = Path.expand("../../..", __DIR__)
      cli_dir = Path.expand("..", __DIR__)
      escript_path = Path.join(cli_dir, "helyx")

      assert {_, 0} = System.cmd("mix", ["escript.build"], cd: cli_dir, stderr_to_stdout: true)
      assert File.regular?(escript_path)

      {ver_out, 0} = System.cmd(escript_path, ["--version"], stderr_to_stdout: true)
      assert ver_out =~ "helyx_cli #{Catalog.generator_version()}"

      product_dir = Path.join(dir, "fieldnotes")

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
            "read,write,schedule,compaction",
            "--helyx-path",
            repo_root,
            "--no-interactive"
          ],
          stderr_to_stdout: true
        )

      assert gen_out =~ "Fieldnotes is ready"

      # Reuse the repo's already-fetched deps offline-friendly when available, then run `mix test`.
      deps_src = Path.join([repo_root, "plugins", "bundled", "deps"])
      if File.dir?(deps_src), do: File.cp_r!(deps_src, Path.join(product_dir, "deps"))

      {deps_out, deps_status} =
        System.cmd("mix", ["deps.get"], cd: product_dir, stderr_to_stdout: true)

      assert deps_status == 0, deps_out

      {test_out, test_status} =
        System.cmd("mix", ["test"],
          cd: product_dir,
          env: [{"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )

      assert test_status == 0, test_out
      assert test_out =~ "3 passed"

      # Verify generated Desktop UI contribution loads cleanly into the shared Desktop shell.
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

      # Build a prod release, relocate it to a clean directory, and DELETE the original build tree.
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

      # Boot the relocated release confined to an isolated data_dir and verify manifest + versions + server.json.
      data_dir = Path.join(dir, "prod_data")
      bin = Path.join(relocated, "bin/fieldnotes")

      eval_script = """
      {:ok, _apps} = Application.ensure_all_started(:fieldnotes)
      {:ok, manifest} = Fieldnotes.manifest()
      versions = Fieldnotes.runtime_versions()
      port = Fieldnotes.Server.port()
      db_exists = File.regular?(Path.join(#{inspect(data_dir)}, "helyx.db"))
      srv_exists = File.regular?(Path.join(#{inspect(data_dir)}, "server.json"))
      psup_status = Helyx.ProductSupervisor.status(Fieldnotes.ProductSupervisor)
      :ok = Application.stop(:fieldnotes)
      IO.puts(JSON.encode!(%{
        app: manifest["app"],
        helyx: versions.helyx,
        helyx_plugins: versions.helyx_plugins,
        port: port,
        db_exists: db_exists,
        srv_exists: srv_exists,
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
      assert decoded["helyx"] != "unknown"
      assert decoded["helyx_plugins"] != "unknown"
      assert decoded["port"] > 0
      assert decoded["db_exists"] == true
      assert decoded["srv_exists"] == true
      assert decoded["mode"] == "full"
      assert decoded["running"] == true
      # Server file is cleaned up on graceful shutdown.
      refute File.exists?(Path.join(data_dir, "server.json"))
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
