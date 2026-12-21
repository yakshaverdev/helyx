defmodule Helyx.Sandbox do
  @moduledoc """
  Wraps shell command `argv` with the host OS's native sandbox:

  - **macOS (`{:unix, :darwin}`):** `/usr/bin/sandbox-exec` (Seatbelt) restricting
    filesystem writes to `write_root`, `cwd`, linked git worktree admin/common
    directories, standard temporary/device paths (plus `TMPDIR` when set to an
    existing directory), and configured `:extra_write` paths, while denying both
    reads and writes to sensitive home credential paths unless they are ancestors
    of a writable directory.
  - **Linux (`{:unix, :linux}`):** `bwrap` (bubblewrap) mounting `/` read-only,
    fresh `/dev` and `/proc`, shared `/tmp` (or `--tmpfs /tmp` if `/tmp` does not
    exist) plus `TMPDIR` when outside `/tmp`, bind-mounting existing `write_root`,
    `cwd` (when outside `write_root`), linked git worktree admin/common
    directories, and `:extra_write` directories, and masking existing sensitive
    home credential directories and files unless they are ancestors of a writable
    directory.

  Configured via `Application.get_env(:helyx_plugins, :bash_sandbox, :auto)`:

  - `:auto` (default) — sandbox when available on the host OS, otherwise log one
    warning per VM and run unsandboxed.
  - `:off` or `[enabled: false]` — disable sandboxing and return `{:ok, argv}`
    unchanged.
  - keyword list — `:enabled` (boolean, default `true`), `:repo_root` (path),
    `:extra_write` (list of paths), `:network` (boolean, default `true`).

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
    ".azure"
  ]

  @sensitive_files [
    ".netrc",
    ".npmrc",
    ".git-credentials",
    ".pgpass"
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
  config or `opts`, when `cwd` is empty, or when no working sandbox is available
  on the host (logging a warning once per VM). Returns `{:error, reason}` when
  configuration or paths are invalid.
  """
  @spec wrap([String.t()], Path.t(), keyword() | :off) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def wrap(argv, cwd, opts \\ [])

  def wrap(argv, _cwd, :off) when is_list(argv), do: {:ok, argv}
  def wrap(argv, "", _opts) when is_list(argv), do: {:ok, argv}

  def wrap(argv, cwd, opts) when is_list(argv) and is_binary(cwd) do
    with {:ok, merged} <- merge_config(opts),
         :ok <- validate_opts(merged),
         :ok <- validate_no_nul(cwd) do
      if Keyword.get(merged, :enabled, true) == false do
        {:ok, argv}
      else
        wrap_os(argv, cwd, merged)
      end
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
    tmp_args = if File.dir?("/tmp"), do: ["--bind", "/tmp", "/tmp"], else: ["--tmpfs", "/tmp"]

    # Share host PID ns (no --unshare-pid) for `kill -TERM -- -<group>`; host /proc stays visible.
    [
      "--die-with-parent",
      "--ro-bind",
      "/",
      "/",
      "--dev",
      "/dev",
      "--proc",
      "/proc"
    ] ++ tmp_args
  end

  @doc false
  def reset_cache do
    :persistent_term.erase(@probe_key)
    :persistent_term.erase(@warn_key)
    :ok
  end

  defp build_seatbelt_profile(ctx) do
    {cwd_exp, cwd_real} = ctx.cwd
    {root_exp, root_real} = ctx.root
    git_paths = flatten_pairs(ctx.git)

    extra_paths =
      ctx.extra
      |> flatten_pairs()
      |> Enum.reject(&(&1 == "/"))

    tmpdir_paths = darwin_tmpdir_paths(ctx.tmpdir)

    trusted_roots =
      ([root_exp, root_real, cwd_exp, cwd_real] ++ extra_paths ++ tmpdir_paths) |> Enum.uniq()

    write_paths = (trusted_roots ++ git_paths) |> Enum.uniq()

    write_predicates =
      (Enum.map(write_paths, &{:subpath, &1}) ++
         Enum.map(@darwin_write_subpaths, &{:subpath, &1}) ++
         Enum.map(@darwin_write_literals, &{:literal, &1}) ++
         [{:subpath, "/dev/fd"}])
      |> Enum.uniq()
      |> Enum.map(&sbpl_predicate/1)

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
      ] ++ deny_blocks ++ network_blocks

    Enum.join(sections, "\n")
  end

  defp build_bwrap_args(argv, ctx) do
    {_cwd_exp, cwd_real} = ctx.cwd
    base = [ctx.bwrap | bwrap_base_flags()]
    write_targets = bwrap_write_targets(ctx)
    write_binds = Enum.flat_map(write_targets, &["--bind", &1, &1])
    roots = bwrap_trusted_roots(ctx)
    sensitive_masks = bwrap_sensitive_masks(ctx.home, roots)
    network = if ctx.network == false, do: ["--unshare-net"], else: []

    base ++ write_binds ++ sensitive_masks ++ network ++ ["--chdir", cwd_real, "--" | argv]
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
      warn_once("Helyx.Sandbox: #{@sandbox_exec} not found; running bash unsandboxed", opts)
      {:ok, argv}
    end
  end

  defp wrap_for_os({:unix, :linux}, argv, cwd, opts) do
    case linux_bwrap_probe(opts) do
      {:ok, bwrap_path} ->
        bwrap_args(argv, cwd, Keyword.put_new(opts, :bwrap, bwrap_path))

      {:unavailable, :missing} ->
        warn_once("Helyx.Sandbox: bwrap not found; running bash unsandboxed", opts)
        {:ok, argv}

      {:unavailable, {:probe_failed, code, detail}} ->
        warn_once(
          "Helyx.Sandbox: bwrap unavailable (exit #{code}: #{detail}); running bash unsandboxed",
          opts
        )

        {:ok, argv}
    end
  end

  defp wrap_for_os(other, argv, _cwd, opts) do
    warn_once(
      "Helyx.Sandbox: unsupported OS #{inspect(other)}; running bash unsandboxed",
      opts
    )

    {:ok, argv}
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
    with {:ok, base} <-
           normalize_config(Application.get_env(:helyx_plugins, :bash_sandbox, :auto)),
         {:ok, override} <- normalize_opts(opts) do
      {:ok, Keyword.merge(base, override)}
    end
  end

  defp normalize_config(:off), do: {:ok, [enabled: false]}
  defp normalize_config(:auto), do: {:ok, [enabled: true]}

  defp normalize_config(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {:ok, opts}
    else
      {:error, "invalid :bash_sandbox config: expected :auto, :off, or a keyword list"}
    end
  end

  defp normalize_config(other),
    do: {:error, "invalid :bash_sandbox config: #{inspect(other)}"}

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
         :ok <- validate_boolean(opts, :network),
         :ok <- validate_optional_path(opts, :repo_root),
         :ok <- validate_optional_path(opts, :home),
         :ok <- validate_optional_path(opts, :tmpdir),
         :ok <- validate_optional_path(opts, :bwrap) do
      validate_path_list(opts, :extra_write)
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
      {_root_exp, root_real} = root_pair = resolve_pair(write_root)
      home = resolve_home(opts)

      {:ok,
       %{
         cwd: cwd_pair,
         root: root_pair,
         extra: Enum.map(Keyword.get(opts, :extra_write, []), &resolve_pair/1),
         git: git_worktree_pairs([root_real, cwd_real], home),
         tmpdir: resolve_tmpdir_pair(opts),
         home: home,
         network: Keyword.get(opts, :network, true),
         bwrap: non_empty(Keyword.get(opts, :bwrap)) || "bwrap"
       }}
    end
  end

  defp bwrap_write_targets(ctx) do
    {_cwd_exp, cwd_real} = ctx.cwd
    {_root_exp, root_real} = ctx.root

    primary =
      case {File.dir?(root_real), File.dir?(cwd_real)} do
        {true, true} ->
          if ancestor_or_equal?(root_real, cwd_real), do: [root_real], else: [root_real, cwd_real]

        {true, false} ->
          [root_real]

        {false, true} ->
          [cwd_real]

        {false, false} ->
          []
      end

    git_dirs = Enum.map(ctx.git, &elem(&1, 1))
    extra_dirs = Enum.map(ctx.extra, &elem(&1, 1))
    tmpdir_dirs = bwrap_tmpdir_targets(ctx.tmpdir)

    (primary ++ git_dirs ++ tmpdir_dirs ++ extra_dirs)
    |> Enum.filter(&(&1 != "/" and File.dir?(&1)))
    |> Enum.uniq()
  end

  defp bwrap_trusted_roots(ctx) do
    pairs =
      ([ctx.root, ctx.cwd | ctx.extra] ++ List.wrap(ctx.tmpdir))
      |> Enum.filter(fn {_exp, real} -> real != "/" and File.dir?(real) end)

    pairs
    |> flatten_pairs()
    |> Enum.uniq()
  end

  defp bwrap_tmpdir_targets(nil), do: []

  defp bwrap_tmpdir_targets({_exp, real}) do
    if real != "/" and File.dir?(real) and not covered_by_tmp?(real), do: [real], else: []
  end

  defp covered_by_tmp?(path) do
    File.dir?("/tmp") and ancestor_of_any?(["/tmp", realpath("/tmp")], [path])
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

  defp git_worktree_pairs(start_dirs, home) do
    start_dirs
    |> Enum.uniq()
    |> Enum.flat_map(&find_git_worktree_pairs(&1, home))
    |> Enum.uniq()
  end

  defp find_git_worktree_pairs(dir, home) do
    git_path = Path.join(dir, ".git")

    cond do
      regular_file?(git_path) ->
        parse_git_file(git_path, dir, home)

      File.dir?(git_path) ->
        []

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: [], else: find_git_worktree_pairs(parent, home)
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
    with {:ok, content} <- File.read(git_path),
         "gitdir:" <> rest <- first_trimmed_line(content),
         raw when raw != "" <- String.trim(rest),
         false <- String.contains?(raw, <<0>>),
         gitdir_exp = resolve_relative_to(raw, dir),
         gitdir_real = realpath(gitdir_exp),
         true <- File.dir?(gitdir_real),
         common_raw when is_binary(common_raw) <- read_commondir_raw(gitdir_real),
         common_exp = resolve_relative_to(common_raw, gitdir_exp),
         common_real = realpath(resolve_relative_to(common_raw, gitdir_real)),
         true <- valid_linked_worktree?(dir, gitdir_real, common_real),
         pairs = [{common_exp, common_real}, {gitdir_exp, gitdir_real}],
         true <- Enum.all?(pairs, &safe_git_pair?(&1, home)) do
      pairs
    else
      _ -> []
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
    case Keyword.fetch(opts, :repo_root) do
      {:ok, root} when is_binary(root) and root != "" ->
        root

      _ ->
        approval_repo_root() || cwd_exp
    end
  end

  defp approval_repo_root do
    with env when is_list(env) <- Application.get_env(:helyx_plugins, :approval_hook),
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
