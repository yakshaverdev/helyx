defmodule Helyx.Sandbox do
  @moduledoc """
  Wraps shell command `argv` with the host OS's native sandbox:

  - **macOS (`{:unix, :darwin}`):** `/usr/bin/sandbox-exec` (Seatbelt) restricting
    filesystem writes to `write_root` (resolved from `:repo_root`,
    `:default_root`, or `cwd`), linked git worktree admin/common directories
    under `write_root`, standard temporary/device paths (plus `TMPDIR` when set
    to an existing directory), and configured `:extra_write` paths; denying
    writes to `.git` (literal, including linked worktree `.git` pointer files),
    `.git/hooks`, `.git/config`, `.git/config.worktree`, `.git/commondir`, and
    `.git/gitdir`; and denying reads and writes to sensitive home credential
    paths (masking ancestor directories such as `~/.helyx` before re-allowing a
    worktree root inside them so sibling data like `~/.helyx/sessions` stays
    hidden).
  - **Linux (`{:unix, :linux}`):** `bwrap` (bubblewrap) mounting `/` read-only,
    fresh `/dev`, `/proc`, and private `--tmpfs /tmp` (plus `TMPDIR` when set to
    an existing directory other than `/tmp`), masking ancestor sensitive home
    directories (such as `~/.helyx`) with `--tmpfs` before bind-mounting
    existing `write_root`, linked git worktree admin/common directories under
    `write_root`, `:extra_write` directories, and read-only `:extra_read` paths
    (such as the session's background output folder); pinning `.git` as a mount
    point and remounting linked worktree `.git` files, `.git/hooks`,
    `.git/config`, `.git/config.worktree`, `.git/commondir`, and `.git/gitdir`
    read-only; masking host socket paths (`/run/user` when not an ancestor of a
    trusted writable root, Docker sockets, and system D-Bus sockets); and
    masking remaining existing sensitive home credential directories and files.
    Because Linux protection is mount-based, non-existent `.git/hooks` paths
    and nested repos or submodules are outside per-entry mount protection.

  When an explicit root (`:repo_root` or `:default_root`) is configured, `cwd`
  itself is not mounted writable and is not added to trusted roots — commands
  still run with `--chdir` to `cwd`, so a model-supplied `workdir` outside
  `write_root` remains read-only (unless masked) and cannot widen writable
  roots or suppress host masks.

  Network access is enabled by default (`network: false` disables it). Only
  `Helyx.Tool.Bash` uses `Helyx.Sandbox` — hook commands, MCP server launches,
  and harness-native tools are not wrapped.

  Configured via Core's `plugin_config:` key `:bash_sandbox` (falling back to
  `Application.get_env(:helyx_plugins, :bash_sandbox, :auto)`):

  - `:auto` (default) — sandbox when available on the host OS, otherwise log one
    warning per VM and fall back to running unsandboxed.
  - `:required` (or `[required: true]`) — fail closed and return
    `{:error, reason}` when no working native sandbox is available on the host.
  - `:off` or `[enabled: false]` — disable sandboxing and return `{:ok, argv}`
    unchanged.
  - keyword list — `:enabled` (boolean, default `true`), `:required` (boolean,
    default `false`), `:repo_root` (path), `:default_root` (fallback trusted
    root when `:repo_root` is unset), `:extra_write` (list of paths),
    `:extra_read` (list of paths), `:network` (boolean, default `true`).

  ### Build tool caches (`:extra_write`)

  Because writes outside the workspace, git worktree metadata, and temporary
  directories are blocked by default, configure `:extra_write` when commands
  need writable user-level caches such as `~/.cache`, `~/.npm`, `~/.hex`,
  `~/.mix`, or `~/.cargo`:

      config :helyx_plugins, :bash_sandbox,
        extra_write: ["~/.cache", "~/.npm", "~/.hex"]
  """

  require Logger

  @sandbox_exec "/usr/bin/sandbox-exec"
  @probe_key {__MODULE__, :bwrap_probe}
  @warn_key {__MODULE__, :warned}

  @sensitive_dirs [
    ".ssh",
    ".gnupg",
    ".aws",
    ".kube",
    ".config/gh",
    ".config/gcloud",
    ".helyx",
    ".docker",
    ".azure",
    ".claude",
    ".codex",
    ".password-store",
    ".local/share/keyrings"
  ]

  @sensitive_files [
    ".netrc",
    ".npmrc",
    ".git-credentials",
    ".pgpass",
    ".cargo/credentials.toml",
    ".config/git/credentials",
    ".pypirc"
  ]

  @host_sockets [
    "/var/run/docker.sock",
    "/run/docker.sock",
    "/run/dbus/system_bus_socket",
    "/var/run/dbus/system_bus_socket"
  ]

  @darwin_write_subpaths ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
  @darwin_write_literals ["/dev/null", "/dev/tty"]

  @doc """
  Returns `true` if a working native OS sandbox is available on this host.

  On Linux, probes `bwrap` with the exact base mount flags used at runtime once
  per VM and caches the result in `:persistent_term`.
  """
  @spec available?() :: boolean()
  def available? do
    case :os.type() do
      {:unix, :darwin} -> File.exists?(@sandbox_exec)
      {:unix, :linux} -> match?({:ok, _path}, bwrap_probe())
      _other -> false
    end
  end

  @doc """
  Wraps `argv` in the host OS's native sandbox for commands running in `cwd`.

  Returns `{:ok, argv}` unchanged when sandboxing is disabled via `:bash_sandbox`
  config or `opts`, or when `:required` is false and `cwd` is empty or no
  working sandbox is available on the host (logging a warning once per VM).
  Returns `{:error, reason}` when `:required` is true and `cwd` is empty or no
  working sandbox is available, or when configuration or paths are invalid.
  """
  @spec wrap([String.t()], Path.t(), keyword() | :off | :required) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def wrap(argv, cwd, opts \\ [])

  def wrap(argv, _cwd, :off) when is_list(argv), do: {:ok, argv}

  def wrap(argv, cwd, opts) when is_list(argv) and is_binary(cwd) do
    with {:ok, merged} <- merge_config(opts),
         :ok <- validate_opts(merged),
         :ok <- validate_no_nul(cwd) do
      do_wrap(argv, cwd, merged)
    end
  end

  defp do_wrap(argv, cwd, merged) do
    cond do
      Keyword.get(merged, :enabled, true) == false ->
        {:ok, argv}

      cwd == "" and Keyword.get(merged, :required, false) ->
        {:error, "sandbox required: working directory is empty"}

      cwd == "" ->
        {:ok, argv}

      true ->
        wrap_os(argv, cwd, merged)
    end
  end

  @doc """
  Wraps an isolated executable `argv` with strict host confinement: no network,
  no writable host paths, masked home/credentials, and read-only access to the
  executable itself. `mode` is `:auto` (default), `:required`, or `:off`.
  """
  @spec wrap_confined([String.t()], :auto | :required | :off, keyword()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def wrap_confined(argv, mode \\ :auto, opts \\ [])

  def wrap_confined(argv, :off, _opts) when is_list(argv), do: {:ok, argv}

  def wrap_confined([exe | _] = argv, mode, opts)
      when is_binary(exe) and mode in [:auto, :required] and is_list(opts) do
    os = Keyword.get(opts, :os, :os.type())
    wrap_confined_os(os, exe, argv, mode == :required, opts)
  end

  defp wrap_confined_os({:unix, :linux}, exe, argv, required?, opts) do
    case linux_confined_bwrap_probe(opts) do
      {:ok, bwrap} ->
        {:ok, confined_bwrap_args(bwrap, exe, argv)}

      {:unavailable, :missing} ->
        confined_unavailable("bwrap not found", argv, required?, opts)

      {:unavailable, {:probe_failed, code, detail}} ->
        confined_unavailable("bwrap unavailable (exit #{code}: #{detail})", argv, required?, opts)
    end
  end

  defp wrap_confined_os({:unix, :darwin}, exe, argv, required?, opts) do
    if sandbox_exec_exists?(opts) do
      {:ok, [@sandbox_exec, "-p", confined_seatbelt_profile(exe), "--" | argv]}
    else
      confined_unavailable("#{@sandbox_exec} not found", argv, required?, opts)
    end
  end

  defp wrap_confined_os(other, _exe, argv, required?, opts) do
    confined_unavailable("unsupported OS #{inspect(other)}", argv, required?, opts)
  end

  defp confined_bwrap_args(bwrap, exe, argv) do
    real_exe = resolve_realpath(exe)

    sys_binds =
      confined_sys_binds(["/usr", "/lib", "/lib64", "/lib32", "/etc/ld.so.cache"])

    exe_binds =
      [exe, real_exe]
      |> Enum.uniq()
      |> Enum.filter(&File.exists?/1)
      |> Enum.flat_map(&["--ro-bind", &1, &1])

    [
      bwrap,
      "--tmpfs",
      "/"
    ] ++
      sys_binds ++
      [
        "--dev",
        "/dev",
        "--tmpfs",
        "/tmp"
      ] ++
      exe_binds ++
      ["--unshare-net", "--unshare-pid", "--die-with-parent", "--chdir", "/tmp", "--" | argv]
  end

  defp confined_sys_binds(paths), do: Enum.flat_map(paths, &confined_sys_bind/1)

  defp confined_sys_bind(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        case File.read_link(path) do
          {:ok, target} -> ["--symlink", target, path]
          _other -> []
        end

      {:ok, %File.Stat{type: type}} when type in [:directory, :regular] ->
        ["--ro-bind", path, path]

      _other ->
        []
    end
  end

  defp confined_seatbelt_profile(exe) do
    real_exe = resolve_realpath(exe)
    exe_preds = Enum.uniq([exe, real_exe]) |> Enum.map(&sbpl_predicate({:literal, &1}))
    exe_clause = Enum.join(exe_preds, " ")

    Enum.join(
      [
        "(version 1)",
        "(deny default)",
        "(allow process-exec #{exe_clause})",
        "(allow sysctl-read)",
        "(allow file-read-metadata)",
        ~s[(allow file-read* (subpath "/usr/lib") (subpath "/System/Library") (subpath "/Library/Apple") (subpath "/dev") #{exe_clause})]
      ],
      "\n"
    )
  end

  defp resolve_realpath(path) do
    case Helyx.ProtectedPath.realpath(path) do
      {:ok, real} -> real
      _other -> path
    end
  end

  defp confined_unavailable(reason, _argv, true, _opts),
    do: {:error, "sandbox required: #{reason}"}

  defp confined_unavailable(reason, argv, false, opts) do
    warn_once("Helyx.Sandbox: #{reason}; running confined helper unsandboxed", opts)
    {:ok, argv}
  end

  @doc """
  Builds a macOS Seatbelt (SBPL) profile string for commands running in `cwd`.
  """
  @spec seatbelt_profile(Path.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def seatbelt_profile(cwd, opts \\ []) when is_binary(cwd) and is_list(opts) do
    with {:ok, ctx} <- resolve_inputs(cwd, opts) do
      {:ok, build_seatbelt_profile(ctx)}
    end
  end

  @doc """
  Builds a Linux `bwrap` command `argv` wrapping `argv` for commands running in `cwd`.
  """
  @spec bwrap_args([String.t()], Path.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def bwrap_args(argv, cwd, opts \\ [])
      when is_list(argv) and is_binary(cwd) and is_list(opts) do
    with {:ok, ctx} <- resolve_inputs(cwd, opts) do
      {:ok, build_bwrap_args(argv, ctx)}
    end
  end

  @doc false
  def bwrap_base_flags do
    # Share host PID ns (no --unshare-pid) for `kill -TERM -- -<group>`; host /proc stays visible.
    [
      "--die-with-parent",
      "--ro-bind",
      "/",
      "/",
      "--dev",
      "/dev",
      "--proc",
      "/proc",
      "--tmpfs",
      "/tmp"
    ]
  end

  @doc false
  def host_sockets, do: @host_sockets

  @doc false
  def reset_cache do
    :persistent_term.erase(@probe_key)
    :persistent_term.erase(@warn_key)
    :ok
  end

  defp build_seatbelt_profile(ctx) do
    {root_exp, root_real} = ctx.root
    root_paths = Enum.reject(Enum.uniq([root_exp, root_real]), &(&1 == "/"))
    git_paths = flatten_pairs(ctx.git)
    extra_paths = ctx.extra |> flatten_pairs() |> Enum.reject(&(&1 == "/"))
    extra_read_paths = ctx.extra_read |> flatten_pairs() |> Enum.reject(&(&1 == "/"))
    tmpdir_paths = darwin_tmpdir_paths(ctx.tmpdir)

    write_paths = Enum.uniq(root_paths ++ extra_paths ++ tmpdir_paths ++ git_paths)

    base_write_predicates =
      (Enum.map(@darwin_write_subpaths, &{:subpath, &1}) ++
         Enum.map(@darwin_write_literals, &{:literal, &1}) ++
         [{:subpath, "/dev/fd"}])
      |> Enum.map(&sbpl_predicate/1)

    depth_blocks = darwin_depth_blocks(ctx, write_paths, extra_read_paths)

    protected_deny_blocks =
      case darwin_protected_write_predicates(ctx) do
        [] -> []
        preds -> [sbpl_block("deny file-write*", preds)]
      end

    network_blocks = if ctx.network == false, do: ["(deny network*)"], else: []

    sections =
      [
        "(version 1)",
        "(allow default)",
        "(deny file-write*)",
        sbpl_block("allow file-write*", base_write_predicates)
      ] ++
        depth_blocks ++
        protected_deny_blocks ++
        network_blocks

    Enum.join(sections, "\n")
  end

  defp build_bwrap_args(argv, ctx) do
    {_cwd_exp, cwd_real} = ctx.cwd
    base = [ctx.bwrap | bwrap_base_flags()]
    write_targets = bwrap_write_targets(ctx)
    extra_read_targets = bwrap_extra_read_targets(ctx) -- write_targets
    target_set = MapSet.new(write_targets ++ extra_read_targets)

    mount_entries = bwrap_depth_entries(ctx, write_targets, extra_read_targets, target_set)
    mount_args = Enum.flat_map(mount_entries, &elem(&1, 3))
    protected_ro_binds = bwrap_protected_ro_binds(ctx, mount_entries)
    roots = bwrap_trusted_roots(ctx)
    socket_masks = bwrap_host_socket_masks(roots)
    network = if ctx.network == false, do: ["--unshare-net"], else: []

    base ++
      mount_args ++
      protected_ro_binds ++
      socket_masks ++
      network ++
      ["--chdir", cwd_real, "--" | argv]
  end

  defp wrap_os(argv, cwd, opts) do
    os = Keyword.get(opts, :os, :os.type())
    wrap_for_os(os, argv, cwd, opts)
  end

  defp wrap_for_os({:unix, :darwin}, argv, cwd, opts) do
    if sandbox_exec_exists?(opts) do
      with {:ok, profile} <- seatbelt_profile(cwd, opts) do
        {:ok, [@sandbox_exec, "-p", profile, "--" | argv]}
      end
    else
      handle_unavailable("#{@sandbox_exec} not found", argv, opts)
    end
  end

  defp wrap_for_os({:unix, :linux}, argv, cwd, opts) do
    case linux_bwrap_probe(opts) do
      {:ok, bwrap_path} ->
        bwrap_args(argv, cwd, Keyword.put_new(opts, :bwrap, bwrap_path))

      {:unavailable, :missing} ->
        handle_unavailable("bwrap not found", argv, opts)

      {:unavailable, {:probe_failed, code, detail}} ->
        handle_unavailable("bwrap unavailable (exit #{code}: #{detail})", argv, opts)
    end
  end

  defp wrap_for_os(other, argv, _cwd, opts) do
    handle_unavailable("unsupported OS #{inspect(other)}", argv, opts)
  end

  defp handle_unavailable(reason, argv, opts) do
    if Keyword.get(opts, :required, false) do
      {:error, "sandbox required: #{reason}"}
    else
      warn_once("Helyx.Sandbox: #{reason}; running bash unsandboxed", opts)
      {:ok, argv}
    end
  end

  defp sandbox_exec_exists?(opts) do
    case Keyword.fetch(opts, :sandbox_exec_exists?) do
      {:ok, fun} when is_function(fun, 0) -> fun.()
      {:ok, bool} when is_boolean(bool) -> bool
      :error -> File.exists?(@sandbox_exec)
    end
  end

  defp linux_confined_bwrap_probe(opts) do
    case Keyword.fetch(opts, :bwrap_probe) do
      {:ok, fun} when is_function(fun, 0) -> fun.()
      :error -> confined_bwrap_probe()
    end
  end

  defp confined_bwrap_probe do
    key = {@probe_key, :confined}

    case :persistent_term.get(key, :unprobed) do
      :unprobed ->
        result = run_confined_bwrap_probe()
        :persistent_term.put(key, result)
        result

      cached ->
        cached
    end
  end

  defp run_confined_bwrap_probe do
    case System.find_executable("bwrap") do
      nil ->
        {:unavailable, :missing}

      path ->
        true_bin = System.find_executable("true") || "/bin/true"
        [_bwrap | args] = confined_bwrap_args(path, true_bin, [true_bin])

        case System.cmd(path, args, stderr_to_stdout: true) do
          {_, 0} -> {:ok, path}
          {out, code} -> {:unavailable, {:probe_failed, code, String.trim(out)}}
        end
    end
  end

  defp linux_bwrap_probe(opts) do
    case Keyword.fetch(opts, :bwrap_probe) do
      {:ok, fun} when is_function(fun, 0) -> fun.()
      :error -> bwrap_probe()
    end
  end

  defp bwrap_probe do
    case :persistent_term.get(@probe_key, :unprobed) do
      :unprobed ->
        result = run_bwrap_probe()
        :persistent_term.put(@probe_key, result)
        result

      cached ->
        cached
    end
  end

  defp run_bwrap_probe do
    case System.find_executable("bwrap") do
      nil ->
        {:unavailable, :missing}

      path ->
        case System.cmd(path, bwrap_base_flags() ++ ["--", "true"], stderr_to_stdout: true) do
          {_, 0} -> {:ok, path}
          {out, code} -> {:unavailable, {:probe_failed, code, String.trim(out)}}
        end
    end
  end

  defp warn_once(message, opts) do
    key = Keyword.get(opts, :warn_key, @warn_key)

    if :persistent_term.get(key, false) == false do
      :persistent_term.put(key, true)
      Logger.warning(message)
    end
  end

  defp merge_config(opts) do
    core =
      if(Keyword.keyword?(opts), do: Keyword.get(opts, :core), else: nil) ||
        Helyx.PluginConfig.current_core()

    with {:ok, base} <-
           normalize_config(Helyx.PluginConfig.get(core, :bash_sandbox, :auto)),
         {:ok, override} <- normalize_opts(opts) do
      merged =
        Keyword.merge(base, override, fn
          :extra_read, a, b when is_list(a) and is_list(b) -> Enum.uniq(a ++ b)
          _key, _a, b -> b
        end)

      {:ok, merged}
    end
  end

  defp normalize_config(:off), do: {:ok, [enabled: false]}
  defp normalize_config(:auto), do: {:ok, [enabled: true, required: false]}
  defp normalize_config(:required), do: {:ok, [enabled: true, required: true]}

  defp normalize_config(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {:ok, opts}
    else
      {:error, "invalid :bash_sandbox config: expected :auto, :required, :off, or a keyword list"}
    end
  end

  defp normalize_config(other),
    do: {:error, "invalid :bash_sandbox config: #{inspect(other)}"}

  defp normalize_opts(:required), do: {:ok, [enabled: true, required: true]}

  defp normalize_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {:ok, opts}
    else
      {:error, "invalid sandbox options: expected a keyword list"}
    end
  end

  defp normalize_opts(other),
    do: {:error, "invalid sandbox options: #{inspect(other)}"}

  defp validate_opts(opts) do
    with :ok <- validate_boolean(opts, :enabled),
         :ok <- validate_boolean(opts, :required),
         :ok <- validate_boolean(opts, :network),
         :ok <- validate_optional_path(opts, :repo_root),
         :ok <- validate_optional_path(opts, :default_root),
         :ok <- validate_optional_path(opts, :home),
         :ok <- validate_optional_path(opts, :tmpdir),
         :ok <- validate_optional_path(opts, :bwrap),
         :ok <- validate_path_list(opts, :extra_write) do
      validate_path_list(opts, :extra_read)
    end
  end

  defp validate_boolean(opts, key) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, val} when is_boolean(val) -> :ok
      {:ok, _other} -> {:error, "sandbox option #{inspect(key)} must be a boolean"}
    end
  end

  defp validate_optional_path(opts, key) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, nil} -> :ok
      {:ok, path} when is_binary(path) -> validate_no_nul(path)
      {:ok, _other} -> {:error, "sandbox option #{inspect(key)} must be a path string"}
    end
  end

  defp validate_path_list(opts, key) do
    case Keyword.fetch(opts, key) do
      :error ->
        :ok

      {:ok, paths} when is_list(paths) ->
        Enum.reduce_while(paths, :ok, &validate_path_entry(&1, &2, key))

      {:ok, _other} ->
        {:error, "sandbox option #{inspect(key)} must be a list of path strings"}
    end
  end

  defp validate_path_entry(path, :ok, _key) when is_binary(path) do
    case validate_no_nul(path) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp validate_path_entry(_other, :ok, key) do
    {:halt, {:error, "sandbox option #{inspect(key)} must be a list of path strings"}}
  end

  defp validate_no_nul(path) do
    if String.contains?(path, <<0>>),
      do: {:error, "sandbox path cannot contain NUL bytes"},
      else: :ok
  end

  defp resolve_inputs(cwd, opts) do
    with {:ok, opts} <- normalize_opts(opts),
         :ok <- validate_no_nul(cwd),
         :ok <- validate_opts(opts),
         {cwd_exp, cwd_real} = cwd_pair = resolve_pair(cwd),
         write_root = resolve_write_root(cwd_exp, opts),
         :ok <- validate_no_nul(write_root) do
      {root_exp, root_real} = root_pair = resolve_pair(write_root)
      home = resolve_home(opts)
      home_pair = if home, do: resolve_pair(home), else: nil
      sensitive = resolve_sensitive(home_pair)
      extra = Enum.map(Keyword.get(opts, :extra_write, []), &resolve_pair/1)
      extra_read = Enum.map(Keyword.get(opts, :extra_read, []), &resolve_pair/1)
      tmpdir = resolve_tmpdir_pair(opts)

      base_write_reals =
        ([root_pair | extra] ++ List.wrap(tmpdir))
        |> Enum.map(&elem(&1, 1))
        |> Enum.reject(&(&1 == "/"))

      base_read_reals = Enum.map(extra_read, &elem(&1, 1))

      cwd_inside_root? = root_real != "/" and ancestor_or_equal?(root_real, cwd_real)

      cwd_masked? =
        path_masked?(cwd_real, sensitive, base_write_reals, base_read_reals)

      git_start_dirs =
        cond do
          root_real == "/" ->
            []

          cwd_inside_root? and not cwd_masked? ->
            Enum.uniq([root_exp, root_real, cwd_exp, cwd_real])

          true ->
            Enum.uniq([root_exp, root_real])
        end

      {git_worktrees, git_files} = git_worktree_info(git_start_dirs, home_pair, sensitive)
      regular_git = regular_git_dir_pairs(git_start_dirs)

      {:ok,
       %{
         cwd: cwd_pair,
         root: root_pair,
         extra: extra,
         extra_read: extra_read,
         git: git_worktrees,
         protected_git: Enum.uniq(regular_git ++ git_worktrees),
         protected_git_files: git_files,
         tmpdir: tmpdir,
         home: home,
         home_pair: home_pair,
         sensitive: sensitive,
         network: Keyword.get(opts, :network, true),
         bwrap: non_empty(Keyword.get(opts, :bwrap)) || "bwrap"
       }}
    end
  end

  defp bwrap_write_targets(ctx) do
    {_root_exp, root_real} = ctx.root
    primary = if root_real != "/" and File.dir?(root_real), do: [root_real], else: []
    git_dirs = Enum.map(ctx.git, &elem(&1, 1))
    extra_dirs = Enum.map(ctx.extra, &elem(&1, 1))
    tmpdir_dirs = bwrap_tmpdir_targets(ctx.tmpdir)

    (primary ++ git_dirs ++ tmpdir_dirs ++ extra_dirs)
    |> Enum.filter(&(&1 != "/" and File.dir?(&1)))
    |> Enum.uniq()
  end

  defp bwrap_trusted_roots(ctx) do
    pairs =
      ([ctx.root | ctx.extra] ++ List.wrap(ctx.tmpdir))
      |> Enum.filter(fn {_exp, real} -> real != "/" and File.dir?(real) end)

    pairs
    |> flatten_pairs()
    |> Enum.uniq()
  end

  defp bwrap_tmpdir_targets(nil), do: []

  defp bwrap_tmpdir_targets({_exp, real}) do
    if real not in ["/", "/tmp", realpath("/tmp")] and File.dir?(real), do: [real], else: []
  end

  defp bwrap_extra_read_targets(ctx) do
    tmp_roots = ["/", "/tmp", realpath("/tmp")]

    ctx.extra_read
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&(&1 not in tmp_roots and File.exists?(&1)))
    |> Enum.uniq()
  end

  defp bwrap_protected_ro_binds(ctx, mount_entries) do
    protected_git_reals =
      ctx.protected_git
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.reject(&(covering_priority(&1, mount_entries) == 0))

    git_ro = Enum.flat_map(protected_git_reals, &bwrap_git_ro_paths/1)

    git_file_ro =
      ctx.protected_git_files
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.reject(&(covering_priority(&1, mount_entries) == 0))

    (git_ro ++ git_file_ro)
    |> Enum.uniq()
    |> Enum.flat_map(&["--ro-bind", &1, &1])
  end

  defp covering_priority(path, mount_entries) do
    mount_entries
    |> Enum.filter(fn {_depth, _priority, entry_path, _args} ->
      ancestor_or_equal?(entry_path, path)
    end)
    |> List.last()
    |> case do
      {_depth, priority, _entry_path, _args} -> priority
      nil -> nil
    end
  end

  defp pinnable_dir?(path, write_targets) do
    path not in write_targets and real_dir?(path) and
      Enum.any?(write_targets, &ancestor_or_equal?(&1, path))
  end

  defp real_dir?(path) do
    match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))
  end

  defp bwrap_git_ro_paths(git_real) do
    hooks = resolve_contained_path(git_real, Path.join(git_real, "hooks"), :directory)

    files =
      Enum.flat_map(["config", "config.worktree", "commondir", "gitdir"], fn name ->
        resolve_contained_path(git_real, Path.join(git_real, name), :regular)
      end)

    hooks ++ files
  end

  defp resolve_contained_path(container_real, path, expected_type) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: ^expected_type}} ->
        real = realpath(path)
        if ancestor_or_equal?(container_real, real), do: [real], else: []

      {:ok, %File.Stat{type: :symlink}} ->
        real = realpath(path)

        if ancestor_or_equal?(container_real, real) and expected_type?(real, expected_type) do
          [real]
        else
          []
        end

      _other ->
        []
    end
  end

  defp expected_type?(path, :directory), do: File.dir?(path)
  defp expected_type?(path, :regular), do: regular_file?(path)

  defp bwrap_host_socket_masks(roots) do
    run_user_real = realpath("/run/user")

    run_user_mask =
      if File.dir?(run_user_real) and not ancestor_of_any?(["/run/user", run_user_real], roots) do
        ["--tmpfs", run_user_real]
      else
        []
      end

    socket_masks =
      @host_sockets
      |> Enum.filter(&File.exists?/1)
      |> Enum.map(&realpath/1)
      |> Enum.uniq()
      |> Enum.flat_map(&["--ro-bind", "/dev/null", &1])

    run_user_mask ++ socket_masks
  end

  defp darwin_protected_write_predicates(ctx) do
    git_preds =
      for {git_exp, git_real} <- ctx.protected_git,
          pred <- darwin_git_protected_predicates(git_exp, git_real),
          do: pred

    git_file_preds =
      for {file_exp, file_real} <- ctx.protected_git_files,
          path <- Enum.uniq([file_exp, file_real]),
          do: sbpl_predicate({:literal, path})

    Enum.uniq(git_preds ++ git_file_preds)
  end

  defp darwin_git_protected_predicates(git_exp, git_real) do
    dir_preds =
      for base <- Enum.uniq([git_exp, git_real]),
          do: sbpl_predicate({:literal, base})

    hooks_preds =
      for base <- Enum.uniq([git_exp, git_real]),
          path = Path.join(base, "hooks"),
          candidate <- [path | contained_realpath(git_real, path)],
          do: sbpl_predicate({:subpath, candidate})

    file_preds =
      for base <- Enum.uniq([git_exp, git_real]),
          name <- ["config", "config.worktree", "commondir", "gitdir"],
          path = Path.join(base, name),
          candidate <- [path | contained_realpath(git_real, path)],
          do: sbpl_predicate({:literal, candidate})

    dir_preds ++ hooks_preds ++ file_preds
  end

  defp contained_realpath(container_real, path) do
    real = realpath(path)
    if ancestor_or_equal?(container_real, real), do: [real], else: []
  end

  defp darwin_tmpdir_paths(nil), do: []

  defp darwin_tmpdir_paths({exp, real}) do
    if real != "/" and File.dir?(real), do: Enum.uniq([exp, real]), else: []
  end

  # Order sensitive masks, worktree read-only parent binds, extra_read binds,
  # and writable binds shallowest-first so deeper paths override shallower ones
  # (e.g. `--tmpfs ~/.helyx` -> `--ro-bind <worktree_root>` -> `--bind wt/sub`,
  # and `--bind $HOME` -> `--tmpfs ~/.claude` -> `--ro-bind ~/.claude/skills`).
  defp bwrap_depth_entries(ctx, write_targets, extra_read_targets, target_set) do
    sensitive = bwrap_sensitive_entries(ctx.sensitive, target_set)
    checkout_ro = bwrap_checkout_ro_entries(ctx, write_targets, target_set)
    ro_entries = Enum.map(extra_read_targets, &{path_depth(&1), 1, &1, ["--ro-bind", &1, &1]})
    rw_entries = Enum.map(write_targets, &{path_depth(&1), 2, &1, ["--bind", &1, &1]})

    base_entries =
      (sensitive ++ checkout_ro ++ ro_entries ++ rw_entries)
      |> Enum.sort_by(fn {depth, priority, _path, _args} -> {depth, priority} end)

    git_entries = bwrap_git_depth_entries(ctx, write_targets, target_set, base_entries)

    (base_entries ++ git_entries)
    |> Enum.sort_by(fn {depth, priority, _path, _args} -> {depth, priority} end)
  end

  defp bwrap_sensitive_entries(%{dirs: dirs, files: files}, target_set) do
    dir_entries =
      for {_exp, real} <- dirs,
          File.dir?(real),
          not MapSet.member?(target_set, real),
          do: {path_depth(real), 0, real, ["--tmpfs", real]}

    file_entries =
      for {_exp, real} <- files,
          File.regular?(real),
          not MapSet.member?(target_set, real),
          do: {path_depth(real), 0, real, ["--ro-bind", "/dev/null", real]}

    dir_entries ++ file_entries
  end

  # For a linked worktree session in a subfolder under a masked sensitive dir
  # (e.g. `~/.helyx/worktrees/wt1/sub`), keep its own worktree checkout root
  # readable so git reaches `<worktree>/.git` and parent repo files.
  defp bwrap_checkout_ro_entries(ctx, write_targets, target_set) do
    masked_dirs = masked_sensitive_dirs(ctx.sensitive, target_set)

    entries =
      for {_git_exp, git_real} <- ctx.protected_git_files,
          checkout_real = Path.dirname(git_real),
          File.dir?(checkout_real),
          not MapSet.member?(target_set, checkout_real),
          Enum.any?(write_targets, &strict_ancestor?(checkout_real, &1)),
          Enum.any?(masked_dirs, &strict_ancestor?(&1, checkout_real)),
          do:
            {path_depth(checkout_real), 1, checkout_real,
             ["--ro-bind", checkout_real, checkout_real]}

    Enum.uniq_by(entries, &elem(&1, 2))
  end

  # For each writable `.git` dir:
  # 1. Pin `.git` as a mount point at depth D (so `mv .git` fails) BEFORE depth
  #    D+1 mounts on `.git/worktrees`.
  # 2. Protect `.git/worktrees` at depth D+1 (`--ro-bind` when present, or
  #    `--tmpfs` when absent so a concurrently added first worktree on the host
  #    is hidden from a running sandbox), before a linked worktree's own
  #    `.git/worktrees/<name>` bind at depth D+2.
  defp bwrap_git_depth_entries(ctx, write_targets, target_set, base_entries) do
    writable_gits =
      ctx.protected_git
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.filter(&(covering_priority(&1, base_entries) == 2))

    pins =
      for git_real <- writable_gits,
          pinnable_dir?(git_real, write_targets),
          do: {path_depth(git_real), 2, git_real, ["--bind", git_real, git_real]}

    wt_protections =
      Enum.flat_map(writable_gits, &bwrap_git_worktrees_entry(&1, target_set))

    Enum.uniq_by(pins ++ wt_protections, &elem(&1, 2))
  end

  defp bwrap_git_worktrees_entry(git_real, target_set) do
    wt_path = Path.join(git_real, "worktrees")

    case File.lstat(wt_path) do
      {:ok, %File.Stat{type: :directory}} ->
        ro_worktree_entry(git_real, realpath(wt_path), target_set)

      {:ok, %File.Stat{type: :symlink}} ->
        real = realpath(wt_path)
        if File.dir?(real), do: ro_worktree_entry(git_real, real, target_set), else: []

      {:error, :enoent} ->
        if MapSet.member?(target_set, wt_path),
          do: [],
          else: [{path_depth(wt_path), 1, wt_path, ["--tmpfs", wt_path, "--remount-ro", wt_path]}]

      _other ->
        []
    end
  end

  defp ro_worktree_entry(git_real, real, target_set) do
    if ancestor_or_equal?(git_real, real) and not MapSet.member?(target_set, real),
      do: [{path_depth(real), 1, real, ["--ro-bind", real, real]}],
      else: []
  end

  defp masked_sensitive_dirs(%{dirs: dirs}, target_set) do
    for {_exp, real} <- dirs, not MapSet.member?(target_set, real), do: real
  end

  defp darwin_depth_blocks(ctx, write_paths, extra_read_paths) do
    write_reals =
      [ctx.root | ctx.extra ++ ctx.git ++ List.wrap(ctx.tmpdir)]
      |> Enum.map(&elem(&1, 1))
      |> Enum.reject(&(&1 == "/"))

    write_real_set = MapSet.new(write_reals)

    {sensitive_preds_by_depth, masked_dir_paths} =
      darwin_sensitive_by_depth(ctx.sensitive, write_real_set)

    {worktrees_ro_subpaths, wt_admin_write_denies} =
      darwin_worktree_rules(ctx, write_reals, write_real_set)

    reallow_read_paths =
      (worktrees_ro_subpaths ++
         extra_read_paths ++
         Enum.filter(write_paths, &under_any?(masked_dir_paths, &1)))
      |> Enum.uniq()

    reads_by_depth = Enum.group_by(reallow_read_paths, &path_depth/1)
    writes_by_depth = Enum.group_by(write_paths, &path_depth/1)
    write_denies_by_depth = Enum.group_by(wt_admin_write_denies, &path_depth/1)

    depths =
      (Map.keys(sensitive_preds_by_depth) ++
         Map.keys(reads_by_depth) ++
         Map.keys(writes_by_depth) ++
         Map.keys(write_denies_by_depth))
      |> Enum.uniq()
      |> Enum.sort()

    Enum.flat_map(depths, fn depth ->
      darwin_depth_section(
        Map.get(sensitive_preds_by_depth, depth, []),
        Map.get(write_denies_by_depth, depth, []),
        Map.get(reads_by_depth, depth, []),
        Map.get(writes_by_depth, depth, [])
      )
    end)
  end

  defp darwin_depth_section(deny_preds, write_deny_paths, read_paths, w_paths) do
    deny_blocks =
      if deny_preds == [] do
        []
      else
        [
          sbpl_block("deny file-read-data", deny_preds),
          sbpl_block("deny file-write*", deny_preds)
        ]
      end

    wt_deny_blocks =
      if write_deny_paths == [] do
        []
      else
        [
          sbpl_block(
            "deny file-write*",
            Enum.map(write_deny_paths, &sbpl_predicate({:subpath, &1}))
          )
        ]
      end

    read_blocks =
      if read_paths == [] do
        []
      else
        [
          sbpl_block(
            "allow file-read-data",
            Enum.map(read_paths, &sbpl_predicate({:subpath, &1}))
          )
        ]
      end

    write_blocks =
      if w_paths == [] do
        []
      else
        [sbpl_block("allow file-write*", Enum.map(w_paths, &sbpl_predicate({:subpath, &1})))]
      end

    deny_blocks ++ wt_deny_blocks ++ read_blocks ++ write_blocks
  end

  defp darwin_sensitive_by_depth(%{dirs: dirs, files: files}, write_real_set) do
    dir_items =
      for {exp, real} <- dirs,
          not MapSet.member?(write_real_set, real),
          path <- Enum.uniq([exp, real]),
          do: {path, sbpl_predicate({:subpath, path})}

    file_items =
      for {exp, real} <- files,
          not MapSet.member?(write_real_set, real),
          path <- Enum.uniq([exp, real]),
          do: {path, sbpl_predicate({:literal, path})}

    by_depth =
      (dir_items ++ file_items)
      |> Enum.uniq()
      |> Enum.group_by(fn {path, _pred} -> path_depth(path) end, fn {_path, pred} -> pred end)

    {by_depth, Enum.map(dir_items, &elem(&1, 0))}
  end

  defp darwin_worktree_rules(ctx, write_reals, write_real_set) do
    masked_dirs = masked_sensitive_dirs(ctx.sensitive, write_real_set)

    checkout_subpaths =
      for {git_exp, git_real} <- ctx.protected_git_files,
          checkout_real = Path.dirname(git_real),
          not MapSet.member?(write_real_set, checkout_real),
          Enum.any?(write_reals, &strict_ancestor?(checkout_real, &1)),
          Enum.any?(masked_dirs, &strict_ancestor?(&1, checkout_real)),
          path <- Enum.uniq([Path.dirname(git_exp), checkout_real]),
          do: path

    admin_write_denies =
      for {git_exp, git_real} <- ctx.protected_git,
          base <- Enum.uniq([git_exp, git_real]),
          path = Path.join(base, "worktrees"),
          candidate <- [path | contained_realpath(git_real, path)],
          not MapSet.member?(write_real_set, realpath(candidate)),
          do: candidate

    {Enum.uniq(checkout_subpaths), Enum.uniq(admin_write_denies)}
  end

  defp resolve_sensitive(nil), do: %{dirs: [], files: []}

  defp resolve_sensitive({home_exp, _home_real}) do
    %{
      dirs: Enum.map(@sensitive_dirs, &resolve_pair(Path.join(home_exp, &1))),
      files: Enum.map(@sensitive_files, &resolve_pair(Path.join(home_exp, &1)))
    }
  end

  defp path_masked?(path, %{dirs: dirs}, write_reals, read_reals) do
    target_set = MapSet.new(write_reals ++ read_reals)

    mask_entries =
      for {_exp, real} <- dirs,
          not MapSet.member?(target_set, real),
          do: {path_depth(real), 0, real}

    allow_entries =
      Enum.map(read_reals, &{path_depth(&1), 1, &1}) ++
        Enum.map(write_reals, &{path_depth(&1), 2, &1})

    (mask_entries ++ allow_entries)
    |> Enum.filter(fn {_depth, _priority, entry_path} -> ancestor_or_equal?(entry_path, path) end)
    |> Enum.sort_by(fn {depth, priority, _path} -> {depth, priority} end)
    |> List.last()
    |> case do
      {_depth, 0, _entry_path} -> true
      _other -> false
    end
  end

  defp under_any?(ancestors, path), do: Enum.any?(ancestors, &strict_ancestor?(&1, path))

  defp path_depth(path), do: length(Path.split(path))

  defp regular_git_dir_pairs(start_dirs) do
    start_dirs
    |> Enum.uniq()
    |> Enum.flat_map(&find_regular_git_dir/1)
    |> Enum.uniq()
  end

  defp find_regular_git_dir(dir) do
    git_path = Path.join(dir, ".git")

    case File.lstat(git_path) do
      {:ok, %File.Stat{type: :directory}} ->
        [{git_path, realpath(git_path)}]

      {:ok, %File.Stat{type: :regular}} ->
        []

      {:ok, %File.Stat{type: :symlink}} ->
        git_real = realpath(git_path)
        dir_real = realpath(dir)

        if File.dir?(git_real) and ancestor_or_equal?(dir_real, git_real) do
          [{git_path, git_real}]
        else
          []
        end

      _other ->
        parent = Path.dirname(dir)
        if parent == dir, do: [], else: find_regular_git_dir(parent)
    end
  end

  defp git_worktree_info(start_dirs, home_pair, sensitive) do
    {dirs, files} =
      start_dirs
      |> Enum.uniq()
      |> Enum.reduce({[], []}, fn dir, {dirs_acc, files_acc} ->
        case find_git_worktree_pairs(dir, home_pair, sensitive) do
          {wt_dirs, git_file_pair} -> {dirs_acc ++ wt_dirs, [git_file_pair | files_acc]}
          nil -> {dirs_acc, files_acc}
        end
      end)

    {Enum.uniq(dirs), Enum.uniq(files)}
  end

  defp find_git_worktree_pairs(dir, home_pair, sensitive) do
    git_path = Path.join(dir, ".git")

    cond do
      regular_file?(git_path) ->
        parse_git_file(git_path, dir, home_pair, sensitive)

      File.dir?(git_path) ->
        nil

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: nil, else: find_git_worktree_pairs(parent, home_pair, sensitive)
    end
  end

  defp regular_file?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  # Only grant writes to a verified linked worktree: `gitdir` must sit under
  # `<common>/worktrees/<name>`, `<common>/HEAD` must exist, and
  # `<gitdir>/gitdir` must point back to this `.git` file (which a sandboxed
  # command cannot forge outside already-writable paths). Also reject `/` and
  # any path equal to/above `HOME` or overlapping sensitive credential paths.
  defp parse_git_file(git_path, dir, home_pair, sensitive) do
    dir_real = realpath(dir)

    with {:ok, content} <- File.read(git_path),
         "gitdir:" <> rest <- first_trimmed_line(content),
         raw when raw != "" <- String.trim(rest),
         false <- String.contains?(raw, <<0>>),
         gitdir_exp = resolve_relative_to(raw, dir_real),
         gitdir_real = realpath(gitdir_exp),
         true <- File.dir?(gitdir_real),
         "worktrees" <- Path.basename(Path.dirname(gitdir_real)),
         common_real = Path.dirname(Path.dirname(gitdir_real)),
         raw_common_exp = Path.dirname(Path.dirname(gitdir_exp)),
         common_exp =
           if(realpath(raw_common_exp) == common_real, do: raw_common_exp, else: common_real),
         true <- valid_linked_worktree?(dir_real, gitdir_real, common_real),
         pairs = [{common_exp, common_real}, {gitdir_exp, gitdir_real}],
         true <- Enum.all?(pairs, &safe_git_pair?(&1, home_pair, sensitive)) do
      {pairs, {git_path, realpath(git_path)}}
    else
      # Always protect any regular `.git` pointer file read-only even when
      # worktree validation refuses to grant write access to its target.
      _ -> {[], {git_path, realpath(git_path)}}
    end
  end

  defp valid_linked_worktree?(dir, gitdir_real, common_real) do
    File.dir?(common_real) and
      File.regular?(Path.join(common_real, "HEAD")) and
      valid_worktree_backpointer?(dir, gitdir_real)
  end

  defp valid_worktree_backpointer?(dir, gitdir_real) do
    expected = Path.join(realpath(dir), ".git")

    with {:ok, content} <- File.read(Path.join(gitdir_real, "gitdir")),
         back when back != "" <- first_trimmed_line(content),
         false <- String.contains?(back, <<0>>) do
      back_abs = resolve_relative_to(back, gitdir_real)
      Path.join(realpath(Path.dirname(back_abs)), Path.basename(back_abs)) == expected
    else
      _ -> false
    end
  end

  defp safe_git_pair?({exp, real}, home_pair, sensitive) do
    exp != "/" and real != "/" and
      not overlaps_home_or_sensitive?(exp, real, home_pair, sensitive)
  end

  defp overlaps_home_or_sensitive?(_exp, _real, nil, _sensitive), do: false

  defp overlaps_home_or_sensitive?(exp, real, {home_exp, home_real}, %{dirs: dirs, files: files}) do
    candidates = [exp, real]

    ancestor_of_any?(candidates, [home_exp, home_real]) or
      Enum.any?(dirs ++ files, fn {s_exp, s_real} ->
        sensitive = [s_exp, s_real]
        ancestor_of_any?(candidates, sensitive) or ancestor_of_any?(sensitive, candidates)
      end)
  end

  defp first_trimmed_line(content) do
    content
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.trim()
  end

  defp resolve_relative_to(raw, base) do
    if Path.type(raw) == :absolute do
      Path.expand(raw)
    else
      Path.expand(Path.join(base, raw))
    end
  end

  defp sbpl_block(head, predicates) do
    body = Enum.map_join(predicates, "\n", &("  " <> &1))
    "(#{head}\n#{body})"
  end

  defp sbpl_predicate({kind, path}), do: "(#{kind} #{escape_sbpl(path)})"

  defp escape_sbpl(path) when is_binary(path) do
    escaped =
      path
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    ~s("#{escaped}")
  end

  defp resolve_write_root(cwd_exp, opts) do
    non_empty(Keyword.get(opts, :repo_root)) ||
      non_empty(Keyword.get(opts, :default_root)) ||
      cwd_exp
  end

  defp resolve_home(opts) do
    case Keyword.fetch(opts, :home) do
      {:ok, nil} -> nil
      {:ok, ""} -> nil
      {:ok, home} when is_binary(home) -> home
      :error -> non_empty(System.get_env("HOME")) || non_empty(System.user_home())
    end
  end

  defp resolve_tmpdir_pair(opts) do
    tmpdir =
      case Keyword.fetch(opts, :tmpdir) do
        {:ok, nil} -> nil
        {:ok, ""} -> nil
        {:ok, dir} when is_binary(dir) -> dir
        :error -> non_empty(System.get_env("TMPDIR"))
      end

    if tmpdir, do: resolve_pair(tmpdir), else: nil
  end

  defp non_empty(value) when is_binary(value) and value != "", do: value
  defp non_empty(_other), do: nil

  defp flatten_pairs(pairs) do
    Enum.flat_map(pairs, fn {exp, real} -> Enum.uniq([exp, real]) end)
  end

  defp resolve_pair(path) when is_binary(path) do
    exp = Path.expand(path)
    {exp, realpath(exp)}
  end

  defp ancestor_of_any?(candidates, targets) do
    Enum.any?(candidates, fn candidate ->
      Enum.any?(targets, &ancestor_or_equal?(candidate, &1))
    end)
  end

  defp strict_ancestor?(ancestor, path) do
    anc_parts = Path.split(ancestor)
    path_parts = Path.split(path)

    length(anc_parts) < length(path_parts) and
      Enum.take(path_parts, length(anc_parts)) == anc_parts
  end

  defp ancestor_or_equal?(ancestor, path) do
    anc_parts = Path.split(ancestor)
    path_parts = Path.split(path)

    length(anc_parts) <= length(path_parts) and
      Enum.take(path_parts, length(anc_parts)) == anc_parts
  end

  defp realpath(path) do
    case Helyx.ProtectedPath.realpath(path) do
      {:ok, resolved} -> resolved
      {:error, :symlink_loop} -> path
    end
  end
end
