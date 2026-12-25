defmodule Helyx.MixProject do
  use Mix.Project

  @source_url "https://github.com/yakshaverdev/helyx"
  @project_order [".", "plugins/bundled", "plugins/tui", "apps/coding_agent"]

  def project do
    [
      app: :helyx,
      version: "0.1.0",
      elixir: ">= 1.20.5 and < 2.0.0",
      description: "BEAM-native substrate for malleable, agent-native software.",
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      # The Mix task calls Mix.Task.run/1 and Mix.raise/1, and the shared
      # test helpers in test/support call ExUnit.Assertions; neither app is
      # in the default PLT. The projects run Dialyzer in
      # parallel, and Dialyxir writes a core PLT with no lock, so each
      # project has its own core PLT folder.
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_core_path: Path.join(Mix.Utils.mix_home(), "dialyxir/helyx")
      ]
    ]
  end

  defp package do
    [
      files: ~w(lib mix.exs README.md),
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:exqlite, "~> 0.42"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.2", only: :test}
    ]
  end

  defp aliases do
    [
      precommit: &precommit/1,
      "precommit.full": &precommit_full/1,
      "helyx.audit": &helyx_audit/1
    ]
  end

  defp helyx_audit(args) do
    unless Code.ensure_loaded?(Mix.Tasks.Helyx.Audit) do
      Code.require_file("lib/mix/tasks/helyx.audit.ex", __DIR__)
    end

    Mix.Tasks.Helyx.Audit.run(args)
  end

  # Scoped, machine-locked local gate: checks only Mix projects affected by
  # changes since merge-base with origin/master (or explicit args), compiles
  # downstream dependents without running their tests, runs Credo on changed
  # Elixir files, and skips Dialyzer (CI runs all 7 required jobs in ~2m40s).
  # Pass `--all` or explicit project paths to override git-diff detection.
  defp precommit(args) do
    plan = build_plan(args)

    if empty_plan?(plan) do
      IO.puts("==> precommit: #{plan.skip_reason}")
    else
      with_machine_lock("precommit", args, fn -> execute_plan(plan, dialyzer?: false) end)
    end
  end

  # Full 4-project local gate including Credo and Dialyzer. Acquires the same
  # machine lock, runs tests sequentially per project so ExUnit never starves
  # timers, and runs Dialyzer afterwards with bounded concurrency.
  defp precommit_full(args) do
    plan = full_plan()
    with_machine_lock("precommit.full", args, fn -> execute_plan(plan, dialyzer?: true) end)
  end

  defp with_machine_lock(task, args, fun) do
    case {System.get_env("HELYX_PRECOMMIT_LOCKED"), System.find_executable("flock")} do
      {"1", _} ->
        fun.()

      {_, nil} ->
        fun.()

      {_, flock} ->
        lock = Path.join(System.user_home!(), ".helyx-precommit.lock")
        IO.puts("==> #{task}: acquiring machine lock #{lock}")

        {_, status} =
          System.cmd(flock, [lock, "mix", task | args],
            cd: __DIR__,
            env: [{"HELYX_PRECOMMIT_LOCKED", "1"}],
            into: IO.stream(:stdio, :line),
            stderr_to_stdout: true
          )

        if status != 0, do: System.halt(status)
    end
  end

  defp execute_plan(plan, opts) do
    dialyzer? = Keyword.fetch!(opts, :dialyzer?)
    prepare = "mix do deps.get --check-locked + format + compile --warnings-as-errors"

    all_projects =
      ordered_projects(
        MapSet.union(
          MapSet.union(plan.test_projects, plan.compile_projects),
          MapSet.new(Map.keys(plan.targeted_tests))
        )
      )

    IO.puts(
      "==> precommit scope: test=#{inspect(ordered_projects(plan.test_projects))} " <>
        "compile_only=#{inspect(ordered_projects(MapSet.difference(plan.compile_projects, plan.test_projects)))}"
    )

    prepare_results =
      Enum.map(all_projects, fn dir ->
        cache_cmd("restore", dir, "test")
        result = run(dir, prepare)
        if elem(result, 1) == 0, do: cache_cmd("publish", dir, "test", "deps")
        {dir, result}
      end)

    prepared_ok =
      for {dir, {_, 0}} <- prepare_results, into: MapSet.new(), do: dir

    failures =
      for {_, {name, status}} <- prepare_results, status != 0, do: name

    credo_failures = run_credo(plan, prepared_ok)

    # Tests run sequentially across projects so ExUnit gets the machine's cores
    # cleanly instead of spawning 2-4x concurrent BEAM trees.
    test_failures =
      all_projects
      |> Enum.filter(&MapSet.member?(prepared_ok, &1))
      |> Enum.flat_map(&run_project_tests(&1, plan))

    dialyzer_failures =
      if dialyzer? do
        run_dialyzers(Enum.filter(all_projects, &MapSet.member?(prepared_ok, &1)))
      else
        []
      end

    failed = failures ++ credo_failures ++ test_failures ++ dialyzer_failures
    if failed != [], do: Mix.raise("precommit failed: " <> Enum.join(failed, ", "))
  end

  defp run_credo(%{credo: :none}, _prepared_ok), do: []

  defp run_credo(%{credo: mode}, prepared_ok) do
    ensure_root_credo_deps(prepared_ok)

    case mode do
      :all ->
        run_status(".", "nice", ["mix", "credo", "--strict"])

      {:files, files} ->
        case Enum.filter(files, &File.regular?(Path.join(__DIR__, &1))) do
          [] -> []
          existing -> run_status(".", "nice", ["mix", "credo", "--strict" | existing])
        end
    end
  end

  defp ensure_root_credo_deps(prepared_ok) do
    if not MapSet.member?(prepared_ok, ".") and not File.dir?(Path.join(__DIR__, "deps")) do
      cache_cmd("restore", ".", "test")

      if not File.dir?(Path.join(__DIR__, "deps")) do
        run(".", "mix deps.get --check-locked")
      end
    end
  end

  defp run_project_tests(dir, plan) do
    cond do
      MapSet.member?(plan.test_projects, dir) and plan.include_all_integration? ->
        args = ["test", "--include", "integration"] ++ cargo_include_args(dir)
        run_status(dir, "mix", args)

      MapSet.member?(plan.test_projects, dir) ->
        run_cached(dir, "mix", ["test"]) ++
          run_only_integration(dir, Map.get(plan.integration_tests, dir, []))

      Map.has_key?(plan.targeted_tests, dir) ->
        files = Map.fetch!(plan.targeted_tests, dir)
        run_status(dir, "mix", ["test", "--include", "integration" | files])

      true ->
        []
    end
  end

  defp cargo_include_args("plugins/bundled") do
    if System.find_executable("cargo"), do: ["--include", "cargo"], else: []
  end

  defp cargo_include_args(_dir), do: []

  defp run_only_integration(_dir, []), do: []

  defp run_only_integration(dir, files),
    do: run_status(dir, "mix", ["test", "--only", "integration" | files])

  # `dejatest`, when it is installed, skips a step that already passed on this
  # exact tree (`.dejatest.toml`). Do not use it for `:integration` or `:cargo`
  # tests: they depend on programs that its key does not see.
  defp run_cached(dir, cmd, argv) do
    if System.find_executable("dejatest"),
      do: run_status(dir, "dejatest", ["--", cmd | argv]),
      else: run_status(dir, cmd, argv)
  end

  defp run_status(dir, cmd, argv) do
    case run_argv(dir, cmd, argv) do
      {_, 0} -> []
      {name, _} -> [name]
    end
  end

  defp run_dialyzers([]), do: []

  defp run_dialyzers(dirs) do
    dirs
    |> Task.async_stream(
      fn dir ->
        result = run(dir, "nice mix dialyzer --no-compile")
        if elem(result, 1) == 0, do: cache_cmd("publish", dir, "test", "plt")
        result
      end,
      timeout: :infinity,
      max_concurrency: min(2, length(dirs))
    )
    |> Enum.flat_map(fn
      {:ok, {_, 0}} -> []
      {:ok, {name, _}} -> [name]
    end)
  end

  defp build_plan(["--all"]), do: full_plan()

  defp build_plan([]) do
    case changed_files() do
      :error ->
        IO.puts("==> precommit: git diff unavailable; falling back to --all")
        full_plan()

      {:ok, []} ->
        empty_plan("no changes relative to base; pass --all or project paths to force")

      {:ok, files} ->
        plan_for_files(files)
    end
  end

  defp build_plan(args) do
    known = MapSet.new(all_projects())

    dirs =
      Enum.map(args, fn arg ->
        clean = String.trim_trailing(arg, "/")
        if clean == "", do: ".", else: clean
      end)

    invalid = Enum.reject(dirs, &MapSet.member?(known, &1))

    if invalid != [] do
      Mix.raise(
        "unknown project(s): #{Enum.join(invalid, ", ")} (valid: #{Enum.join(all_projects(), ", ")}, or --all)"
      )
    end

    diff_integration = diff_integration_tests(dirs)

    %{
      test_projects: MapSet.new(dirs),
      compile_projects: MapSet.new(),
      targeted_tests: %{},
      integration_tests: diff_integration,
      include_all_integration?: false,
      credo: :all,
      skip_reason: nil
    }
  end

  defp diff_integration_tests(dirs) do
    case changed_files() do
      {:ok, files} ->
        plan_for_files(files).integration_tests
        |> Map.take(dirs)

      _ ->
        %{}
    end
  end

  defp full_plan do
    %{
      test_projects: MapSet.new(all_projects()),
      compile_projects: MapSet.new(),
      targeted_tests: %{},
      integration_tests: %{},
      include_all_integration?: true,
      credo: :all,
      skip_reason: nil
    }
  end

  defp empty_plan(reason) do
    %{
      test_projects: MapSet.new(),
      compile_projects: MapSet.new(),
      targeted_tests: %{},
      integration_tests: %{},
      include_all_integration?: false,
      credo: :none,
      skip_reason: reason
    }
  end

  defp empty_plan?(plan) do
    MapSet.size(plan.test_projects) == 0 and
      MapSet.size(plan.compile_projects) == 0 and
      map_size(plan.targeted_tests) == 0 and
      plan.credo == :none
  end

  defp plan_for_files(files) do
    acc =
      Enum.reduce(files, empty_plan(nil), fn file, plan ->
        apply_file_rule(file, plan)
      end)

    ex_files =
      files
      |> Enum.filter(&elixir_source_file?/1)
      |> Enum.uniq()

    credo =
      cond do
        acc.credo == :all -> :all
        ex_files == [] -> :none
        true -> {:files, ex_files}
      end

    plan = %{acc | credo: credo}

    if empty_plan?(plan) do
      %{plan | skip_reason: "skipped (no Elixir or wire-protocol changes)"}
    else
      plan
    end
  end

  defp apply_file_rule("docs/features/wire-protocol.md", plan) do
    plan
    |> add_test("plugins/bundled")
    |> add_targeted("apps/coding_agent", "test/coding_agent/hub/refusal_test.exs")
  end

  defp apply_file_rule(".credo.exs", plan), do: %{plan | credo: :all}

  defp apply_file_rule(file, _plan) when file in [".formatter.exs", ".tool-versions"],
    do: full_plan()

  defp apply_file_rule(file, plan), do: apply_segments(Path.split(file), file, plan)

  defp apply_segments([first | _], _file, plan) when first in ["mix.exs", "mix.lock", "lib"] do
    plan
    |> add_test(".")
    |> add_compile(["plugins/bundled", "plugins/tui", "apps/coding_agent"])
  end

  defp apply_segments(["test", "support", "shared" | _], _file, plan) do
    plan
    |> add_test(".")
    |> add_compile(["plugins/bundled", "plugins/tui", "apps/coding_agent"])
  end

  defp apply_segments(["test", "fixtures", "wire" | _], _file, plan) do
    plan
    |> add_test("plugins/bundled")
    |> add_targeted(
      "apps/coding_agent",
      "test/coding_agent/transport/web_socket_fixtures_test.exs"
    )
    |> add_targeted("plugins/tui", "test/helyx/tui/wire_folds_test.exs")
  end

  defp apply_segments(["test" | _], file, plan) do
    plan
    |> add_test(".")
    |> maybe_add_integration_test(".", file)
  end

  defp apply_segments(["plugins", "bundled", seg | _], file, plan)
       when seg in ["mix.exs", "mix.lock", "lib", "priv", "c_src"] do
    plan
    |> add_test("plugins/bundled")
    |> add_compile(["plugins/tui", "apps/coding_agent"])
    |> maybe_add_integration_for_lib("plugins/bundled", file)
  end

  defp apply_segments(["plugins", "bundled", "test", "support", name], _file, plan)
       when name in ["wire_client.ex", "wire_fixtures.ex"] do
    plan
    |> add_test("plugins/bundled")
    |> add_compile(["plugins/tui", "apps/coding_agent"])
  end

  defp apply_segments(["plugins", "bundled", "test" | rest], _file, plan) do
    plan
    |> add_test("plugins/bundled")
    |> maybe_add_integration_test("plugins/bundled", Path.join(["test" | rest]))
  end

  defp apply_segments(["plugins", "tui", seg | _], _file, plan)
       when seg in ["mix.exs", "mix.lock", "lib"] do
    plan
    |> add_test("plugins/tui")
    |> add_compile(["apps/coding_agent"])
  end

  defp apply_segments(["plugins", "tui", "test" | rest], _file, plan) do
    plan
    |> add_test("plugins/tui")
    |> maybe_add_integration_test("plugins/tui", Path.join(["test" | rest]))
  end

  defp apply_segments(["apps", "coding_agent", seg | _], file, plan)
       when seg in ["mix.exs", "mix.lock", "lib", "dev", "c_src"] do
    plan
    |> add_test("apps/coding_agent")
    |> maybe_add_integration_for_lib("apps/coding_agent", file)
  end

  defp apply_segments(["apps", "coding_agent", "test" | rest], _file, plan) do
    plan
    |> add_test("apps/coding_agent")
    |> maybe_add_integration_test("apps/coding_agent", Path.join(["test" | rest]))
  end

  defp apply_segments(_segments, _file, plan), do: plan

  defp add_test(plan, dir) do
    if project_exists?(dir),
      do: %{plan | test_projects: MapSet.put(plan.test_projects, dir)},
      else: plan
  end

  defp add_compile(plan, dirs) do
    existing = Enum.filter(dirs, &project_exists?/1)
    %{plan | compile_projects: MapSet.union(plan.compile_projects, MapSet.new(existing))}
  end

  defp add_targeted(plan, dir, rel_test) do
    if project_exists?(dir) do
      updated =
        Map.update(plan.targeted_tests, dir, [rel_test], fn list ->
          Enum.uniq(list ++ [rel_test])
        end)

      %{plan | targeted_tests: updated}
    else
      plan
    end
  end

  # When subprocess/toolchain production code changes, include its matching
  # `:integration` test file(s) so edits to sandbox/worktree/checkpoint/MCP/
  # scaffold/install code are verified locally too.
  @integration_lib_map [
    {"plugins/bundled/lib/helyx/sandbox", "plugins/bundled", ["test/helyx/sandbox_test.exs"]},
    {"plugins/bundled/lib/helyx/worktree", "plugins/bundled", ["test/helyx/worktree_test.exs"]},
    {"plugins/bundled/lib/helyx/checkpoint", "plugins/bundled",
     ["test/helyx/checkpoint_test.exs", "test/helyx/hook/checkpoint_test.exs"]},
    {"plugins/bundled/lib/helyx/hook/checkpoint", "plugins/bundled",
     ["test/helyx/hook/checkpoint_test.exs"]},
    {"plugins/bundled/lib/helyx/product/scaffold", "plugins/bundled",
     [
       "test/helyx/product/scaffold_test.exs",
       "test/helyx/product/scaffold_lifecycle_test.exs",
       "test/helyx/product/scaffold_safe_mode_test.exs"
     ]},
    {"plugins/bundled/lib/helyx/product_supervisor", "plugins/bundled",
     [
       "test/helyx/product/scaffold_lifecycle_test.exs",
       "test/helyx/product/scaffold_safe_mode_test.exs"
     ]},
    {"plugins/bundled/lib/helyx/tool/mcp", "plugins/bundled",
     ["test/helyx/tool/mcp/call_test.exs", "test/helyx/tool/mcp/start_test.exs"]},
    {"plugins/bundled/lib/helyx/tool/bash", "plugins/bundled",
     ["test/helyx/tool/vm_kill_test.exs"]},
    {"plugins/bundled/lib/helyx/watchdog", "plugins/bundled",
     ["test/helyx/tool/vm_kill_test.exs"]},
    {"plugins/bundled/c_src/helyx_watchdog.c", "plugins/bundled",
     ["test/helyx/tool/vm_kill_test.exs"]},
    {"apps/coding_agent/lib/coding_agent/wire_ops", "apps/coding_agent",
     [
       "test/coding_agent/wire_ops_test.exs",
       "test/coding_agent/transport/web_socket_worktree_test.exs",
       "test/coding_agent/transport/web_socket_checkpoint_test.exs"
     ]},
    {"apps/coding_agent/lib/mix/tasks/helyx.install", "apps/coding_agent",
     ["test/mix/tasks/helyx.install_test.exs"]},
    {"apps/coding_agent/c_src/helyx_serve.c", "apps/coding_agent",
     ["test/mix/tasks/helyx.install_test.exs"]}
  ]

  defp maybe_add_integration_for_lib(plan, dir, file) do
    Enum.reduce(@integration_lib_map, plan, fn
      {prefix, ^dir, tests}, acc ->
        if String.starts_with?(file, prefix) do
          Enum.reduce(tests, acc, &maybe_add_integration_test(&2, dir, &1))
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  # When a changed test file uses `@tag :integration` or `@moduletag :integration`,
  # run it explicitly with `--include integration` so edits to integration tests
  # never silently pass with 0 tests executed.
  defp maybe_add_integration_test(plan, dir, rel_test) do
    full = Path.join([__DIR__, dir, rel_test])

    if String.ends_with?(rel_test, "_test.exs") and File.regular?(full) and
         integration_tagged?(full) do
      updated =
        Map.update(plan.integration_tests, dir, [rel_test], fn list ->
          Enum.uniq(list ++ [rel_test])
        end)

      %{plan | integration_tests: updated}
    else
      plan
    end
  end

  defp integration_tagged?(path) do
    case File.read(path) do
      {:ok, content} -> String.contains?(content, ":integration")
      _ -> false
    end
  end

  defp elixir_source_file?("mix.exs"), do: true

  defp elixir_source_file?(file) do
    (String.ends_with?(file, ".ex") or String.ends_with?(file, ".exs")) and
      Enum.any?(["lib/", "test/", "plugins/", "apps/"], &String.starts_with?(file, &1))
  end

  defp changed_files do
    with {:ok, base} <- git_merge_base(),
         {tracked, 0} <-
           System.cmd("git", ["diff", "--name-only", "--no-renames", base],
             cd: __DIR__,
             stderr_to_stdout: true
           ),
         {untracked, 0} <-
           System.cmd("git", ["ls-files", "--others", "--exclude-standard"],
             cd: __DIR__,
             stderr_to_stdout: true
           ) do
      files =
        (String.split(tracked, "\n", trim: true) ++ String.split(untracked, "\n", trim: true))
        |> Enum.uniq()

      {:ok, files}
    else
      _ -> :error
    end
  end

  defp git_merge_base do
    Enum.find_value(["origin/master", "master"], :error, fn ref ->
      case System.cmd("git", ["merge-base", ref, "HEAD"], cd: __DIR__, stderr_to_stdout: true) do
        {out, 0} -> {:ok, String.trim(out)}
        _ -> nil
      end
    end)
  end

  defp project_exists?(dir), do: File.regular?(Path.join([__DIR__, dir, "mix.exs"]))

  defp all_projects, do: projects(__DIR__)

  @doc false
  def projects(root \\ __DIR__) do
    discovered =
      for parent <- ["plugins", "apps"],
          parent_dir = Path.join(root, parent),
          File.dir?(parent_dir),
          name <- Enum.sort(File.ls!(parent_dir)),
          dir = Path.join(parent_dir, name),
          File.regular?(Path.join(dir, "mix.exs")),
          do: Path.relative_to(dir, root)

    base =
      if File.regular?(Path.join(root, "mix.exs")),
        do: ["." | discovered],
        else: discovered

    ordered_projects(MapSet.new(base))
  end

  defp ordered_projects(set) do
    known = Enum.filter(@project_order, &MapSet.member?(set, &1))
    extra = set |> MapSet.difference(MapSet.new(@project_order)) |> Enum.sort()
    known ++ extra
  end

  defp cache_cmd(action, dir, env, target \\ nil) do
    script = Path.join(__DIR__, ".helyx/mix-cache")

    if File.regular?(script) do
      argv =
        if target,
          do: [script, action, dir, env, target],
          else: [script, action, dir, env]

      {out, status} = System.cmd("bash", argv, cd: __DIR__, stderr_to_stdout: true)
      if out != "", do: IO.write(out)

      if status != 0 do
        IO.puts("==> precommit: mix-cache #{action} #{dir} exited #{status} (continuing)")
      end
    end
  end

  defp run(dir, step) do
    [command | argv] = OptionParser.split(step)
    run_argv(dir, command, argv)
  end

  defp run_argv(dir, command, argv) do
    {micros, {output, status}} =
      :timer.tc(fn ->
        System.cmd(command, argv,
          cd: Path.join(__DIR__, dir),
          # A child that inherits MIX_EXS loads this project again and
          # recurses.
          env: [{"MIX_ENV", "test"}, {"MIX_EXS", nil}],
          stderr_to_stdout: true
        )
      end)

    label = Enum.join([command | argv], " ")
    name = "#{dir}: #{label} (#{Float.round(micros / 1_000_000, 1)} s)"
    IO.write(["==> precommit ", name, "\n", output])
    {name, status}
  end
end
