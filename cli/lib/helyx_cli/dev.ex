defmodule HelyxCLI.Dev do
  @moduledoc false
  # Zero-ceremony local development runner (`helyx dev`):
  #
  #   1. Verifies the current directory is a Helyx product and checks `mix`
  #      (with actionable `mise` / Elixir install hints).
  #   2. Runs `mix deps.get` automatically on first boot when `deps/` is missing.
  #   3. Starts `mix run --no-halt` (or attaches to an already-running server)
  #      with Burrito env/PATH scrubbing, `+Bi`, and parent-PID lifetime guard.
  #   4. Downloads/caches the version-matched bare Helyx Desktop shell in
  #      parallel with compilation and launches it targeting `--data-dir <dir>`.
  #   5. Runs a zero-dependency polling file watcher (`lib/**/*.ex` -> server,
  #      `clients/desktop/**` -> ui, both -> all) with clean Ctrl-C teardown.

  alias HelyxCLI.{CodeBridge, ControlClient, DesktopRuntime}

  @default_poll_ms 500
  @default_debounce_ms 150
  @default_boot_timeout_ms 120_000
  @ui_extensions MapSet.new(~w(.ts .tsx .js .jsx .css .svg .png .woff2))

  # Pure POSIX sh child supervisor:
  # - Runs the child in its own process group (or tracks its PID) and forwards TERM/INT/HUP.
  # - Watches the parent BEAM PID so SIGKILL / abrupt exit of `helyx dev` never leaves an
  #   orphan `mix` or `beam.smp` process holding the server port or lockfile.
  @child_wrapper ~S"""
  ppid="$1"
  shift
  "$@" &
  child=$!
  trapped=0
  trap 'trapped=1; kill -TERM "$child" 2>/dev/null' TERM
  trap 'trapped=1; kill -HUP "$child" 2>/dev/null' HUP
  trap 'trapped=1; kill -INT "$child" 2>/dev/null' INT
  (
    while kill -0 "$ppid" 2>/dev/null; do
      sleep 0.2
    done
    kill -INT "$child" 2>/dev/null
    sleep 0.3
    kill -TERM "$child" 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
  watcher=$!
  while :; do
    trapped=0
    wait "$child"
    status=$?
    if [ "$trapped" -eq 1 ]; then
      continue
    fi
    break
  done
  kill "$watcher" 2>/dev/null
  exit "$status"
  """

  @usage """
  Usage:
    helyx dev [options]

  Options:
    --no-desktop           Run the server and file watcher without opening Desktop
    --dir DIR              Product project directory (default: current directory)
    --data-dir DIR         Override product data directory (default: ~/.helyx/products/<app>)
    --desktop-tag TAG      Override Desktop release tag (e.g. v0.2.0 or desktop-v0.1.0)
    --desktop-app PATH     Use a local Helyx.app bundle or helyx-desktop binary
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

  @doc "Checks whether `mix` is reachable on the scrubbed PATH, with actionable install hints."
  @spec check_mix_toolchain(keyword()) :: {:ok, Path.t()} | {:error, String.t()}
  def check_mix_toolchain(opts \\ []) do
    find_exe = Keyword.get(opts, :find_executable)

    mix =
      if is_function(find_exe, 1),
        do: find_exe.("mix"),
        else: find_on_clean_path("mix", opts)

    if is_binary(mix) do
      {:ok, mix}
    else
      mise =
        if is_function(find_exe, 1),
          do: find_exe.("mise"),
          else: find_on_clean_path("mise", opts)

      hint =
        if is_binary(mise) do
          """
          Elixir (`mix`) is not installed for this project yet.
          `mise` is available — run:
            mise install
          Then re-run `helyx dev`.
          """
        else
          """
          Elixir (`mix`) is required to run a Helyx product locally.
          Install Elixir 1.20.5 / OTP 28 via mise (https://mise.jdx.dev) or Homebrew:
            brew install elixir
          Then re-run `helyx dev`.
          """
        end

      {:error, String.trim_trailing(hint)}
    end
  end

  @doc "Takes a snapshot of watched source files under `project_dir` (`%{rel_path => {mtime, size}}`)."
  @spec snapshot_files(Path.t()) :: %{String.t() => {term(), non_neg_integer()}}
  def snapshot_files(project_dir) do
    lib_files = walk_files(Path.join(project_dir, "lib"), "lib", &elixir_file?/1)

    ui_files =
      walk_files(Path.join(project_dir, "clients/desktop"), "clients/desktop", &ui_file?/1)

    dep_files =
      for name <- ["mix.exs", "mix.lock"],
          full = Path.join(project_dir, name),
          stat = safe_stat(full),
          into: %{} do
        {name, stat}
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

  # Main orchestration

  defp execute(flags, opts, write, write_err) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    project_dir = Path.expand(flags.dir || Keyword.get_lazy(opts, :cwd, &File.cwd!/0))

    with {:ok, manifest} <- read_project_manifest(project_dir),
         data_dir <- resolve_data_dir(flags.data_dir, manifest.app, get_env, opts),
         {:ok, already_running?} <- probe_existing_server(data_dir, opts) do
      if already_running? do
        write.("#{manifest.name} is already running (#{data_dir}); attaching watcher...")
        run_attached(project_dir, manifest, data_dir, flags, opts, write, write_err)
      else
        run_managed(project_dir, manifest, data_dir, flags, opts, write, write_err)
      end
    else
      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp run_managed(project_dir, manifest, data_dir, flags, opts, write, write_err) do
    with {:ok, mix_exe} <- check_mix_toolchain(opts),
         :ok <- ensure_deps_fetched(project_dir, mix_exe, opts, write) do
      # Prepare Desktop binary concurrently with server compilation/boot.
      desktop_task =
        if flags.no_desktop do
          nil
        else
          Task.async(fn ->
            DesktopRuntime.ensure_installed(
              desktop_tag: flags.desktop_tag,
              desktop_app: flags.desktop_app,
              write: write,
              get_env: Keyword.get(opts, :get_env, &System.get_env/1)
            )
          end)
        end

      write.("Starting #{manifest.name} server (#{data_dir})...")
      server_port = spawn_server(project_dir, mix_exe, data_dir, opts)
      sig_handle = install_signal_handler(self())

      try do
        case wait_for_server_ready(server_port, data_dir, opts, write) do
          :ok ->
            write.("#{manifest.name} server is ready.")

            desktop_port =
              maybe_launch_desktop(desktop_task, project_dir, data_dir, opts, write, write_err)

            watch_loop(
              project_dir,
              manifest,
              data_dir,
              server_port,
              desktop_port,
              opts,
              write,
              write_err
            )

          {:error, :interrupted} ->
            write.("\nStopping #{manifest.name}...")
            0

          {:error, reason} ->
            write_err.("error: #{reason}")
            1
        end
      after
        if desktop_task, do: Task.shutdown(desktop_task, :brutal_kill)
        stop_port(server_port)
        remove_signal_handler(sig_handle)
      end
    else
      {:error, reason} ->
        write_err.("error: #{reason}")
        1
    end
  end

  defp run_attached(project_dir, manifest, data_dir, flags, opts, write, write_err) do
    sig_handle = install_signal_handler(self())

    desktop_port =
      if flags.no_desktop do
        nil
      else
        case DesktopRuntime.ensure_installed(
               desktop_tag: flags.desktop_tag,
               desktop_app: flags.desktop_app,
               write: write,
               get_env: Keyword.get(opts, :get_env, &System.get_env/1)
             ) do
          {:ok, %{executable: exe}} ->
            launch_desktop_port(exe, project_dir, data_dir, opts, write)

          {:error, reason} ->
            write_err.("warning: could not launch Helyx Desktop: #{reason}")
            nil
        end
      end

    try do
      watch_loop(project_dir, manifest, data_dir, nil, desktop_port, opts, write, write_err)
    after
      stop_port(desktop_port)
      remove_signal_handler(sig_handle)
    end
  end

  defp maybe_launch_desktop(nil, _project_dir, _data_dir, _opts, _write, _write_err), do: nil

  defp maybe_launch_desktop(task, project_dir, data_dir, opts, write, write_err) do
    case Task.yield(task, 300_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, %{executable: exe}}} ->
        launch_desktop_port(exe, project_dir, data_dir, opts, write)

      {:ok, {:error, reason}} ->
        write_err.("warning: could not launch Helyx Desktop: #{reason}")
        write_err.("Continuing with server + file watcher (Ctrl-C to stop).")
        nil

      _ ->
        write_err.("warning: timed out preparing Helyx Desktop; continuing with server only.")
        nil
    end
  end

  defp launch_desktop_port(exe, project_dir, data_dir, opts, write) do
    write.("Opening Helyx Desktop...")
    sh = System.find_executable("sh") || "/bin/sh"
    args = ["-c", @child_wrapper, "helyx-dev-desktop", System.pid(), exe, "--data-dir", data_dir]
    env = CodeBridge.clean_env_opts([{"HELYX_INITIAL_CWD", project_dir}], opts)

    Port.open(
      {:spawn_executable, sh},
      [:binary, :exit_status, :stderr_to_stdout, args: args] ++ env
    )
  end

  defp spawn_server(project_dir, mix_exe, data_dir, opts) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    sh = System.find_executable("sh") || "/bin/sh"
    erl_opts = append_erl_opt(get_env.("ELIXIR_ERL_OPTIONS"), "+Bi")

    extra_env = [
      {"HELYX_DATA_DIR", data_dir},
      {"ELIXIR_ERL_OPTIONS", erl_opts}
    ]

    env = CodeBridge.clean_env_opts(extra_env, opts)
    args = ["-c", @child_wrapper, "helyx-dev-server", System.pid(), mix_exe, "run", "--no-halt"]

    Port.open(
      {:spawn_executable, sh},
      [:binary, :exit_status, :stderr_to_stdout, {:cd, project_dir}, {:args, args}] ++ env
    )
  end

  defp wait_for_server_ready(server_port, data_dir, opts, write) do
    timeout_ms = Keyword.get(opts, :boot_timeout_ms, @default_boot_timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_ready(server_port, data_dir, deadline, opts, write)
  end

  defp do_wait_ready(server_port, data_dir, deadline, opts, write) do
    case ControlClient.call(
           "status",
           %{},
           Keyword.merge(opts, data_dir: data_dir, timeout_ms: 1_500)
         ) do
      {:ok, _status} ->
        :ok

      {:error, _} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, "timed out waiting for product server to become ready"}
        else
          receive do
            {:dev_signal, _sig} ->
              {:error, :interrupted}

            {^server_port, {:data, chunk}} ->
              write_chunk(chunk, write)
              do_wait_ready(server_port, data_dir, deadline, opts, write)

            {^server_port, {:exit_status, status}} ->
              {:error, "product server exited during startup (status #{status})"}
          after
            250 ->
              do_wait_ready(server_port, data_dir, deadline, opts, write)
          end
        end
    end
  end

  defp watch_loop(
         project_dir,
         manifest,
         data_dir,
         server_port,
         desktop_port,
         opts,
         write,
         write_err
       ) do
    poll_ms = Keyword.get(opts, :poll_ms, @default_poll_ms)
    debounce_ms = Keyword.get(opts, :debounce_ms, @default_debounce_ms)

    write.("Watching lib/ and clients/desktop/ for changes (press Ctrl-C to stop)...")

    state = %{
      project_dir: project_dir,
      manifest: manifest,
      data_dir: data_dir,
      server_port: server_port,
      desktop_port: desktop_port,
      poll_ms: poll_ms,
      debounce_ms: debounce_ms,
      snap: snapshot_files(project_dir),
      pending_scope: :none,
      debounce_ref: nil,
      reload_task: nil,
      queued_scope: :none,
      opts: opts,
      write: write,
      write_err: write_err
    }

    schedule_poll(poll_ms)

    try do
      loop(state)
    after
      stop_port(desktop_port)
    end
  end

  defp loop(state) do
    receive do
      {:dev_signal, _sig} ->
        state.write.("\nStopping #{state.manifest.name}...")
        shutdown_reload_task(state.reload_task)
        stop_port(state.desktop_port)
        0

      {port, {:data, chunk}} when is_port(port) ->
        if port == state.server_port, do: write_chunk(chunk, state.write)
        loop(state)

      {port, {:exit_status, status}} when is_port(port) ->
        handle_port_exit(port, status, state)

      :poll_files ->
        next = handle_poll(state)
        schedule_poll(next.poll_ms)
        loop(next)

      {:debounce_fire, ref} ->
        loop(handle_debounce(ref, state))

      {ref, result} when is_reference(ref) ->
        loop(handle_task_reply(ref, result, state))

      {:DOWN, ref, :process, _pid, reason} ->
        loop(handle_task_down(ref, reason, state))
    end
  end

  defp handle_port_exit(port, status, %{server_port: port} = state) do
    state.write_err.("Server exited (status #{status}).")
    shutdown_reload_task(state.reload_task)
    stop_port(state.desktop_port)
    if status == 0, do: 0, else: 1
  end

  defp handle_port_exit(port, _status, %{desktop_port: port} = state) do
    state.write.("Desktop window closed; server and watcher still running (Ctrl-C to stop).")
    loop(%{state | desktop_port: nil})
  end

  defp handle_port_exit(_other, _status, state), do: loop(state)

  defp handle_debounce(ref, %{debounce_ref: ref, pending_scope: scope} = state) do
    trigger_or_queue_reload(%{state | debounce_ref: nil, pending_scope: :none}, scope)
  end

  defp handle_debounce(_stale, state), do: state

  defp handle_task_reply(ref, result, %{reload_task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    report_reload_result(result, state.write, state.write_err)
    flush_queued_reload(%{state | reload_task: nil})
  end

  defp handle_task_reply(_other, _result, state), do: state

  defp handle_task_down(ref, reason, %{reload_task: %Task{ref: ref}} = state) do
    state.write_err.("Reload task failed: #{inspect(reason)}")
    flush_queued_reload(%{state | reload_task: nil})
  end

  defp handle_task_down(_other, _reason, state), do: state

  defp flush_queued_reload(%{queued_scope: :none} = state), do: state

  defp flush_queued_reload(%{queued_scope: scope} = state) do
    trigger_or_queue_reload(%{state | queued_scope: :none}, scope)
  end

  defp shutdown_reload_task(nil), do: :ok
  defp shutdown_reload_task(%Task{} = task), do: Task.shutdown(task, :brutal_kill)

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

  defp trigger_or_queue_reload(%{reload_task: %Task{}} = state, scope) do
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

    call_opts = Keyword.put(state.opts, :data_dir, state.data_dir)
    task = Task.async(fn -> {scope, ControlClient.call(action, params, call_opts)} end)
    %{state | reload_task: task}
  end

  defp report_reload_result({:ui, {:ok, result}}, write, _write_err) do
    write.("Reloaded Desktop UI#{short_ui_sha(result, " (", ")")}.")
  end

  defp report_reload_result({:server, {:ok, result}}, write, _write_err) do
    write.("Reloaded server (loaded: #{length(result["loaded"] || [])}).")
  end

  defp report_reload_result({:all, {:ok, result}}, write, _write_err) do
    loaded = length(result["loaded"] || [])
    write.("Reloaded (loaded: #{loaded}#{short_ui_sha(result, ", ui: ", "")}).")
  end

  defp report_reload_result({_scope, {:error, msg}}, _write, write_err) do
    if String.contains?(msg, "busy") do
      write_err.("Reload skipped (active turn in flight); save again when the turn finishes.")
    else
      write_err.("Reload failed: #{msg}")
    end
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

  defp ensure_deps_fetched(project_dir, mix_exe, opts, write) do
    deps_dir = Path.join(project_dir, "deps")

    if File.dir?(deps_dir) do
      :ok
    else
      write.("Fetching dependencies (`mix deps.get`)...")
      env = CodeBridge.clean_env_opts([], opts)

      case System.cmd(mix_exe, ["deps.get"], [cd: project_dir, stderr_to_stdout: true] ++ env) do
        {_out, 0} ->
          :ok

        {out, status} ->
          {:error, "`mix deps.get` failed (exit #{status}):\n#{String.trim(out)}"}
      end
    end
  end

  defp probe_existing_server(data_dir, opts) do
    case ControlClient.call(
           "status",
           %{},
           Keyword.merge(opts, data_dir: data_dir, timeout_ms: 1_500)
         ) do
      {:ok, _} -> {:ok, true}
      {:error, _} -> {:ok, false}
    end
  end

  defp read_project_manifest(project_dir) do
    mix_exs = Path.join(project_dir, "mix.exs")
    manifest_path = Path.join(project_dir, "priv/helyx_manifest.json")

    if File.regular?(mix_exs) and File.regular?(manifest_path) do
      with {:ok, raw} <- File.read(manifest_path),
           {:ok, %{"app" => app} = data} when is_binary(app) and app != "" <- decode_json(raw) do
        {:ok, %{app: app, name: Map.get(data, "name") || app}}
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
      no_desktop: :boolean,
      dir: :string,
      data_dir: :string,
      desktop_tag: :string,
      desktop_app: :string
    ]

    case OptionParser.parse(argv, strict: strict) do
      {flags, [], []} ->
        {:ok,
         %{
           no_desktop: Keyword.get(flags, :no_desktop, false),
           dir: Keyword.get(flags, :dir),
           data_dir: Keyword.get(flags, :data_dir),
           desktop_tag: Keyword.get(flags, :desktop_tag),
           desktop_app: Keyword.get(flags, :desktop_app)
         }}

      {_flags, extra, []} ->
        {:error, "unexpected arguments: #{Enum.join(extra, " ")}"}

      {_flags, _pos, invalid} ->
        bad = Enum.map_join(invalid, ", ", fn {k, _} -> k end)
        {:error, "unknown or invalid option(s): #{bad}"}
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

  defp stat_and_collect(full, rel, entry, pred, acc) do
    case File.stat(full, time: :posix) do
      {:ok, %File.Stat{type: :directory}} ->
        Map.merge(acc, walk_files(full, rel, pred))

      {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} ->
        if pred.(entry), do: Map.put(acc, rel, {mtime, size}), else: acc

      _ ->
        acc
    end
  end

  defp ignored_entry?(entry) do
    String.starts_with?(entry, ".") or entry in ["_build", "deps", "node_modules"]
  end

  defp safe_stat(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} -> {mtime, size}
      _ -> nil
    end
  end

  defp elixir_file?(name), do: String.ends_with?(name, ".ex")
  defp ui_file?(name), do: MapSet.member?(@ui_extensions, Path.extname(name))

  defp find_on_clean_path(name, opts) do
    case CodeBridge.clean_path(opts) do
      path when is_binary(path) -> find_in_path(path, name)
      _ -> System.find_executable(name)
    end
  end

  defp find_in_path(path, name) do
    path
    |> String.split(":", trim: true)
    |> Enum.find_value(fn dir ->
      candidate = Path.join(dir, name)
      if executable_file?(candidate), do: candidate
    end)
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp append_erl_opt(nil, flag), do: flag
  defp append_erl_opt("", flag), do: flag

  defp append_erl_opt(existing, flag) do
    if String.contains?(existing, flag), do: existing, else: existing <> " " <> flag
  end

  defp write_chunk(chunk, write) do
    chunk
    |> String.split(["\r\n", "\n"], trim: true)
    |> Enum.each(write)
  end

  defp schedule_poll(ms), do: Process.send_after(self(), :poll_files, ms)

  defp stop_port(nil), do: :ok

  defp stop_port(port) when is_port(port) do
    if Port.info(port) != nil do
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} ->
          _ = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)

        _ ->
          :ok
      end

      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        2_000 ->
          try do
            Port.close(port)
          catch
            _, _ -> :ok
          end
      end
    end

    :ok
  end

  defp decode_json(raw) do
    {:ok, JSON.decode!(raw)}
  rescue
    _ -> :error
  end

  defp install_signal_handler(owner) do
    handler_id = {HelyxCLI.Dev.SignalHandler, make_ref()}

    Enum.each([:sigint, :sigterm, :sighup], fn sig ->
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
  def handle_event(signal, owner) when signal in [:sigint, :sigterm, :sighup] do
    send(owner, {:dev_signal, signal})
    {:ok, owner}
  end

  def handle_event(_other, owner), do: {:ok, owner}

  @impl true
  def handle_call(_req, owner), do: {:ok, :ok, owner}

  @impl true
  def handle_info(_msg, owner), do: {:ok, owner}
end
