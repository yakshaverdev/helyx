defmodule HelyxCLI.Dev do
  @moduledoc false
  # Zero-ceremony local development runner (`helyx dev`):
  #
  #   1. Verifies the current directory is a Helyx product and checks `mix`
  #      (with actionable `mise` / Elixir install hints).
  #   2. Checks dependency readiness (`mix deps.loadpaths --no-compile`) and runs
  #      `mix deps.get` automatically when dependencies are missing or stale.
  #   3. Starts `mix run --no-halt` (or attaches to an already-running server
  #      after verifying matching `app`, `can_reload`, and `source_dir`) with
  #      Burrito env/PATH scrubbing, `+Bi`, and a process-group parent-PID guard.
  #   4. Downloads/caches the version-matched bare Helyx Desktop shell
  #      asynchronously without blocking signals or the file watcher, then
  #      launches it targeting `--data-dir <dir>`.
  #   5. Runs a zero-dependency polling file watcher (`lib/**/*.ex` -> server,
  #      `clients/desktop/**` -> ui, both -> all) with clean teardown.

  alias HelyxCLI.{CodeBridge, ControlClient, DesktopRuntime, ServerRuntime, Toolchain}

  @default_poll_ms 500
  @default_debounce_ms 150
  @default_boot_inactivity_ms 180_000
  @liveness_poll_every 10
  @max_liveness_failures 3
  @max_hashed_file_bytes 256 * 1024
  @ui_extensions MapSet.new(~w(.ts .tsx .js .jsx .css .svg .png .woff2))
  @hashed_extensions MapSet.new(~w(.ex .exs .lock .ts .tsx .js .jsx .css .svg))

  @usage """
  Usage:
    helyx dev [options]

  Options:
    --public               Enable pinned TLS public listener on LAN for mobile/remote pairing
    --public-address ADDR  Explicit advertised host:port or [ipv6]:port (implies --public)
    --public-port PORT     Override local public TLS bind port 1..65535 (implies --public)
    --no-desktop           Run the server and file watcher without opening Desktop
    --dir DIR              Product project directory (default: current directory)
    --data-dir DIR         Override product data directory (default: ~/.helyx/products/<app>)
    --desktop-tag TAG      Override Desktop release tag (e.g. v0.2.0 or desktop-v0.1.0)
    --desktop-app PATH     Use a local Helyx.app bundle or helyx-desktop binary
    --runtime-tag TAG      Override server runtime release tag (e.g. v0.2.0)
    --runtime-dir PATH     Use a local unpacked Helyx server runtime directory
    --help                 Show this help
  """

  @doc "Runs `helyx dev` and returns a CLI exit code."
  @spec run([String.t()], keyword()) :: non_neg_integer()
  def run(argv, opts \\ []) do
    write = Keyword.get(opts, :write, &IO.puts/1)
    write_err = Keyword.get(opts, :write_err, &IO.puts(:stderr, &1))

    if "--help" in argv or "-h" in argv do
      write.(String.trim_trailing(@usage))
      0
    else
      case parse_args(argv) do
        {:ok, flags} ->
          execute(flags, opts, write, write_err)

        {:error, reason} ->
          write_err.("error: #{reason}")
          1
      end
    end
  end

  @doc "Checks whether `mix` is reachable and satisfies `.tool-versions` / `mix.exs`."
  @spec check_mix_toolchain(keyword()) :: {:ok, Path.t()} | {:error, String.t()}
  def check_mix_toolchain(opts \\ []) do
    with {:ok, %{mix: mix}} <- Toolchain.resolve_mix(Keyword.get(opts, :project_dir), opts) do
      {:ok, mix}
    end
  end

  @doc "Takes a snapshot of watched source files under `project_dir` (`%{rel_path => fingerprint}`)."
  @spec snapshot_files(Path.t()) :: %{String.t() => term()}
  def snapshot_files(project_dir) do
    lib_files = walk_files(Path.join(project_dir, "lib"), "lib", &elixir_file?/1)

    ui_files =
      walk_files(Path.join(project_dir, "clients/desktop"), "clients/desktop", &ui_file?/1)

    dep_files =
      for name <- ["mix.exs", "mix.lock"],
          full = Path.join(project_dir, name),
          fp = file_fingerprint(full),
          into: %{} do
        {name, fp}
      end

    lib_files |> Map.merge(ui_files) |> Map.merge(dep_files)
  end

  @doc "Classifies changed paths between two `snapshot_files/1` maps into a reload scope."
  @spec classify_changes(map(), map()) :: :none | :ui | :server | :all | :deps_changed
  def classify_changes(old_snap, new_snap) do
    changed =
      MapSet.union(MapSet.new(Map.keys(old_snap)), MapSet.new(Map.keys(new_snap)))
      |> Enum.filter(fn key -> Map.get(old_snap, key) != Map.get(new_snap, key) end)

    cond do
      changed == [] ->
        :none

      Enum.any?(changed, &(&1 in ["mix.exs", "mix.lock"])) ->
        :deps_changed

      true ->
        has_server? = Enum.any?(changed, &String.starts_with?(&1, "lib/"))
        has_ui? = Enum.any?(changed, &String.starts_with?(&1, "clients/desktop/"))

        case {has_server?, has_ui?} do
          {true, true} -> :all
          {true, false} -> :server
          {false, true} -> :ui
          {false, false} -> :none
        end
    end
  end

  @doc false
  @spec consume_lines(binary(), binary()) :: {[String.t()], binary()}
  def consume_lines(buf, chunk) when is_binary(buf) and is_binary(chunk) do
    combined = buf <> chunk
    parts = String.split(combined, "\n")

    case Enum.reverse(parts) do
      [trailing | rev_lines] ->
        lines =
          rev_lines
          |> Enum.reverse()
          |> Enum.map(fn line ->
            line |> String.trim_trailing("\r") |> String.replace_invalid()
          end)

        {lines, trailing}

      [] ->
        {[], ""}
    end
  end

  # Main orchestration

  defp execute(flags, opts, write, write_err) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    project_dir = Path.expand(flags.dir || Keyword.get_lazy(opts, :cwd, &File.cwd!/0))

    with {:ok, manifest} <- read_project_manifest(project_dir),
         data_dir <- resolve_data_dir(flags.data_dir, manifest.app, get_env, opts),
         {:ok, mode} <- probe_existing_server(data_dir, project_dir, manifest, opts) do
      case mode do
        {:attached, verified_server} ->
          attach_or_reject_public(
            project_dir,
            manifest,
            data_dir,
            verified_server,
            flags,
            opts,
            write,
            write_err
          )

        :start ->
          run_managed(project_dir, manifest, data_dir, flags, opts, write, write_err)
      end
    else
      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp attach_or_reject_public(
         project_dir,
         manifest,
         data_dir,
         verified_server,
         flags,
         opts,
         write,
         write_err
       ) do
    cond do
      public_requested?(flags) ->
        write_err.(
          "error: cannot apply --public to an already-running server (#{data_dir}); stop it first and re-run with --public"
        )

        1

      flags.public == false ->
        write_err.(
          "error: cannot apply --no-public to an already-running server (#{data_dir}); stop it first and re-run with --no-public"
        )

        1

      true ->
        write.("#{manifest.name} is already running (#{data_dir}); attaching watcher...")

        run_attached(%{
          project_dir: project_dir,
          manifest: manifest,
          data_dir: data_dir,
          verified_server: verified_server,
          flags: flags,
          opts: opts,
          write: write,
          write_err: write_err
        })
    end
  end

  defp run_managed(project_dir, manifest, data_dir, flags, opts, write, write_err) do
    # Capture source baseline BEFORE compilation or deps.get so edits saved
    # during startup are picked up on the first poll, then in Mix mode refresh
    # only `mix.lock` after prepare_server_launch so `mix deps.get` creating
    # mix.lock never masks source/`mix.exs` edits or triggers a false `:deps_changed`.
    early_snap = snapshot_files(project_dir)

    case prepare_server_launch(project_dir, manifest, flags, opts, write) do
      {:ok, launch} ->
        initial_snap = refresh_mix_lock_snapshot(early_snap, project_dir, launch)
        desktop_worker = maybe_start_desktop_worker(flags, opts, write)
        warn_if_server_lacks_public_listener(project_dir, manifest, flags, write_err)
        write.("Starting #{manifest.name} server (#{data_dir})...")
        server_port = spawn_server(project_dir, manifest, launch, data_dir, flags, opts)
        sig_handle = install_signal_handler(self())

        try do
          case wait_for_server_ready(
                 server_port,
                 desktop_worker,
                 data_dir,
                 project_dir,
                 manifest,
                 opts,
                 write
               ) do
            {:ok, desktop_state, line_buf, verified_server} ->
              write.("#{manifest.name} server is ready.")

              enter_watch_loop(%{
                project_dir: project_dir,
                manifest: manifest,
                data_dir: data_dir,
                server_port: server_port,
                verified_server: verified_server,
                desktop_state: desktop_state,
                initial_snap: initial_snap,
                line_buf: line_buf,
                opts: opts,
                write: write,
                write_err: write_err
              })

            {:error, :interrupted, desktop_state} ->
              write.("\nStopping #{manifest.name}...")
              cancel_desktop_worker(desktop_state)
              0

            {:error, reason, desktop_state} ->
              cancel_desktop_worker(desktop_state)
              write_err.("error: #{reason}")
              1
          end
        after
          stop_port(server_port)
          remove_signal_handler(sig_handle)
        end

      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp prepare_server_launch(project_dir, manifest, flags, opts, write) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    explicit_runtime? = explicit_runtime?(flags, get_env)
    has_deps_dir? = File.dir?(Path.join(project_dir, "deps"))
    runtime_opts = build_runtime_opts(flags, opts, write)

    cond do
      # Explicit --runtime-dir / --runtime-tag: resolve and classify against that
      # runtime's manifest.json versions directly (never pre-reject using CLI defaults).
      explicit_runtime? ->
        compile_for_runtime(runtime_opts, project_dir, manifest, opts, write)

      not has_deps_dir? and ServerRuntime.product_uses_only_framework_deps?(project_dir) ->
        prepare_runtime_or_host_mix(runtime_opts, project_dir, manifest, opts, write)

      true ->
        prepare_mix_or_bundled(project_dir, runtime_opts, opts, write)
    end
  end

  # In Mix mode, `mix deps.get` may create or update `mix.lock` during startup;
  # refresh only `mix.lock` so source and `mix.exs` edits made during startup
  # are still observed. In Runtime mode, preserve the full early baseline.
  defp refresh_mix_lock_snapshot(snap, project_dir, {:mix, _mix, _env}) do
    case file_fingerprint(Path.join(project_dir, "mix.lock")) do
      nil -> Map.delete(snap, "mix.lock")
      fp -> Map.put(snap, "mix.lock", fp)
    end
  end

  defp refresh_mix_lock_snapshot(snap, _project_dir, {:runtime, _runtime, _ebin}), do: snap

  defp explicit_runtime?(flags, get_env) do
    Enum.any?(
      [
        flags.runtime_dir,
        flags.runtime_tag,
        get_env.("HELYX_RUNTIME_DIR"),
        get_env.("HELYX_RUNTIME_TAG")
      ],
      &(non_empty(&1) != nil)
    )
  end

  defp build_runtime_opts(flags, opts, write) do
    opts
    |> Keyword.take([
      :get_env,
      :cache_dir,
      :url_base,
      :download,
      :os_type,
      :arch,
      :run_cmd,
      :find_executable,
      :verify_runtime,
      :compile_timeout_ms,
      :probe_timeout_ms
    ])
    |> Keyword.merge(
      runtime_dir: flags.runtime_dir,
      runtime_tag: flags.runtime_tag,
      write: write
    )
  end

  defp prepare_mix_or_bundled(project_dir, runtime_opts, opts, write) do
    with {:ok, %{mix: mix_exe, env: toolchain_env}} <-
           resolve_mix_or_bundled(project_dir, runtime_opts, opts),
         :ok <- ensure_deps_ready(project_dir, mix_exe, toolchain_env, opts, write) do
      {:ok, {:mix, mix_exe, toolchain_env}}
    end
  end

  defp compile_for_runtime(runtime_opts, project_dir, manifest, opts, write) do
    with {:ok, runtime} <- ensure_verified_runtime(runtime_opts, opts) do
      if ServerRuntime.product_uses_only_framework_deps?(project_dir, runtime) do
        launch_runtime_compile(runtime, project_dir, manifest, opts, write)
      else
        run_bundled_mix_for_runtime(runtime, project_dir, opts, write)
      end
    end
  end

  defp prepare_runtime_or_host_mix(runtime_opts, project_dir, manifest, opts, write) do
    case ensure_verified_runtime(runtime_opts, opts) do
      {:ok, runtime} ->
        launch_verified_runtime(runtime, runtime_opts, project_dir, manifest, opts, write)

      {:error, rt_err} ->
        fallback_to_host_mix(project_dir, rt_err, opts, write)
    end
  end

  defp launch_verified_runtime(runtime, runtime_opts, project_dir, manifest, opts, write) do
    if ServerRuntime.product_uses_only_framework_deps?(project_dir, runtime) do
      launch_runtime_compile(runtime, project_dir, manifest, opts, write)
    else
      prepare_mix_or_bundled(project_dir, runtime_opts, opts, write)
    end
  end

  defp launch_runtime_compile(runtime, project_dir, manifest, opts, write) do
    write.("Compiling #{manifest.name}...")

    with {:ok, ebin} <- ServerRuntime.compile_product(runtime, project_dir, manifest, opts) do
      {:ok, {:runtime, runtime, ebin}}
    end
  end

  defp run_bundled_mix_for_runtime(runtime, project_dir, opts, write) do
    %{mix: mix_exe, env: toolchain_env} = ServerRuntime.bundled_mix_toolchain(runtime, opts)

    with :ok <- ensure_deps_ready(project_dir, mix_exe, toolchain_env, opts, write) do
      {:ok, {:mix, mix_exe, toolchain_env}}
    end
  end

  defp ensure_verified_runtime(runtime_opts, opts) do
    with {:ok, runtime} <- ServerRuntime.ensure_installed(runtime_opts),
         :ok <- ServerRuntime.verify_executable(runtime, opts) do
      {:ok, runtime}
    end
  end

  defp fallback_to_host_mix(project_dir, rt_err, opts, write) do
    case Toolchain.resolve_mix(project_dir, opts) do
      {:ok, %{mix: mix_exe, env: toolchain_env}} ->
        write.("Prebuilt runtime unavailable (#{rt_err}); falling back to local `mix`.")

        with :ok <- ensure_deps_ready(project_dir, mix_exe, toolchain_env, opts, write) do
          {:ok, {:mix, mix_exe, toolchain_env}}
        end

      {:error, mix_err} ->
        {:error, "#{rt_err}\n\nFallback to local `mix` also failed:\n#{mix_err}"}
    end
  end

  defp resolve_mix_or_bundled(project_dir, runtime_opts, opts) do
    case Toolchain.resolve_mix(project_dir, opts) do
      {:ok, resolved} ->
        {:ok, resolved}

      {:error, mix_err} ->
        case ensure_verified_runtime(runtime_opts, opts) do
          {:ok, runtime} -> {:ok, ServerRuntime.bundled_mix_toolchain(runtime, opts)}
          {:error, _rt_err} -> {:error, mix_err}
        end
    end
  end

  defp run_attached(session) do
    initial_snap = snapshot_files(session.project_dir)
    desktop_worker = maybe_start_desktop_worker(session.flags, session.opts, session.write)
    sig_handle = install_signal_handler(self())

    try do
      enter_watch_loop(%{
        project_dir: session.project_dir,
        manifest: session.manifest,
        data_dir: session.data_dir,
        server_port: nil,
        verified_server: session.verified_server,
        desktop_state: desktop_worker,
        initial_snap: initial_snap,
        line_buf: "",
        opts: session.opts,
        write: session.write,
        write_err: session.write_err
      })
    after
      remove_signal_handler(sig_handle)
    end
  end

  defp maybe_start_desktop_worker(%{no_desktop: true}, _opts, _write), do: :disabled

  defp maybe_start_desktop_worker(flags, opts, write) do
    parent = self()

    worker_opts = [
      desktop_tag: flags.desktop_tag,
      desktop_app: flags.desktop_app,
      write: write,
      get_env: Keyword.get(opts, :get_env, &System.get_env/1)
    ]

    {pid, ref} =
      spawn_monitor(fn ->
        res = DesktopRuntime.ensure_installed(worker_opts)
        send(parent, {:desktop_resolved, self(), res})
      end)

    {:loading, pid, ref}
  end

  defp cancel_desktop_worker({:loading, pid, ref}) do
    send(pid, {:cancel_download, self()})

    receive do
      {:download_canceled, ^pid} -> :ok
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      1_000 ->
        Process.exit(pid, :kill)
    end

    Process.demonitor(ref, [:flush])
    :ok
  end

  defp cancel_desktop_worker(_other), do: :ok

  defp launch_desktop_port(exe, project_dir, data_dir, opts, write) do
    write.("Opening Helyx Desktop...")
    sh = System.find_executable("sh") || "/bin/sh"

    args = [
      "-c",
      CodeBridge.child_wrapper(),
      "helyx-dev-desktop",
      System.pid(),
      exe,
      "--data-dir",
      data_dir
    ]

    env = CodeBridge.clean_env_opts([{"HELYX_INITIAL_CWD", project_dir}], opts)

    Port.open(
      {:spawn_executable, sh},
      [:binary, :exit_status, :stderr_to_stdout, args: args] ++ env
    )
  end

  defp spawn_server(project_dir, manifest, {:runtime, runtime, ebin}, data_dir, flags, opts) do
    toolchain_env = ServerRuntime.runtime_env(runtime, opts)

    spawn_server_cmd(
      project_dir,
      [runtime.elixir, "--no-halt", "-pa", ebin, runtime.boot_exs, manifest.app, project_dir],
      toolchain_env,
      data_dir,
      flags,
      opts
    )
  end

  defp spawn_server(project_dir, _manifest, {:mix, mix_exe, toolchain_env}, data_dir, flags, opts) do
    spawn_server_cmd(
      project_dir,
      [mix_exe, "run", "--no-halt"],
      toolchain_env,
      data_dir,
      flags,
      opts
    )
  end

  defp spawn_server_cmd(project_dir, cmd_argv, toolchain_env, data_dir, flags, opts) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    sh = System.find_executable("sh") || "/bin/sh"

    base_erl_opts =
      env_value(toolchain_env, "ELIXIR_ERL_OPTIONS") || get_env.("ELIXIR_ERL_OPTIONS")

    erl_opts = append_erl_opt(base_erl_opts, "+Bi")

    extra_env =
      toolchain_env ++
        [
          {"HELYX_DATA_DIR", data_dir},
          {"ELIXIR_ERL_OPTIONS", erl_opts}
        ] ++ public_server_env(flags, toolchain_env, get_env)

    env = CodeBridge.clean_env_opts(extra_env, opts)

    args = [
      "-c",
      CodeBridge.child_wrapper(),
      "helyx-dev-server",
      System.pid() | cmd_argv
    ]

    Port.open(
      {:spawn_executable, sh},
      [:binary, :exit_status, :stderr_to_stdout, {:cd, project_dir}, {:args, args}] ++ env
    )
  end

  defp wait_for_server_ready(
         server_port,
         desktop_state,
         data_dir,
         project_dir,
         manifest,
         opts,
         write
       ) do
    inactivity_ms = Keyword.get(opts, :boot_timeout_ms, @default_boot_inactivity_ms)
    deadline = System.monotonic_time(:millisecond) + inactivity_ms

    boot = %{
      port: server_port,
      data_dir: data_dir,
      project_dir: project_dir,
      manifest: manifest,
      inactivity_ms: inactivity_ms,
      opts: opts,
      write: write
    }

    do_wait_ready(boot, desktop_state, "", deadline)
  end

  defp do_wait_ready(boot, desktop, buf, deadline) do
    case verify_running_server(boot.data_dir, boot.project_dir, boot.manifest, boot.opts) do
      {:ok, verified_server} ->
        {:ok, desktop, buf, verified_server}

      {:mismatch, reason} ->
        {:error, reason, desktop}

      _waiting ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, "timed out waiting for product server to become ready", desktop}
        else
          await_boot_event(boot, desktop, buf, deadline)
        end
    end
  end

  defp await_boot_event(%{port: port} = boot, desktop, buf, deadline) do
    receive do
      {:dev_signal, _sig} ->
        {:error, :interrupted, desktop}

      {:desktop_resolved, pid, res}
      when elem(desktop, 0) == :loading and elem(desktop, 1) == pid ->
        Process.demonitor(elem(desktop, 2), [:flush])
        do_wait_ready(boot, {:ready, res}, buf, deadline)

      {:DOWN, ref, :process, pid, reason}
      when elem(desktop, 0) == :loading and elem(desktop, 1) == pid and elem(desktop, 2) == ref ->
        res = {:error, "Desktop download crashed: #{inspect(reason)}"}
        do_wait_ready(boot, {:ready, res}, buf, deadline)

      {^port, {:data, chunk}} ->
        next_buf = emit_buffered_lines(buf, chunk, boot.write)
        next_deadline = System.monotonic_time(:millisecond) + boot.inactivity_ms
        do_wait_ready(boot, desktop, next_buf, next_deadline)

      {^port, {:exit_status, status}} ->
        flush_line_buf(buf, boot.write)
        {:error, "product server exited during startup (status #{status})", desktop}
    after
      250 ->
        do_wait_ready(boot, desktop, buf, deadline)
    end
  end

  defp enter_watch_loop(ctx) do
    poll_ms = Keyword.get(ctx.opts, :poll_ms, @default_poll_ms)
    debounce_ms = Keyword.get(ctx.opts, :debounce_ms, @default_debounce_ms)

    {desktop_worker, desktop_port} =
      resolve_initial_desktop(
        ctx.desktop_state,
        ctx.project_dir,
        ctx.data_dir,
        ctx.opts,
        ctx.write,
        ctx.write_err
      )

    ctx.write.("Watching lib/ and clients/desktop/ for changes (press Ctrl-C to stop)...")

    state = %{
      project_dir: ctx.project_dir,
      manifest: ctx.manifest,
      data_dir: ctx.data_dir,
      server_port: ctx.server_port,
      verified_server: ctx.verified_server,
      server_buf: ctx.line_buf,
      desktop_worker: desktop_worker,
      desktop_port: desktop_port,
      poll_ms: poll_ms,
      debounce_ms: debounce_ms,
      poll_count: 0,
      snap: ctx.initial_snap,
      pending_scope: :none,
      debounce_ref: nil,
      reload_worker: nil,
      queued_scope: :none,
      liveness_worker: nil,
      liveness_failures: 0,
      opts: ctx.opts,
      write: ctx.write,
      write_err: ctx.write_err
    }

    schedule_poll(poll_ms)
    loop(state)
  end

  defp resolve_initial_desktop({:ready, res}, project_dir, data_dir, opts, write, write_err) do
    {nil, apply_desktop_result(res, project_dir, data_dir, opts, write, write_err)}
  end

  defp resolve_initial_desktop({:loading, _pid, _ref} = worker, _proj, _data, _opts, _w, _we) do
    {worker, nil}
  end

  defp resolve_initial_desktop(:disabled, _proj, _data, _opts, _w, _we), do: {nil, nil}

  defp apply_desktop_result({:ok, %{executable: exe}}, project_dir, data_dir, opts, write, _we) do
    launch_desktop_port(exe, project_dir, data_dir, opts, write)
  end

  defp apply_desktop_result({:error, reason}, _project_dir, _data_dir, _opts, _write, write_err) do
    write_err.("warning: could not launch Helyx Desktop: #{reason}")
    write_err.("Continuing with server + file watcher (Ctrl-C to stop).")
    nil
  end

  defp loop(state) do
    receive do
      {:dev_signal, _sig} ->
        state.write.("\nStopping #{state.manifest.name}...")
        cleanup_loop(state)
        0

      {port, {:data, chunk}} when is_port(port) ->
        loop(handle_port_data(port, chunk, state))

      {port, {:exit_status, status}} when is_port(port) ->
        handle_port_exit(port, status, state)

      {:desktop_resolved, pid, res} ->
        loop(handle_desktop_resolved(pid, res, state))

      {:reload_done, pid, result} ->
        handle_reload_done(pid, result, state)

      {:liveness_done, pid, result} ->
        handle_liveness_done(pid, result, state)

      {:DOWN, ref, :process, pid, reason} ->
        loop(handle_worker_down(ref, pid, reason, state))

      :poll_files ->
        handle_poll_tick(state)

      {:debounce_fire, ref} ->
        loop(handle_debounce(ref, state))
    end
  end

  defp cleanup_loop(state) do
    flush_line_buf(state.server_buf, state.write)
    cancel_desktop_worker(state.desktop_worker)
    stop_worker(state.reload_worker)
    stop_worker(state.liveness_worker)
    stop_port(state.desktop_port)
  end

  defp handle_port_data(port, chunk, %{server_port: port} = state) do
    next_buf = emit_buffered_lines(state.server_buf, chunk, state.write)
    %{state | server_buf: next_buf}
  end

  defp handle_port_data(_other, _chunk, state), do: state

  defp handle_port_exit(port, status, %{server_port: port} = state) do
    flush_line_buf(state.server_buf, state.write)
    state.write_err.("Server exited (status #{status}).")
    cancel_desktop_worker(state.desktop_worker)
    stop_worker(state.reload_worker)
    stop_worker(state.liveness_worker)
    stop_port(state.desktop_port)
    if status == 0, do: 0, else: 1
  end

  defp handle_port_exit(port, _status, %{desktop_port: port} = state) do
    state.write.("Desktop window closed; server and watcher still running (Ctrl-C to stop).")
    loop(%{state | desktop_port: nil})
  end

  defp handle_port_exit(_other, _status, state), do: loop(state)

  defp handle_desktop_resolved(pid, res, %{desktop_worker: {:loading, pid, ref}} = state) do
    Process.demonitor(ref, [:flush])

    port =
      apply_desktop_result(
        res,
        state.project_dir,
        state.data_dir,
        state.opts,
        state.write,
        state.write_err
      )

    %{state | desktop_worker: nil, desktop_port: port}
  end

  defp handle_desktop_resolved(_stale, _res, state), do: state

  defp handle_reload_done(pid, result, %{reload_worker: %{pid: pid, ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    cleared = %{state | reload_worker: nil}

    case result do
      {:server_mismatch, reason} ->
        cleared.write_err.("error: #{reason}")
        cleanup_loop(cleared)
        1

      {scope, res, next_server} ->
        next = report_reload_result({scope, res}, %{cleared | verified_server: next_server})
        loop(flush_queued_reload(next))
    end
  end

  defp handle_reload_done(_stale, _result, state), do: loop(state)

  defp handle_worker_down(ref, pid, reason, %{desktop_worker: {:loading, pid, ref}} = state) do
    state.write_err.("warning: Desktop download crashed: #{inspect(reason)}")
    %{state | desktop_worker: nil}
  end

  defp handle_worker_down(ref, pid, reason, %{reload_worker: %{pid: pid, ref: ref}} = state) do
    state.write_err.("Reload worker failed: #{inspect(reason)}")
    flush_queued_reload(%{state | reload_worker: nil})
  end

  defp handle_worker_down(ref, pid, _reason, %{liveness_worker: %{pid: pid, ref: ref}} = state) do
    %{state | liveness_worker: nil}
  end

  defp handle_worker_down(_ref, _pid, _reason, state), do: state

  defp handle_poll_tick(state) do
    next_count = state.poll_count + 1

    next =
      state |> Map.put(:poll_count, next_count) |> maybe_start_liveness_probe() |> handle_poll()

    schedule_poll(next.poll_ms)
    loop(next)
  end

  defp maybe_start_liveness_probe(
         %{server_port: nil, liveness_worker: nil, poll_count: count} = state
       )
       when rem(count, @liveness_poll_every) == 0 do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        res = verify_running_server(state.data_dir, state.project_dir, state.manifest, state.opts)
        send(parent, {:liveness_done, self(), res})
      end)

    %{state | liveness_worker: %{pid: pid, ref: ref}}
  end

  defp maybe_start_liveness_probe(state), do: state

  defp handle_liveness_done(pid, result, %{liveness_worker: %{pid: pid, ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    cleared = %{state | liveness_worker: nil}

    case result do
      {:ok, verified_server} ->
        loop(%{cleared | liveness_failures: 0, verified_server: verified_server})

      :changed ->
        loop(cleared)

      {:mismatch, reason} ->
        cleared.write_err.("error: #{reason}")
        cleanup_loop(cleared)
        1

      {:error, msg} ->
        failures = cleared.liveness_failures + 1

        if server_definitely_gone?(msg) or failures >= @max_liveness_failures do
          cleared.write_err.("Attached server is no longer running; exiting.")
          cleanup_loop(cleared)
          0
        else
          loop(%{cleared | liveness_failures: failures})
        end
    end
  end

  defp handle_liveness_done(_stale, _result, state), do: loop(state)

  defp server_definitely_gone?(msg) when is_binary(msg) do
    String.contains?(msg, "is not running") or String.contains?(msg, "server.json")
  end

  defp server_definitely_gone?(_), do: false

  defp handle_debounce(ref, %{debounce_ref: ref, pending_scope: scope} = state) do
    trigger_or_queue_reload(%{state | debounce_ref: nil, pending_scope: :none}, scope)
  end

  defp handle_debounce(_stale, state), do: state

  defp flush_queued_reload(%{queued_scope: :none} = state), do: state

  defp flush_queued_reload(%{queued_scope: scope} = state) do
    trigger_or_queue_reload(%{state | queued_scope: :none}, scope)
  end

  defp stop_worker(nil), do: :ok

  defp stop_worker(%{pid: pid, ref: ref}) do
    Process.exit(pid, :kill)
    Process.demonitor(ref, [:flush])
    :ok
  end

  defp handle_poll(state) do
    new_snap = snapshot_files(state.project_dir)

    case classify_changes(state.snap, new_snap) do
      :none ->
        state

      :deps_changed ->
        state.write.(
          "mix.exs or mix.lock changed — restart `helyx dev` to apply dependency changes."
        )

        %{state | snap: new_snap}

      scope ->
        merged = merge_scopes(state.pending_scope, scope)
        ref = make_ref()
        Process.send_after(self(), {:debounce_fire, ref}, state.debounce_ms)
        %{state | snap: new_snap, pending_scope: merged, debounce_ref: ref}
    end
  end

  defp trigger_or_queue_reload(state, :none), do: state

  defp trigger_or_queue_reload(%{reload_worker: %{}} = state, scope) do
    %{state | queued_scope: merge_scopes(state.queued_scope, scope)}
  end

  defp trigger_or_queue_reload(state, scope) do
    label =
      case scope do
        :ui -> "Desktop UI"
        :server -> "Elixir server"
        :all -> "server + Desktop UI"
      end

    state.write.("Reloading #{label}...")

    {action, params} =
      case scope do
        :all -> {"reload", %{}}
        :server -> {"reload_scoped", %{"scope" => "server"}}
        :ui -> {"reload_scoped", %{"scope" => "ui"}}
      end

    parent = self()
    call_opts = Keyword.put(state.opts, :data_dir, state.data_dir)

    {pid, ref} =
      spawn_monitor(fn ->
        res = run_verified_reload(state, scope, action, params, call_opts)
        send(parent, {:reload_done, self(), res})
      end)

    %{state | reload_worker: %{pid: pid, ref: ref}}
  end

  defp run_verified_reload(state, scope, action, params, call_opts) do
    current_fp = read_server_fingerprint(state.data_dir)

    if current_fp == state.verified_server.fp do
      {scope, ControlClient.call_server(state.verified_server, action, params, call_opts),
       state.verified_server}
    else
      verify_and_reload(state, scope, action, params, call_opts)
    end
  end

  defp verify_and_reload(state, scope, action, params, call_opts) do
    case verify_running_server(state.data_dir, state.project_dir, state.manifest, state.opts) do
      {:ok, new_server} ->
        {scope, ControlClient.call_server(new_server, action, params, call_opts), new_server}

      :changed ->
        {scope, {:error, "server discovery file changed during reload verification"},
         state.verified_server}

      {:mismatch, reason} ->
        {:server_mismatch, reason}

      {:error, msg} ->
        {scope, {:error, msg}, state.verified_server}
    end
  end

  defp verify_running_server(data_dir, project_dir, manifest, opts) do
    call_opts = Keyword.put(opts, :timeout_ms, 1_500)

    with {:ok, server} <- ControlClient.read_server(data_dir),
         {:ok, status} <- ControlClient.call_server(server, "status", %{}, call_opts),
         :ok <- check_attach_match(status, data_dir, project_dir, manifest) do
      if read_server_fingerprint(data_dir) == server.fp, do: {:ok, server}, else: :changed
    end
  end

  defp check_attach_match(status, data_dir, project_dir, manifest) do
    case verify_attach_match(status, data_dir, project_dir, manifest) do
      {:ok, :attached} -> :ok
      {:error, reason} -> {:mismatch, reason}
    end
  end

  defp read_server_fingerprint(data_dir) do
    case File.read(Path.join(data_dir, "server.json")) do
      {:ok, bin} -> :crypto.hash(:sha256, bin)
      {:error, _} -> nil
    end
  end

  defp report_reload_result({:ui, {:ok, result}}, state) do
    state.write.("Reloaded Desktop UI#{short_ui_sha(result, " (", ")")}.")
    state
  end

  defp report_reload_result({:server, {:ok, result}}, state) do
    state.write.("Reloaded server (loaded: #{length(result["loaded"] || [])}).")
    state
  end

  defp report_reload_result({:all, {:ok, result}}, state) do
    loaded = length(result["loaded"] || [])
    state.write.("Reloaded (loaded: #{loaded}#{short_ui_sha(result, ", ui: ", "")}).")

    if get_in(result, ["ui", "status"]) == "error" do
      err = get_in(result, ["ui", "error"]) || "unknown UI build error"
      state.write_err.("Desktop UI warning: #{err}")
    end

    state
  end

  defp report_reload_result({scope, {:error, msg}}, state) do
    if busy_reload_error?(msg) do
      state.write_err.(
        "Reload skipped (active turn in flight); save again when the turn finishes."
      )

      # Retain the un-applied scope so the next save includes it cleanly.
      %{state | pending_scope: merge_scopes(state.pending_scope, scope)}
    else
      state.write_err.("Reload failed: #{msg}")
      state
    end
  end

  defp busy_reload_error?(msg) when is_binary(msg) do
    String.starts_with?(msg, "reload failed: busy") or
      String.starts_with?(msg, "busy:")
  end

  defp short_ui_sha(result, prefix, suffix) do
    case get_in(result, ["ui", "sha"]) do
      sha when is_binary(sha) and sha != "" -> prefix <> String.slice(sha, 0, 8) <> suffix
      _ -> ""
    end
  end

  defp merge_scopes(:none, b), do: b
  defp merge_scopes(same, same), do: same
  defp merge_scopes(_, _), do: :all

  defp ensure_deps_ready(project_dir, mix_exe, toolchain_env, opts, write) do
    with :ok <- ensure_hex_ready(project_dir, mix_exe, toolchain_env, opts, write) do
      case run_mix_step(
             project_dir,
             mix_exe,
             ["deps.loadpaths", "--no-compile"],
             toolchain_env,
             opts,
             "helyx-deps-check"
           ) do
        :ok ->
          :ok

        {:error, _needs_fetch} ->
          write.("Fetching dependencies (`mix deps.get`)...")

          run_mix_step(
            project_dir,
            mix_exe,
            ["deps.get"],
            toolchain_env,
            opts,
            "helyx-deps-get"
          )
      end
    end
  end

  defp ensure_hex_ready(project_dir, mix_exe, toolchain_env, opts, write) do
    if hex_installed?(toolchain_env, opts) do
      :ok
    else
      write.("Installing Hex and Rebar (`mix local.hex --force --if-missing`)...")

      with :ok <-
             run_mix_step(
               project_dir,
               mix_exe,
               ["local.hex", "--force", "--if-missing"],
               toolchain_env,
               opts,
               "helyx-local-hex"
             ) do
        run_mix_step(
          project_dir,
          mix_exe,
          ["local.rebar", "--force", "--if-missing"],
          toolchain_env,
          opts,
          "helyx-local-rebar"
        )
      end
    end
  end

  defp hex_installed?(toolchain_env, opts) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    archives_dir = resolve_mix_archives_dir(toolchain_env, get_env)

    is_binary(archives_dir) and
      Path.wildcard(Path.join(archives_dir, "hex-*")) != []
  end

  defp resolve_mix_archives_dir(toolchain_env, get_env) do
    non_empty(env_value(toolchain_env, "MIX_ARCHIVES") || get_env.("MIX_ARCHIVES")) ||
      case resolve_mix_home(toolchain_env, get_env) do
        nil -> nil
        mix_home -> Path.join(mix_home, "archives")
      end
  end

  defp resolve_mix_home(toolchain_env, get_env) do
    non_empty(env_value(toolchain_env, "MIX_HOME") || get_env.("MIX_HOME")) ||
      case non_empty(get_env.("HOME") || System.user_home()) do
        nil -> nil
        home -> Path.join(home, ".mix")
      end
  end

  defp non_empty(val) when is_binary(val) and val != "", do: val
  defp non_empty(_), do: nil

  defp env_value(env_list, key) do
    env_list
    |> Enum.reverse()
    |> Enum.find_value(fn
      {^key, val} when is_binary(val) and val != "" -> val
      _ -> nil
    end)
  end

  defp run_mix_step(project_dir, mix_exe, mix_args, toolchain_env, opts, label) do
    sh = System.find_executable("sh") || "/bin/sh"
    args = ["-c", CodeBridge.child_wrapper(), label, System.pid(), mix_exe | mix_args]
    env = CodeBridge.clean_env_opts(toolchain_env, opts)

    port =
      Port.open(
        {:spawn_executable, sh},
        [:binary, :exit_status, :stderr_to_stdout, {:cd, project_dir}, {:args, args}] ++ env
      )

    collect_mix_port(port, Enum.join(mix_args, " "), [])
  end

  defp collect_mix_port(port, cmd_label, chunks) do
    receive do
      {^port, {:data, chunk}} ->
        collect_mix_port(port, cmd_label, [chunk | chunks])

      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, status}} ->
        out = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.replace_invalid()
        {:error, "`mix #{cmd_label}` failed (exit #{status}):\n#{String.trim(out)}"}
    end
  end

  defp probe_existing_server(data_dir, project_dir, manifest, opts, retries \\ 2) do
    case verify_running_server(data_dir, project_dir, manifest, opts) do
      {:ok, verified_server} ->
        {:ok, {:attached, verified_server}}

      :changed when retries > 0 ->
        probe_existing_server(data_dir, project_dir, manifest, opts, retries - 1)

      :changed ->
        {:error, "server discovery file changed during startup check; retry `helyx dev`"}

      {:mismatch, reason} ->
        {:error, reason}

      {:error, _} ->
        {:ok, :start}
    end
  end

  defp verify_attach_match(status, data_dir, project_dir, manifest) do
    srv_app = status["app"]
    srv_dir = status["source_dir"]

    cond do
      srv_app != manifest.app ->
        other = if is_binary(srv_app) and srv_app != "", do: "`#{srv_app}`", else: "unknown app"

        {:error,
         "a different product (#{other}) is already running on #{data_dir}; stop it or pass --data-dir <other>"}

      status["can_reload"] != true ->
        {:error,
         "product `#{manifest.app}` running on #{data_dir} does not support live reload; stop it or pass --data-dir <other>"}

      not is_binary(srv_dir) or srv_dir == "" ->
        {:error,
         "product `#{manifest.app}` running on #{data_dir} has no source checkout directory; stop it or pass --data-dir <other>"}

      not same_directory?(srv_dir, project_dir) ->
        {:error,
         "product `#{manifest.app}` is already running from another checkout (#{srv_dir}); stop it or pass --data-dir <other>"}

      true ->
        {:ok, :attached}
    end
  end

  defp same_directory?(a, b) do
    case {File.stat(a), File.stat(b)} do
      {{:ok, %File.Stat{major_device: dev_a, inode: ino_a}},
       {:ok, %File.Stat{major_device: dev_b, inode: ino_b}}}
      when is_integer(dev_a) and is_integer(ino_a) ->
        dev_a == dev_b and ino_a == ino_b

      _ ->
        canonical_path(a) == canonical_path(b)
    end
  end

  defp canonical_path(path) do
    expanded = Path.expand(path)

    case :file.read_link_all(String.to_charlist(expanded)) do
      {:ok, target} -> Path.expand(List.to_string(target), Path.dirname(expanded))
      _ -> expanded
    end
  end

  defp read_project_manifest(project_dir) do
    mix_exs = Path.join(project_dir, "mix.exs")
    manifest_path = Path.join(project_dir, "priv/helyx_manifest.json")

    if File.regular?(mix_exs) and File.regular?(manifest_path) do
      with {:ok, raw} <- File.read(manifest_path),
           {:ok, %{"app" => app} = data} when is_binary(app) <- decode_json(raw),
           true <- ServerRuntime.valid_app_name?(app) do
        {:ok, %{app: app, name: Map.get(data, "name") || app, module: Map.get(data, "module")}}
      else
        _ -> {:error, "invalid product manifest at #{manifest_path}"}
      end
    else
      {:error,
       "no Helyx product found in #{project_dir} (missing mix.exs or priv/helyx_manifest.json). Run `helyx new <app>` to create one."}
    end
  end

  defp resolve_data_dir(flag_dir, app, get_env, opts) do
    cond do
      is_binary(flag_dir) and flag_dir != "" ->
        Path.expand(flag_dir)

      is_binary(env = get_env.("HELYX_DATA_DIR")) and env != "" ->
        Path.expand(env)

      true ->
        root =
          Keyword.get_lazy(opts, :products_root, fn ->
            home = get_env.("HOME") || System.user_home!()
            Path.join([home, ".helyx", "products"])
          end)

        Path.join(root, app)
    end
  end

  defp parse_args(argv) do
    strict = [
      public: :boolean,
      public_address: :string,
      public_port: :string,
      no_desktop: :boolean,
      dir: :string,
      data_dir: :string,
      desktop_tag: :string,
      desktop_app: :string,
      runtime_tag: :string,
      runtime_dir: :string
    ]

    case OptionParser.parse(argv, strict: strict) do
      {flags, [], []} ->
        validate_dev_flags(flags)

      {_flags, extra, []} ->
        {:error, "unexpected arguments: #{Enum.join(extra, " ")}"}

      {_flags, _pos, invalid} ->
        bad = Enum.map_join(invalid, ", ", fn {k, _} -> k end)
        {:error, "unknown or invalid option(s): #{bad}"}
    end
  end

  defp validate_dev_flags(flags) do
    public_flag = Keyword.get(flags, :public)

    with {:ok, public_address} <- validate_public_address(Keyword.get(flags, :public_address)),
         {:ok, public_port} <- validate_public_port(Keyword.get(flags, :public_port)),
         :ok <- validate_public_combination(public_flag, public_address, public_port) do
      {:ok,
       %{
         public: public_flag,
         public_address: public_address,
         public_port: public_port,
         no_desktop: Keyword.get(flags, :no_desktop, false),
         dir: Keyword.get(flags, :dir),
         data_dir: Keyword.get(flags, :data_dir),
         desktop_tag: Keyword.get(flags, :desktop_tag),
         desktop_app: Keyword.get(flags, :desktop_app),
         runtime_tag: Keyword.get(flags, :runtime_tag),
         runtime_dir: Keyword.get(flags, :runtime_dir)
       }}
    end
  end

  defp validate_public_combination(false, address, port)
       when not is_nil(address) or not is_nil(port) do
    {:error, "cannot combine --no-public with --public-address or --public-port"}
  end

  defp validate_public_combination(_public, _address, _port), do: :ok

  defp public_requested?(flags) do
    flags.public == true or not is_nil(flags.public_address) or not is_nil(flags.public_port)
  end

  defp warn_if_server_lacks_public_listener(project_dir, manifest, flags, write_err) do
    if public_requested?(flags) do
      server_file = Path.join([project_dir, "lib", manifest.app, "server.ex"])

      with {:ok, source} <- File.read(server_file),
           false <-
             String.contains?(source, "PublicListener") or String.contains?(source, "pairing:") do
        write_err.(
          "warning: lib/#{manifest.app}/server.ex does not configure Helyx.Transport.WebSocket.PublicListener; --public will not open a remote TLS listener until you wire PublicListener.resolve/2 into Server (see `helyx new` or docs/wire-protocol.md)"
        )
      end
    end
  end

  defp public_server_env(%{public: false}, _toolchain_env, _get_env) do
    [
      {"HELYX_PUBLIC_LISTEN", "false"},
      {"HELYX_PUBLIC_ADDRESS", ""},
      {"HELYX_PUBLIC_PORT", ""}
    ]
  end

  defp public_server_env(flags, toolchain_env, get_env) do
    if public_requested?(flags) do
      [{"HELYX_PUBLIC_LISTEN", resolve_public_listen_env(toolchain_env, get_env)}]
      |> maybe_put_env("HELYX_PUBLIC_ADDRESS", flags.public_address)
      |> maybe_put_env(
        "HELYX_PUBLIC_PORT",
        flags.public_port && Integer.to_string(flags.public_port)
      )
    else
      []
    end
  end

  defp resolve_public_listen_env(toolchain_env, get_env) do
    raw = env_value(toolchain_env, "HELYX_PUBLIC_LISTEN") || get_env.("HELYX_PUBLIC_LISTEN")

    case normalize_env_val(raw) do
      nil ->
        "auto"

      existing ->
        if String.downcase(existing) in ["0", "false", "no", "off"], do: "auto", else: existing
    end
  end

  defp normalize_env_val(nil), do: nil

  defp normalize_env_val(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp maybe_put_env(env, _key, nil), do: env
  defp maybe_put_env(env, key, val), do: env ++ [{key, val}]

  defp validate_public_address(nil), do: {:ok, nil}

  # Shape pre-check before spawning Mix; PublicListener.parse_address/1 owns strict RFC validation.
  defp validate_public_address(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    with [_, bracket, host, port_str] <-
           Regex.run(~r/\A(?:\[([^\]\s]+)\]|([^:\s]+)):(\d+)\z/, trimmed),
         candidate = if(bracket != "", do: bracket, else: host),
         false <- candidate in ["0.0.0.0", "::"],
         {:ok, port} <- validate_public_port(port_str) do
      formatted = if bracket != "", do: "[#{candidate}]:#{port}", else: "#{candidate}:#{port}"
      {:ok, formatted}
    else
      _ -> {:error, "--public-address takes non-wildcard host:port, got: #{inspect(raw)}"}
    end
  end

  defp validate_public_port(nil), do: {:ok, nil}

  defp validate_public_port(raw) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _ -> {:error, "--public-port takes an integer 1..65535, got: #{inspect(raw)}"}
    end
  end

  defp walk_files(dir, rel_prefix, pred) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.reduce(entries, %{}, &collect_entry(&1, dir, rel_prefix, pred, &2))

      {:error, _} ->
        %{}
    end
  end

  defp collect_entry(entry, dir, rel_prefix, pred, acc) do
    if ignored_entry?(entry) do
      acc
    else
      stat_and_collect(Path.join(dir, entry), Path.join(rel_prefix, entry), entry, pred, acc)
    end
  end

  # Uses `File.lstat` so directory symlinks are never followed (prevents infinite loops).
  defp stat_and_collect(full, rel, entry, pred, acc) do
    case File.lstat(full, time: :posix) do
      {:ok, %File.Stat{type: :directory}} ->
        Map.merge(acc, walk_files(full, rel, pred))

      {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} ->
        if pred.(entry),
          do: Map.put(acc, rel, fingerprint_from_stat(full, mtime, size)),
          else: acc

      _ ->
        acc
    end
  end

  defp file_fingerprint(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} ->
        fingerprint_from_stat(path, mtime, size)

      _ ->
        nil
    end
  end

  defp fingerprint_from_stat(path, mtime, size) when size <= @max_hashed_file_bytes do
    if MapSet.member?(@hashed_extensions, Path.extname(path)) do
      case File.read(path) do
        {:ok, bin} -> {size, :crypto.hash(:sha256, bin)}
        {:error, _} -> {mtime, size}
      end
    else
      {mtime, size}
    end
  end

  defp fingerprint_from_stat(_path, mtime, size), do: {mtime, size}

  defp ignored_entry?(entry) do
    String.starts_with?(entry, ".") or entry in ["_build", "deps", "node_modules"]
  end

  defp elixir_file?(name), do: String.ends_with?(name, ".ex")
  defp ui_file?(name), do: MapSet.member?(@ui_extensions, Path.extname(name))

  defp append_erl_opt(nil, flag), do: flag
  defp append_erl_opt("", flag), do: flag

  defp append_erl_opt(existing, flag) do
    if String.contains?(existing, flag), do: existing, else: existing <> " " <> flag
  end

  defp emit_buffered_lines(buf, chunk, write) do
    {lines, rest} = consume_lines(buf, chunk)
    Enum.each(lines, write)
    rest
  end

  defp flush_line_buf("", _write), do: :ok
  defp flush_line_buf(buf, write), do: write.(String.replace_invalid(buf))

  defp schedule_poll(ms), do: Process.send_after(self(), :poll_files, ms)

  defp stop_port(nil), do: :ok

  defp stop_port(port) when is_port(port) do
    if Port.info(port) != nil do
      os_pid = port_os_pid(port)
      if os_pid, do: send_signal("-TERM", os_pid)
      wait_or_kill_port(port, os_pid)
    end

    :ok
  end

  defp wait_or_kill_port(port, os_pid) do
    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      2_500 ->
        if os_pid, do: send_signal("-KILL", os_pid)

        try do
          Port.close(port)
        catch
          _, _ -> :ok
        end
    end
  end

  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} when is_integer(pid) -> pid
      _ -> nil
    end
  end

  defp send_signal(flag, os_pid) do
    _ = System.cmd("kill", [flag, Integer.to_string(os_pid)], stderr_to_stdout: true)
    :ok
  end

  defp decode_json(raw) do
    {:ok, JSON.decode!(raw)}
  rescue
    _ -> :error
  end

  defp install_signal_handler(owner) do
    handler_id = {HelyxCLI.Dev.SignalHandler, make_ref()}

    Enum.each([:sigterm, :sighup], fn sig ->
      try do
        :os.set_signal(sig, :handle)
      catch
        _, _ -> :ok
      end
    end)

    case :gen_event.swap_handler(
           :erl_signal_server,
           {:erl_signal_handler, :swap},
           {handler_id, owner}
         ) do
      :ok ->
        {:swapped, handler_id}

      _ ->
        case :gen_event.add_handler(:erl_signal_server, handler_id, owner) do
          :ok -> {:added, handler_id}
          _ -> nil
        end
    end
  catch
    _, _ -> nil
  end

  defp remove_signal_handler(nil), do: :ok

  defp remove_signal_handler({:swapped, handler_id}) do
    :gen_event.swap_handler(:erl_signal_server, {handler_id, :done}, {:erl_signal_handler, []})
  catch
    _, _ -> :ok
  end

  defp remove_signal_handler({:added, handler_id}) do
    :gen_event.delete_handler(:erl_signal_server, handler_id, :done)
  catch
    _, _ -> :ok
  end
end

defmodule HelyxCLI.Dev.SignalHandler do
  @moduledoc false
  @behaviour :gen_event

  @impl true
  def init({owner, _prev}), do: {:ok, owner}
  def init(owner), do: {:ok, owner}

  @impl true
  def handle_event(signal, owner) when signal in [:sigterm, :sighup] do
    send(owner, {:dev_signal, signal})
    {:ok, owner}
  end

  def handle_event(_other, owner), do: {:ok, owner}

  @impl true
  def handle_call(_req, owner), do: {:ok, :ok, owner}

  @impl true
  def handle_info(_msg, owner), do: {:ok, owner}
end
