defmodule Helyx.ProductSupervisor.Reloader do
  @moduledoc false
  # Project-level `mix compile` reloader for `Helyx.ProductSupervisor`.
  # Runs Mix inside a bounded OS subprocess under `Helyx.Watchdog` targeting a
  # mutable staging build path (`<build_dir>/stage`, NEVER added to the VM code
  # path). Once compilation, namespace checks, and non-destructive
  # `:code.soft_purge/1` succeed, validated `.beam` files (plus `<app>.app` and
  # a `priv` symlink when present) are published to an isolated active ebin
  # (`<build_dir>/active/lib/<app>/ebin`) and loaded via `:code.atomic_load/1`.
  # Keeping mutable staging separate from active ebin preserves
  # `Application.app_dir/2`, `:code.priv_dir/1`, and post-restart module
  # inventory while guaranteeing that removed modules and rejected builds can
  # never be auto-loaded from disk.

  alias Helyx.Watchdog

  @max_compile_output_bytes 16_384
  @runtime_framework_env "HELYX_RUNTIME_FRAMEWORK_DIR"
  @safe_app_keys [:description, :vsn, :registered, :applications, :included_applications, :mod]
  @inline_compile_script """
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
    {:ok, _modules, _warnings} -> :ok
    {:error, _errors, _warnings} -> System.halt(1)
  end
  """

  @type beam_entry :: {module(), Path.t(), binary(), binary()}
  @type plan :: %{
          changed: [beam_entry()],
          all_entries: [beam_entry()],
          removed: [module()],
          all_hashes: %{module() => binary()},
          staging_ebin: Path.t(),
          active_ebin: Path.t(),
          project_dir: Path.t(),
          app: atom()
        }

  @spec deps_fingerprint(Path.t() | nil) :: binary() | nil
  def deps_fingerprint(nil), do: nil

  def deps_fingerprint(project_dir) when is_binary(project_dir) do
    for file <- ["mix.exs", "mix.lock"] do
      path = Path.join(project_dir, file)

      case File.read(path) do
        {:ok, bytes} -> {file, :crypto.hash(:sha256, bytes)}
        {:error, _} -> {file, :missing}
      end
    end
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
  end

  @spec initial_hashes(atom() | nil, String.t() | nil, Path.t() | nil) :: %{module() => binary()}
  def initial_hashes(nil, _namespace, _build_dir), do: %{}

  def initial_hashes(app, namespace, build_dir) when is_atom(app) do
    from_spec =
      for mod <- Application.spec(app, :modules) || [],
          allowed_module?(mod, namespace),
          {^mod, bin, _file} <- [:code.get_object_code(mod)],
          into: %{} do
        {mod, :crypto.hash(:sha256, bin)}
      end

    Map.merge(active_hashes(app, namespace, build_dir), from_spec)
  end

  defp active_hashes(app, namespace, build_dir) when is_binary(build_dir) do
    act_ebin = Path.expand(active_ebin(build_dir, app))

    with true <- path_active?(act_ebin),
         {:ok, entries} <- read_ebin_beams(act_ebin) do
      for {mod, _path, _bin, hash} <- entries,
          allowed_module?(mod, namespace),
          into: %{},
          do: {mod, hash}
    else
      _ -> %{}
    end
  end

  defp active_hashes(_app, _namespace, _build_dir), do: %{}

  defp path_active?(expanded_ebin) do
    Enum.any?(:code.get_path(), fn dir ->
      Path.expand(List.to_string(dir)) == expanded_ebin
    end)
  end

  @spec normalize_namespace(atom() | String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, term()}
  def normalize_namespace(nil), do: {:ok, nil}

  def normalize_namespace(ns) when is_atom(ns) do
    name = Atom.to_string(ns)

    if String.starts_with?(name, "Elixir.") and not forbidden_helyx_name?(name),
      do: {:ok, name},
      else: {:error, {:invalid_namespace, ns}}
  end

  def normalize_namespace(ns) when is_binary(ns) and ns != "" do
    full = if String.starts_with?(ns, "Elixir."), do: ns, else: "Elixir." <> ns

    if forbidden_helyx_name?(full),
      do: {:error, {:invalid_namespace, ns}},
      else: {:ok, full}
  end

  def normalize_namespace(other), do: {:error, {:invalid_namespace, other}}

  @type compiler :: Path.t() | {:elixirc, Path.t(), Path.t()}

  @spec resolve_compiler(:auto | nil | Path.t() | {:elixirc, Path.t(), Path.t()}) ::
          {:ok, compiler()} | {:error, :compiler_unavailable}
  def resolve_compiler(nil), do: {:error, :compiler_unavailable}

  def resolve_compiler(:auto) do
    case runtime_framework_dir() do
      {:ok, framework_dir} ->
        with :ok <- Watchdog.check(),
             exe when is_binary(exe) <- System.find_executable("elixirc") do
          {:ok, {:elixirc, exe, framework_dir}}
        else
          _other -> {:error, :compiler_unavailable}
        end

      :none ->
        with :ok <- Watchdog.check(),
             exe when is_binary(exe) <- System.find_executable("mix") do
          {:ok, exe}
        else
          _other -> {:error, :compiler_unavailable}
        end
    end
  end

  def resolve_compiler({:elixirc, exe, framework_dir})
      when is_binary(exe) and exe != "" and is_binary(framework_dir) and framework_dir != "" do
    with :ok <- Watchdog.check(),
         true <- File.regular?(exe),
         true <- File.dir?(Path.join(framework_dir, "lib")) do
      {:ok, {:elixirc, exe, framework_dir}}
    else
      _other -> {:error, :compiler_unavailable}
    end
  end

  def resolve_compiler(exe) when is_binary(exe) and exe != "" do
    with :ok <- Watchdog.check(),
         true <- File.regular?(exe) do
      {:ok, exe}
    else
      _other -> {:error, :compiler_unavailable}
    end
  end

  def resolve_compiler(_other), do: {:error, :compiler_unavailable}

  defp runtime_framework_dir do
    case System.get_env(@runtime_framework_env) do
      dir when is_binary(dir) and dir != "" ->
        expanded = Path.expand(dir)
        if File.dir?(Path.join(expanded, "lib")), do: {:ok, expanded}, else: :none

      _ ->
        :none
    end
  end

  @doc "Compiles the project into mutable `<build_dir>/stage` and returns the validated load plan."
  @spec compile_and_plan(map()) :: {:ok, plan()} | {:error, term()}
  def compile_and_plan(%{compiler: nil}), do: {:error, :compiler_unavailable}
  def compile_and_plan(%{project_dir: nil}), do: {:error, :reload_not_configured}
  def compile_and_plan(%{app: nil}), do: {:error, :reload_not_configured}

  def compile_and_plan(cfg) do
    stage_dir = stage_dir(cfg.build_dir)
    stage_ebin = ebin_dir(stage_dir, cfg.app)
    act_ebin = active_ebin(cfg.build_dir, cfg.app)

    with {:ok, compiler} <- resolve_compiler(cfg.compiler),
         :ok <- check_deps_unchanged(cfg.project_dir, cfg.deps_fingerprint),
         :ok <- run_compile(compiler, cfg, stage_dir, stage_ebin),
         {:ok, entries} <- read_ebin_beams(stage_ebin),
         :ok <- check_namespaces(entries, cfg.namespace) do
      {:ok,
       build_plan(entries, cfg.module_hashes, stage_ebin, act_ebin, cfg.project_dir, cfg.app)}
    end
  end

  @doc "Checks live session resource owners and `:code.soft_purge/1` non-destructively (never hard-purges)."
  @spec check_soft_purge(plan(), Helyx.Core.name() | nil) :: :ok | {:error, {:busy, [module()]}}
  def check_soft_purge(%{changed: changed, removed: removed}, core \\ nil) do
    mods = Enum.uniq(Enum.map(changed, &elem(&1, 0)) ++ removed)
    in_use = busy_session_modules(core, mods)

    busy =
      Enum.filter(mods, fn mod ->
        MapSet.member?(in_use, mod) or
          (:code.is_loaded(mod) != false and not :code.soft_purge(mod))
      end)

    if busy == [], do: :ok, else: {:error, {:busy, busy}}
  end

  defp busy_session_modules(nil, _mods), do: MapSet.new()
  defp busy_session_modules(_core, []), do: MapSet.new()

  defp busy_session_modules(core, mods) do
    mods_set = MapSet.new(mods)

    Enum.reduce(live_session_pids(core), MapSet.new(), fn pid, acc ->
      MapSet.union(acc, session_busy_modules(pid, mods_set))
    end)
  end

  defp live_session_pids(core) do
    reg = Helyx.Core.sessions_registry(core)
    Registry.select(reg, [{{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [:"$2"]}])
  rescue
    ArgumentError -> []
  end

  defp session_busy_modules(pid, mods_set) do
    pid
    |> GenServer.call(:active_modules, 1_000)
    |> MapSet.intersection(mods_set)
  catch
    :exit, {:timeout, _} -> mods_set
    :exit, _other -> MapSet.new()
  end

  @doc "Atomically loads changed beams, publishes validated beams into active ebin, switches app code path, and unloads removed modules."
  @spec apply_plan(plan()) :: {:ok, [module()], [module()]} | {:error, term()}
  def apply_plan(%{changed: changed, removed: removed} = plan) do
    load_batch = build_load_batch(changed, plan.active_ebin)

    with :ok <- atomic_load(load_batch) do
      case publish_active_app(plan) do
        :ok ->
          switch_app_code_path(plan)
          unloaded = unload_removed(removed)
          {:ok, Enum.map(changed, &elem(&1, 0)), unloaded}

        {:error, reason} ->
          {:error, {:publish_after_load_failed, reason}}
      end
    end
  end

  defp build_load_batch(changed, active_ebin) do
    for {mod, _stage_path, bin, _hash} <- changed do
      active_path = Path.join(active_ebin, Atom.to_string(mod) <> ".beam")
      {mod, String.to_charlist(active_path), bin}
    end
  end

  defp atomic_load([]), do: :ok

  defp atomic_load(batch) do
    case :code.atomic_load(batch) do
      :ok -> :ok
      {:error, reason} -> {:error, {:atomic_load_failed, reason}}
    end
  end

  # Mirror ONLY validated `.beam` files (and `<app>.app` + `priv` symlink) into
  # `<build_dir>/active/lib/<app>/`, deleting stale `.beam` files for removed modules.
  defp publish_active_app(%{
         all_entries: entries,
         staging_ebin: stage_ebin,
         active_ebin: act_ebin,
         project_dir: project_dir,
         app: app
       }) do
    with :ok <- File.mkdir_p(act_ebin),
         :ok <- write_active_beams(entries, act_ebin),
         :ok <- prune_active_beams(entries, act_ebin),
         :ok <- copy_app_file(stage_ebin, act_ebin, app),
         :ok <- sync_priv_link(project_dir, Path.dirname(act_ebin)) do
      :ok
    else
      {:error, reason} -> {:error, {:active_ebin_failed, reason}}
    end
  end

  defp write_active_beams(entries, act_ebin) do
    Enum.reduce_while(entries, :ok, fn {mod, _path, bin, _hash}, :ok ->
      dest = Path.join(act_ebin, Atom.to_string(mod) <> ".beam")

      case write_atomic(dest, bin) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp prune_active_beams(entries, act_ebin) do
    keep = MapSet.new(entries, fn {mod, _, _, _} -> Atom.to_string(mod) <> ".beam" end)

    case File.ls(act_ebin) do
      {:ok, files} ->
        for file <- files,
            String.ends_with?(file, ".beam"),
            not MapSet.member?(keep, file) do
          _ = File.rm(Path.join(act_ebin, file))
        end

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp copy_app_file(stage_ebin, act_ebin, app) do
    app_file = Atom.to_string(app) <> ".app"
    src = Path.join(stage_ebin, app_file)

    case File.read(src) do
      {:ok, bytes} -> write_atomic(Path.join(act_ebin, app_file), bytes)
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_priv_link(project_dir, active_app_dir) do
    src_priv = Path.join(project_dir, "priv")
    dest_priv = Path.join(active_app_dir, "priv")

    if File.dir?(src_priv) do
      case File.read_link(dest_priv) do
        {:ok, ^src_priv} ->
          :ok

        {:ok, _other} ->
          _ = File.rm(dest_priv)
          File.ln_s(src_priv, dest_priv)

        {:error, :enoent} ->
          File.ln_s(src_priv, dest_priv)

        {:error, _} ->
          :ok
      end
    else
      _ = File.rm(dest_priv)
      :ok
    end
  end

  defp write_atomic(dest, bin) do
    tmp = "#{dest}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.write(tmp, bin, [:binary]),
         :ok <- File.rename(tmp, dest) do
      :ok
    else
      {:error, _} = err ->
        _ = File.rm(tmp)
        err
    end
  end

  # Remove stale app ebin paths (and never allow `stage` on code path) and add
  # the immutable validated `active_ebin` so `Application.app_dir/2` works while
  # removed modules and rejected staging builds stay unloadable.
  defp switch_app_code_path(%{
         staging_ebin: stage_ebin,
         active_ebin: act_ebin,
         app: app,
         removed: removed
       }) do
    app_suffix = Path.join(["lib", Atom.to_string(app), "ebin"])
    stage_expanded = Path.expand(stage_ebin)
    active_expanded = Path.expand(act_ebin)

    old_ebins =
      removed
      |> Enum.map(&module_ebin/1)
      |> Enum.reject(&is_nil/1)

    matching_paths =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.filter(fn dir ->
        expanded = Path.expand(dir)

        expanded != active_expanded and
          (expanded == stage_expanded or String.ends_with?(expanded, app_suffix))
      end)

    for dir <- Enum.uniq(old_ebins ++ matching_paths), Path.expand(dir) != active_expanded do
      _ = :code.del_path(String.to_charlist(dir))
    end

    _ = :code.add_patha(String.to_charlist(active_expanded))
    :ok
  end

  defp module_ebin(mod) do
    case :code.which(mod) do
      path when is_list(path) -> path |> List.to_string() |> Path.dirname()
      _other -> nil
    end
  end

  defp unload_removed(mods) do
    Enum.filter(mods, fn mod ->
      if :code.is_loaded(mod) != false do
        :code.delete(mod)
        # Non-destructive cleanup only; never call :code.purge/1.
        _ = :code.soft_purge(mod)
        true
      else
        false
      end
    end)
  end

  defp check_deps_unchanged(project_dir, baseline) do
    if deps_fingerprint(project_dir) == baseline,
      do: :ok,
      else: {:error, :deps_changed}
  end

  defp stage_dir(build_dir), do: Path.join(build_dir, "stage")
  defp active_ebin(build_dir, app), do: ebin_dir(Path.join(build_dir, "active"), app)
  defp ebin_dir(root, app), do: Path.join([root, "lib", Atom.to_string(app), "ebin"])

  defp run_compile({:elixirc, elixirc_exe, framework_dir}, cfg, _stage_dir, stage_ebin) do
    run_elixirc_compile(elixirc_exe, framework_dir, cfg, stage_ebin)
  end

  defp run_compile(mix_exe, cfg, stage_dir, stage_ebin) when is_binary(mix_exe) do
    run_mix_compile(mix_exe, cfg, stage_dir, stage_ebin)
  end

  # Fast zero-Mix compilation against the prebuilt framework runtime (`ERL_LIBS`).
  # Cleans the app's staging ebin on every run so deleted/renamed modules never linger.
  defp run_elixirc_compile(elixirc_exe, framework_dir, cfg, stage_ebin) do
    current_sources = source_hashes(cfg.project_dir)
    source_files = current_sources |> Map.keys() |> Enum.sort()

    if source_files == [] do
      {:error, {:compile_failed, :no_source_files}}
    else
      do_elixirc_compile(
        elixirc_exe,
        framework_dir,
        cfg,
        stage_ebin,
        current_sources,
        source_files
      )
    end
  end

  defp do_elixirc_compile(
         elixirc_exe,
         framework_dir,
         cfg,
         stage_ebin,
         current_sources,
         source_files
       ) do
    # Clear `stage_ebin` and any stale `.mix` manifest (preserving the sibling
    # `priv` symlink) so switching between Mix and Runtime modes never leaves a
    # stale manifest while compile-time `Application.app_dir(app, "priv/...")`
    # paths remain valid across failed reloads.
    _ = File.rm_rf(stage_ebin)
    _ = File.rm_rf(Path.join(Path.dirname(stage_ebin), ".mix"))

    with :ok <- File.mkdir_p(stage_ebin),
         :ok <- sync_priv_link(cfg.project_dir, Path.dirname(stage_ebin)),
         :ok <- write_runtime_app_spec(stage_ebin, cfg.app, []) do
      env = [{"ERL_LIBS", Path.join(framework_dir, "lib")}]

      argv =
        elixirc_compile_argv(
          elixirc_exe,
          framework_dir,
          cfg.project_dir,
          stage_ebin,
          source_files
        )

      case Watchdog.run(argv, cfg.project_dir, cfg.compile_timeout_ms,
             hold: false,
             env: env,
             keep: {:tail, @max_compile_output_bytes}
           ) do
        {:ok, _output, 0} ->
          finish_elixirc_compile(cfg, stage_ebin, current_sources)

        {:ok, output, status} ->
          _ = File.rm_rf(stage_ebin)
          {:error, {:compile_failed, status, String.trim(output)}}

        {:timeout, output} ->
          _ = File.rm_rf(stage_ebin)
          {:error, {:compile_timeout, String.trim(output)}}

        {:error, reason} ->
          _ = File.rm_rf(stage_ebin)
          {:error, {:compile_failed, reason}}
      end
    end
  end

  defp finish_elixirc_compile(cfg, stage_ebin, current_sources) do
    case verify_inputs_stable(cfg, current_sources) do
      :ok ->
        write_runtime_app_file(stage_ebin, cfg.app)

      {:error, _} = err ->
        _ = File.rm_rf(stage_ebin)
        err
    end
  end

  defp elixirc_compile_argv(elixirc_exe, framework_dir, project_dir, stage_ebin, source_files) do
    elixir_exe = Path.join(Path.dirname(elixirc_exe), "elixir")
    compile_exs = Path.join(Path.dirname(framework_dir), "compile.exs")

    cond do
      File.regular?(elixir_exe) and File.regular?(compile_exs) ->
        [elixir_exe, compile_exs, project_dir, stage_ebin | source_files]

      File.regular?(elixir_exe) ->
        [elixir_exe, "-e", @inline_compile_script, "--", project_dir, stage_ebin | source_files]

      true ->
        [elixirc_exe, "--ignore-module-conflict", "-o", stage_ebin | source_files]
    end
  end

  defp write_runtime_app_file(stage_ebin, app) do
    with {:ok, entries} <- read_ebin_beams(stage_ebin) do
      write_runtime_app_spec(stage_ebin, app, Enum.map(entries, &elem(&1, 0)))
    end
  end

  # Strip `:env` so live runtime.exs secrets are never persisted into `<app>.app`.
  defp write_runtime_app_spec(stage_ebin, app, mods) do
    base =
      case :application.get_all_key(app) do
        {:ok, props} ->
          Keyword.take(props, @safe_app_keys)

        :undefined ->
          [
            description: Atom.to_charlist(app),
            vsn: ~c"0.1.0",
            applications: [:kernel, :stdlib, :elixir]
          ]
      end

    props = Keyword.put(base, :modules, mods)
    content = :io_lib.format("~tp.~n", [{:application, app, props}]) |> IO.iodata_to_binary()
    write_atomic(Path.join(stage_ebin, "#{app}.app"), content)
  end

  # Run a full `mix compile` on a cold staging path OR whenever the staging
  # dependency fingerprint differs from the current `mix.exs`/`mix.lock`
  # fingerprint (e.g. after adding a dep and restarting the server), then skip
  # dep checks on warm incremental reloads once the fingerprint matches.
  defp run_mix_compile(mix_exe, cfg, stage_dir, stage_ebin) do
    env = [
      {"MIX_BUILD_PATH", stage_dir},
      {"MIX_ENV", cfg.mix_env}
    ]

    fp_file = Path.join(stage_dir, ".helyx_deps_fingerprint")
    src_file = Path.join(stage_dir, ".helyx_source_hashes")
    current_fp = Base.encode16(cfg.deps_fingerprint, case: :lower)
    warm? = File.dir?(stage_ebin) and File.read(fp_file) == {:ok, current_fp}
    current_sources = source_hashes(cfg.project_dir)

    if warm? and same_mtime_content_changed?(src_file, current_sources) do
      clear_stage_app_output(stage_dir, cfg.app)
    end

    argv =
      if warm?,
        do: [mix_exe, "compile", "--no-deps-check"],
        else: [mix_exe, "compile"]

    case Watchdog.run(argv, cfg.project_dir, cfg.compile_timeout_ms,
           hold: false,
           env: env,
           keep: {:tail, @max_compile_output_bytes}
         ) do
      {:ok, _output, 0} ->
        finish_compile(cfg, stage_dir, fp_file, current_fp, src_file, current_sources)

      {:ok, output, status} ->
        {:error, {:compile_failed, status, String.trim(output)}}

      {:timeout, output} ->
        {:error, {:compile_timeout, String.trim(output)}}

      {:error, reason} ->
        {:error, {:compile_failed, reason}}
    end
  end

  defp finish_compile(cfg, stage_dir, fp_file, current_fp, src_file, current_sources) do
    case verify_inputs_stable(cfg, current_sources) do
      :ok ->
        _ = File.write(fp_file, current_fp)
        _ = write_source_hashes(src_file, current_sources)
        :ok

      {:error, _} = err ->
        _ = File.rm(src_file)
        clear_stage_app_output(stage_dir, cfg.app)
        err
    end
  end

  defp verify_inputs_stable(cfg, before_sources) do
    cond do
      deps_fingerprint(cfg.project_dir) != cfg.deps_fingerprint ->
        {:error, :deps_changed}

      source_hashes(cfg.project_dir) != before_sources ->
        {:error, :sources_changed}

      true ->
        :ok
    end
  end

  # Hash lib/**/*.ex alongside {mtime_sec, size} so equal-size edits within the same
  # 1-second filesystem timestamp still trigger app recompilation without touching source files.
  defp source_hashes(project_dir) do
    project_dir
    |> Path.join("lib/**/*.ex")
    |> Path.wildcard()
    |> Enum.reduce(%{}, fn path, acc ->
      with {:ok, %File.Stat{mtime: mtime, size: size}} <- File.stat(path, time: :posix),
           {:ok, bin} <- File.read(path) do
        rel = Path.relative_to(path, project_dir)
        Map.put(acc, rel, {mtime, size, :crypto.hash(:sha256, bin)})
      else
        _ -> acc
      end
    end)
  end

  defp same_mtime_content_changed?(src_file, current_sources) do
    case read_source_hashes(src_file) do
      {:ok, prev_sources} ->
        Enum.any?(current_sources, fn {rel, {mtime, size, sha}} ->
          match?({^mtime, ^size, prev_sha} when prev_sha != sha, Map.get(prev_sources, rel))
        end)

      :error ->
        true
    end
  end

  defp read_source_hashes(src_file) do
    with {:ok, bin} <- File.read(src_file),
         map when is_map(map) <- :erlang.binary_to_term(bin, [:safe]) do
      {:ok, map}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp write_source_hashes(src_file, sources) do
    write_atomic(src_file, :erlang.term_to_binary(sources))
  end

  # Remove the product app's staging build dir (keeping compiled deps intact) so
  # renamed or deleted modules never leave orphaned .beam files behind.
  defp clear_stage_app_output(stage_dir, app) do
    _ = File.rm_rf(Path.join([stage_dir, "lib", Atom.to_string(app)]))
    :ok
  end

  defp read_ebin_beams(ebin) do
    case File.ls(ebin) do
      {:ok, files} ->
        beams = files |> Enum.filter(&String.ends_with?(&1, ".beam")) |> Enum.sort()
        read_beam_files(ebin, beams, [])

      {:error, reason} ->
        {:error, {:ebin_unreadable, ebin, reason}}
    end
  end

  defp read_beam_files(_ebin, [], acc), do: {:ok, Enum.reverse(acc)}

  defp read_beam_files(ebin, [file | rest], acc) do
    path = Path.join(ebin, file)

    with {:ok, bin} <- File.read(path),
         {:ok, {mod, _chunks}} <- :beam_lib.chunks(bin, []) do
      hash = :crypto.hash(:sha256, bin)
      read_beam_files(ebin, rest, [{mod, path, bin, hash} | acc])
    else
      {:error, reason} -> {:error, {:beam_read_failed, path, reason}}
      {:error, :beam_lib, reason} -> {:error, {:beam_read_failed, path, reason}}
    end
  end

  defp check_namespaces(entries, namespace) do
    bad =
      for {mod, _path, _bin, _hash} <- entries,
          not allowed_module?(mod, namespace),
          do: mod

    if bad == [], do: :ok, else: {:error, {:forbidden_namespace, bad}}
  end

  defp allowed_module?(mod, namespace) when is_atom(mod) do
    name = Atom.to_string(mod)
    not forbidden_helyx_name?(name) and matches_namespace?(name, namespace)
  end

  defp forbidden_helyx_name?("Elixir.Helyx"), do: true
  defp forbidden_helyx_name?("Elixir.Helyx." <> _), do: true
  defp forbidden_helyx_name?(_name), do: false

  defp matches_namespace?(_name, nil), do: true
  defp matches_namespace?(name, ns), do: name == ns or String.starts_with?(name, ns <> ".")

  defp build_plan(entries, prev_hashes, stage_ebin, act_ebin, project_dir, app) do
    all_hashes = Map.new(entries, fn {mod, _path, _bin, hash} -> {mod, hash} end)

    changed =
      Enum.filter(entries, fn {mod, _path, bin, hash} ->
        Map.get(prev_hashes, mod) != hash or
          :code.is_loaded(mod) == false or
          loaded_md5(mod) != beam_md5(bin)
      end)

    removed =
      prev_hashes
      |> Map.keys()
      |> Enum.reject(&Map.has_key?(all_hashes, &1))
      |> Enum.sort()

    %{
      changed: changed,
      all_entries: entries,
      removed: removed,
      all_hashes: all_hashes,
      staging_ebin: stage_ebin,
      active_ebin: act_ebin,
      project_dir: project_dir,
      app: app
    }
  end

  defp loaded_md5(mod) do
    mod.module_info(:md5)
  rescue
    _ -> nil
  end

  defp beam_md5(bin) do
    case :beam_lib.md5(bin) do
      {:ok, {_mod, md5}} -> md5
      _ -> nil
    end
  end
end
