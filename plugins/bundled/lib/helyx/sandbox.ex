defmodule Helyx.Sandbox do
  @moduledoc """
  Wraps shell command `argv` with the host OS's native sandbox:

  - **macOS (`{:unix, :darwin}`):** `/usr/bin/sandbox-exec` (Seatbelt) restricting
    filesystem writes to `write_root` (resolved from `:repo_root`,
    `:approval_hook`'s `:repo_root`, `:default_root`, or `cwd`), linked git
    worktree admin/common directories under `write_root`, standard
    temporary/device paths (plus `TMPDIR` when set to an existing directory),
    and configured `:extra_write` paths; denying writes to `.git` (literal,
    including linked worktree `.git` pointer files), `.git/hooks`,
    `.git/config`, `<write_root>/.helyx` (literal), and
    `<write_root>/.helyx/safe_mode`; and denying both reads and writes to
    sensitive home credential paths unless they are ancestors of a writable
    directory.
  - **Linux (`{:unix, :linux}`):** `bwrap` (bubblewrap) mounting `/` read-only,
    fresh `/dev`, `/proc`, and private `--tmpfs /tmp` (plus `TMPDIR` when set to
    an existing directory other than `/tmp`), bind-mounting existing
    `write_root`, linked git worktree admin/common directories under
    `write_root`, `:extra_write` directories, and read-only `:extra_read` paths
    (such as the session's background output folder); pinning `.git` and
    `<write_root>/.helyx` as mount points and remounting linked worktree `.git`
    files, `.git/hooks`, `.git/config`, and `<write_root>/.helyx/safe_mode`
    read-only; masking host socket paths (`/run/user` when not an ancestor of a
    trusted writable root, Docker sockets, and system D-Bus sockets); and
    masking existing sensitive home credential
    directories and files unless they are ancestors of a writable directory.
    Because Linux protection is mount-based, non-existent `.git/hooks` or
    `.helyx/safe_mode` paths and nested repos or submodules are outside
    per-entry mount protection.

  When an explicit root (`:repo_root`, `:approval_hook`'s `:repo_root`, or
  `:default_root`) is configured, `cwd` itself is not mounted writable and is
  not added to trusted roots — commands still run with `--chdir` to `cwd`, so
  a model-supplied `workdir` outside `write_root` remains read-only (unless
  masked) and cannot widen writable roots or suppress host masks.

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
  @max_links 40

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
  Returns `true` when `:bash_sandbox` is enabled and a working native OS
  sandbox is available on this host.
  """
  @spec active?(Helyx.Core.name() | nil) :: boolean()
  def active?(core \\ nil) do
    core = core || Helyx.PluginConfig.current_core()

    case Helyx.PluginConfig.get(core, :bash_sandbox, :auto) do
      :off -> false
      opts when is_list(opts) -> Keyword.get(opts, :enabled, true) != false and available?()
      _other -> available?()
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

    extra_paths =
      ctx.extra
      |> flatten_pairs()
      |> Enum.reject(&(&1 == "/"))

    tmpdir_paths = darwin_tmpdir_paths(ctx.tmpdir)

    trusted_roots = (root_paths ++ extra_paths ++ tmpdir_paths) |> Enum.uniq()
    write_paths = (trusted_roots ++ git_paths) |> Enum.uniq()

    write_predicates =
      (Enum.map(write_paths, &{:subpath, &1}) ++
         Enum.map(@darwin_write_subpaths, &{:subpath, &1}) ++
         Enum.map(@darwin_write_literals, &{:literal, &1}) ++
         [{:subpath, "/dev/fd"}])
      |> Enum.uniq()
      |> Enum.map(&sbpl_predicate/1)

    protected_deny_blocks =
      case darwin_protected_write_predicates(ctx) do
        [] -> []
        preds -> [sbpl_block("deny file-write*", preds)]
      end

    deny_blocks =
      case darwin_sensitive_predicates(ctx.home, trusted_roots) do
        [] ->
          []

        preds ->
          [
            sbpl_block("deny file-read-data", preds),
            sbpl_block("deny file-write*", preds)
          ]
      end

    network_blocks = if ctx.network == false, do: ["(deny network*)"], else: []

    sections =
      [
        "(version 1)",
        "(allow default)",
        "(deny file-write*)",
        sbpl_block("allow file-write*", write_predicates)
      ] ++ protected_deny_blocks ++ deny_blocks ++ network_blocks

    Enum.join(sections, "\n")
  end

  defp build_bwrap_args(argv, ctx) do
    {_cwd_exp, cwd_real} = ctx.cwd
    base = [ctx.bwrap | bwrap_base_flags()]
    write_targets = bwrap_write_targets(ctx)
    write_binds = Enum.flat_map(write_targets, &["--bind", &1, &1])
    extra_read_binds = bwrap_extra_read_binds(ctx)
    protected_ro_binds = bwrap_protected_ro_binds(ctx, write_targets)
    roots = bwrap_trusted_roots(ctx)
    socket_masks = bwrap_host_socket_masks(roots)
    sensitive_masks = bwrap_sensitive_masks(ctx.home, roots)
    network = if ctx.network == false, do: ["--unshare-net"], else: []

    base ++
      write_binds ++
      extra_read_binds ++
      protected_ro_binds ++
      socket_masks ++
      sensitive_masks ++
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
      cwd_inside_root? = root_real != "/" and ancestor_or_equal?(root_real, cwd_real)

      git_start_dirs =
        cond do
          root_real == "/" -> []
          cwd_inside_root? -> Enum.uniq([root_exp, root_real, cwd_exp, cwd_real])
          true -> Enum.uniq([root_exp, root_real])
        end

      {git_worktrees, git_files} = git_worktree_info(git_start_dirs, home)
      regular_git = regular_git_dir_pairs(git_start_dirs)

      {:ok,
       %{
         cwd: cwd_pair,
         root: root_pair,
         extra: Enum.map(Keyword.get(opts, :extra_write, []), &resolve_pair/1),
         extra_read: Enum.map(Keyword.get(opts, :extra_read, []), &resolve_pair/1),
         git: git_worktrees,
         protected_git: Enum.uniq(regular_git ++ git_worktrees),
         protected_git_files: git_files,
         tmpdir: resolve_tmpdir_pair(opts),
         home: home,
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

  defp bwrap_extra_read_binds(ctx) do
    tmp_roots = ["/", "/tmp", realpath("/tmp")]

    ctx.extra_read
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&(&1 not in tmp_roots and File.exists?(&1)))
    |> Enum.uniq()
    |> Enum.flat_map(&["--ro-bind", &1, &1])
  end

  defp bwrap_protected_ro_binds(ctx, write_targets) do
    protected_git_reals =
      ctx.protected_git
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()

    git_pins = Enum.filter(protected_git_reals, &pinnable_dir?(&1, write_targets))
    git_ro = Enum.flat_map(protected_git_reals, &bwrap_git_ro_paths/1)

    git_file_ro =
      ctx.protected_git_files
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()

    {_root_exp, root_real} = ctx.root
    safe_mode_ro = bwrap_safe_mode_ro_paths(root_real)

    helyx_pins =
      if safe_mode_ro != [] do
        root_real
        |> Path.join(".helyx")
        |> then(&resolve_contained_path(root_real, &1, :directory))
        |> Enum.filter(&pinnable_dir?(&1, write_targets))
      else
        []
      end

    parent_pins =
      (git_pins ++ helyx_pins)
      |> Enum.uniq()
      |> Enum.flat_map(&["--bind", &1, &1])

    ro_binds =
      (git_ro ++ git_file_ro ++ safe_mode_ro)
      |> Enum.uniq()
      |> Enum.flat_map(&["--ro-bind", &1, &1])

    parent_pins ++ ro_binds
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

  defp bwrap_safe_mode_ro_paths("/"), do: []

  defp bwrap_safe_mode_ro_paths(root_real) do
    resolve_contained_path(root_real, Path.join([root_real, ".helyx", "safe_mode"]), :regular)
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

    {root_exp, root_real} = ctx.root

    helyx_dir_preds =
      for root <- Enum.uniq([root_exp, root_real]),
          root != "/",
          path = Path.join(root, ".helyx"),
          candidate <- [path | contained_realpath(root_real, path)],
          do: sbpl_predicate({:literal, candidate})

    safe_mode_preds =
      for root <- Enum.uniq([root_exp, root_real]),
          root != "/",
          path = Path.join([root, ".helyx", "safe_mode"]),
          candidate <- [path | contained_realpath(root_real, path)],
          do: sbpl_predicate({:literal, candidate})

    Enum.uniq(git_preds ++ git_file_preds ++ helyx_dir_preds ++ safe_mode_preds)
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

  defp bwrap_sensitive_masks(nil, _roots), do: []

  defp bwrap_sensitive_masks(home, roots) do
    {home_exp, _home_real} = resolve_pair(home)

    dir_masks =
      for rel <- @sensitive_dirs,
          exp = Path.join(home_exp, rel),
          real = realpath(exp),
          File.dir?(real),
          not ancestor_of_any?([exp, real], roots),
          do: ["--tmpfs", real]

    file_masks =
      for rel <- @sensitive_files,
          exp = Path.join(home_exp, rel),
          real = realpath(exp),
          File.regular?(real),
          not ancestor_of_any?([exp, real], roots),
          do: ["--ro-bind", "/dev/null", real]

    List.flatten(dir_masks ++ file_masks)
  end

  defp darwin_sensitive_predicates(nil, _roots), do: []

  defp darwin_sensitive_predicates(home, roots) do
    {home_exp, _home_real} = resolve_pair(home)

    dir_preds =
      for rel <- @sensitive_dirs,
          exp = Path.join(home_exp, rel),
          real = realpath(exp),
          not ancestor_of_any?([exp, real], roots),
          path <- Enum.uniq([exp, real]),
          do: sbpl_predicate({:subpath, path})

    file_preds =
      for rel <- @sensitive_files,
          exp = Path.join(home_exp, rel),
          real = realpath(exp),
          not ancestor_of_any?([exp, real], roots),
          path <- Enum.uniq([exp, real]),
          do: sbpl_predicate({:literal, path})

    Enum.uniq(dir_preds ++ file_preds)
  end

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

  defp git_worktree_info(start_dirs, home) do
    {dirs, files} =
      start_dirs
      |> Enum.uniq()
      |> Enum.reduce({[], []}, fn dir, {dirs_acc, files_acc} ->
        case find_git_worktree_pairs(dir, home) do
          {wt_dirs, git_file_pair} -> {dirs_acc ++ wt_dirs, [git_file_pair | files_acc]}
          nil -> {dirs_acc, files_acc}
        end
      end)

    {Enum.uniq(dirs), Enum.uniq(files)}
  end

  defp find_git_worktree_pairs(dir, home) do
    git_path = Path.join(dir, ".git")

    cond do
      regular_file?(git_path) ->
        parse_git_file(git_path, dir, home)

      File.dir?(git_path) ->
        nil

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: nil, else: find_git_worktree_pairs(parent, home)
    end
  end

  defp regular_file?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  # Only grant writes to a verified linked worktree: `gitdir` must sit under
  # `<commondir>/worktrees/<name>`, `<commondir>/HEAD` must exist, and
  # `<gitdir>/gitdir` must point back to this `.git` file (which a sandboxed
  # command cannot forge outside already-writable paths). Also reject `/` and
  # any path equal to/above `HOME` or overlapping sensitive credential paths.
  defp parse_git_file(git_path, dir, home) do
    dir_real = realpath(dir)

    with {:ok, content} <- File.read(git_path),
         "gitdir:" <> rest <- first_trimmed_line(content),
         raw when raw != "" <- String.trim(rest),
         false <- String.contains?(raw, <<0>>),
         gitdir_exp = resolve_relative_to(raw, dir_real),
         gitdir_real = realpath(gitdir_exp),
         true <- File.dir?(gitdir_real),
         common_raw when is_binary(common_raw) <- read_commondir_raw(gitdir_real),
         common_exp = resolve_relative_to(common_raw, gitdir_exp),
         common_real = realpath(resolve_relative_to(common_raw, gitdir_real)),
         true <- valid_linked_worktree?(dir_real, gitdir_real, common_real),
         pairs = [{common_exp, common_real}, {gitdir_exp, gitdir_real}],
         true <- Enum.all?(pairs, &safe_git_pair?(&1, home)) do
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
      Path.dirname(gitdir_real) == Path.join(common_real, "worktrees") and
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

  defp safe_git_pair?({exp, real}, home) do
    exp != "/" and real != "/" and
      not overlaps_home_or_sensitive?(exp, real, home)
  end

  defp overlaps_home_or_sensitive?(_exp, _real, nil), do: false

  defp overlaps_home_or_sensitive?(exp, real, home) do
    {home_exp, home_real} = resolve_pair(home)
    candidates = [exp, real]

    ancestor_of_any?(candidates, [home_exp, home_real]) or
      Enum.any?(@sensitive_dirs ++ @sensitive_files, fn rel ->
        s_exp = Path.join(home_exp, rel)
        s_real = realpath(s_exp)
        sensitive = [s_exp, s_real]
        ancestor_of_any?(candidates, sensitive) or ancestor_of_any?(sensitive, candidates)
      end)
  end

  defp read_commondir_raw(gitdir) do
    with {:ok, content} <- File.read(Path.join(gitdir, "commondir")),
         raw when raw != "" <- first_trimmed_line(content),
         false <- String.contains?(raw, <<0>>) do
      raw
    else
      _ -> nil
    end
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
    core = Keyword.get(opts, :core) || Helyx.PluginConfig.current_core()

    non_empty(Keyword.get(opts, :repo_root)) ||
      approval_repo_root(core) ||
      non_empty(Keyword.get(opts, :default_root)) ||
      cwd_exp
  end

  defp approval_repo_root(core) do
    with env when is_list(env) <- Helyx.PluginConfig.get(core, :approval_hook),
         true <- Keyword.keyword?(env),
         root when is_binary(root) and root != "" <- Keyword.get(env, :repo_root) do
      root
    else
      _ -> nil
    end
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

  defp ancestor_or_equal?(ancestor, path) do
    anc_parts = Path.split(ancestor)
    path_parts = Path.split(path)

    length(anc_parts) <= length(path_parts) and
      Enum.take(path_parts, length(anc_parts)) == anc_parts
  end

  # Resolves `.`, `..`, and symlinks from the left; non-existent tail components stay intact.
  defp realpath(path), do: walk(Path.split(path), "/", 0)

  defp walk([], acc, _links), do: acc
  defp walk(["/" | rest], _acc, links), do: walk(rest, "/", links)
  defp walk(["." | rest], acc, links), do: walk(rest, acc, links)
  defp walk([".." | rest], acc, links), do: walk(rest, Path.dirname(acc), links)

  defp walk([part | rest], acc, links) do
    next = Path.join(acc, part)

    case File.read_link(next) do
      {:ok, target} when links < @max_links ->
        full_target = if Path.type(target) == :absolute, do: target, else: Path.join(acc, target)
        walk(Path.split(full_target) ++ rest, "/", links + 1)

      _other ->
        walk(rest, next, links)
    end
  end
end
