defmodule Helyx.Sandbox do
  @moduledoc """
  Wraps shell command `argv` with the host OS's native sandbox:

  - **macOS (`{:unix, :darwin}`):** `/usr/bin/sandbox-exec` (Seatbelt) restricting
    filesystem writes to `write_root`, `cwd`, standard temporary/device paths,
    and configured `:extra_write` paths, while denying reads of sensitive home
    credential paths unless they are ancestors of `write_root` or `cwd`.
  - **Linux (`{:unix, :linux}`):** `bwrap` (bubblewrap) mounting `/` read-only,
    fresh `/dev`, `/proc`, and `/tmp`, bind-mounting `write_root`, `cwd` (when
    outside `write_root`), and existing `:extra_write` directories after
    `--tmpfs /tmp`, and masking existing sensitive home credential directories
    and files unless they are ancestors of `write_root` or `cwd`.

  Configured via `Application.get_env(:helyx_plugins, :bash_sandbox, :auto)`:

  - `:auto` (default) — sandbox when available on the host OS, otherwise log one
    warning per VM and run unsandboxed.
  - `:off` or `[enabled: false]` — disable sandboxing and return `argv` unchanged.
  - keyword list — `:enabled` (boolean, default `true`), `:repo_root` (path),
    `:extra_write` (list of paths), `:network` (boolean, default `true`).
  """

  require Logger

  @sandbox_exec "/usr/bin/sandbox-exec"
  @probe_key {__MODULE__, :bwrap_probe}
  @warn_key {__MODULE__, :warned}
  @max_links 40

  @sensitive_dirs [".ssh", ".gnupg", ".aws", ".kube", ".config/gh"]
  @sensitive_files [".netrc", ".npmrc"]

  @darwin_write_subpaths ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
  @darwin_write_literals ["/dev/null", "/dev/tty"]

  @doc """
  Returns `true` if a working native OS sandbox is available on this host.

  On Linux, probes `bwrap --ro-bind / / -- true` once per VM and caches the
  result in `:persistent_term`.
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

  Returns `argv` unchanged when sandboxing is disabled via `:bash_sandbox`
  config or `opts`, when `cwd` is empty, or when no working sandbox is
  available on the host (logging a warning once per VM).
  """
  @spec wrap([String.t()], Path.t(), keyword() | :auto | :off) :: [String.t()]
  def wrap(argv, cwd, opts \\ [])

  def wrap(argv, _cwd, :off) when is_list(argv), do: argv
  def wrap(argv, "", _opts) when is_list(argv), do: argv

  def wrap(argv, cwd, opts) when is_list(argv) and is_binary(cwd) do
    merged = merge_config(opts)

    if Keyword.get(merged, :enabled, true) == false do
      argv
    else
      wrap_os(argv, cwd, merged)
    end
  end

  @doc """
  Builds a macOS Seatbelt (SBPL) profile string for commands running in `cwd`.
  """
  @spec seatbelt_profile(Path.t(), keyword()) :: String.t()
  def seatbelt_profile(cwd, opts \\ []) when is_binary(cwd) and is_list(opts) do
    {cwd_exp, cwd_real} = resolve_pair(cwd)
    {root_exp, root_real} = resolve_pair(resolve_write_root(cwd_exp, opts))
    extra = Enum.flat_map(Keyword.get(opts, :extra_write, []), &path_pair_list/1)

    write_predicates =
      ([
         {:subpath, root_exp},
         {:subpath, root_real},
         {:subpath, cwd_exp},
         {:subpath, cwd_real}
       ] ++
         Enum.map(@darwin_write_subpaths, &{:subpath, &1}) ++
         Enum.map(@darwin_write_literals, &{:literal, &1}) ++
         [{:subpath, "/dev/fd"}] ++
         Enum.map(extra, &{:subpath, &1}))
      |> Enum.uniq()
      |> Enum.map(&sbpl_predicate/1)

    roots = Enum.uniq([root_exp, root_real, cwd_exp, cwd_real])
    deny_predicates = darwin_sensitive_predicates(resolve_home(opts), roots)

    sections =
      [
        "(version 1)",
        "(allow default)",
        "(deny file-write*)",
        sbpl_block("allow file-write*", write_predicates)
      ] ++
        if(deny_predicates == [],
          do: [],
          else: [sbpl_block("deny file-read-data", deny_predicates)]
        ) ++
        if Keyword.get(opts, :network, true) == false, do: ["(deny network*)"], else: []

    Enum.join(sections, "\n")
  end

  @doc """
  Builds a Linux `bwrap` command `argv` wrapping `argv` for commands running in `cwd`.
  """
  @spec bwrap_args([String.t()], Path.t(), keyword()) :: [String.t()]
  def bwrap_args(argv, cwd, opts \\ []) when is_list(argv) and is_binary(cwd) and is_list(opts) do
    {cwd_exp, cwd_real} = resolve_pair(cwd)
    {root_exp, root_real} = resolve_pair(resolve_write_root(cwd_exp, opts))
    bwrap = Keyword.get(opts, :bwrap, "bwrap")

    base = [
      bwrap,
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

    write_binds = bwrap_write_binds(root_real, cwd_real, Keyword.get(opts, :extra_write, []))
    roots = Enum.uniq([root_exp, root_real, cwd_exp, cwd_real])
    sensitive_masks = bwrap_sensitive_masks(resolve_home(opts), roots)
    network = if Keyword.get(opts, :network, true) == false, do: ["--unshare-net"], else: []

    base ++ write_binds ++ sensitive_masks ++ network ++ ["--chdir", cwd_real, "--" | argv]
  end

  @doc false
  def reset_cache do
    :persistent_term.erase(@probe_key)
    :persistent_term.erase(@warn_key)
    :ok
  end

  defp wrap_os(argv, cwd, opts) do
    os = Keyword.get(opts, :os, :os.type())
    wrap_for_os(os, argv, cwd, opts)
  end

  defp wrap_for_os({:unix, :darwin}, argv, cwd, opts) do
    if sandbox_exec_exists?(opts) do
      [@sandbox_exec, "-p", seatbelt_profile(cwd, opts), "--" | argv]
    else
      warn_once("Helyx.Sandbox: #{@sandbox_exec} not found; running bash unsandboxed", opts)
      argv
    end
  end

  defp wrap_for_os({:unix, :linux}, argv, cwd, opts) do
    case linux_bwrap_probe(opts) do
      {:ok, bwrap_path} ->
        bwrap_args(argv, cwd, Keyword.put_new(opts, :bwrap, bwrap_path))

      {:unavailable, :missing} ->
        warn_once("Helyx.Sandbox: bwrap not found; running bash unsandboxed", opts)
        argv

      {:unavailable, {:probe_failed, code, detail}} ->
        warn_once(
          "Helyx.Sandbox: bwrap unavailable (exit #{code}: #{detail}); running bash unsandboxed",
          opts
        )

        argv
    end
  end

  defp wrap_for_os(other, argv, _cwd, opts) do
    warn_once(
      "Helyx.Sandbox: unsupported OS #{inspect(other)}; running bash unsandboxed",
      opts
    )

    argv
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
        try do
          case System.cmd(path, ["--ro-bind", "/", "/", "--", "true"], stderr_to_stdout: true) do
            {_, 0} -> {:ok, path}
            {out, code} -> {:unavailable, {:probe_failed, code, String.trim(out)}}
          end
        rescue
          error in ErlangError ->
            {:unavailable, {:probe_failed, -1, Exception.message(error)}}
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

  defp merge_config(:auto), do: [enabled: true]

  defp merge_config(opts) when is_list(opts) do
    base = normalize_config(Application.get_env(:helyx_plugins, :bash_sandbox, :auto))
    Keyword.merge(base, opts)
  end

  defp normalize_config(:off), do: [enabled: false]
  defp normalize_config(:auto), do: [enabled: true]

  defp normalize_config(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: opts, else: [enabled: true]
  end

  defp normalize_config(_other), do: [enabled: true]

  defp bwrap_write_binds(root_real, cwd_real, extra_write) do
    primary =
      [root_real]
      |> then(fn paths ->
        if ancestor_or_equal?(root_real, cwd_real), do: paths, else: paths ++ [cwd_real]
      end)
      |> Enum.reject(&(&1 == "/"))

    extras =
      extra_write
      |> Enum.map(fn path ->
        {_exp, real} = resolve_pair(path)
        real
      end)
      |> Enum.filter(&(&1 != "/" and File.dir?(&1)))

    (primary ++ extras)
    |> Enum.uniq()
    |> Enum.flat_map(&["--bind", &1, &1])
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

  defp sbpl_block(head, predicates) do
    body = Enum.map_join(predicates, "\n", &("  " <> &1))
    "(#{head}\n#{body})"
  end

  defp sbpl_predicate({kind, path}), do: "(#{kind} #{escape_sbpl(path)})"

  defp escape_sbpl(path) when is_binary(path) do
    check_no_nul!(path)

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
      :error -> non_empty_env("HOME")
    end
  end

  defp non_empty_env(name) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp path_pair_list(path) do
    {exp, real} = resolve_pair(path)
    Enum.uniq([exp, real])
  end

  defp resolve_pair(path) when is_binary(path) do
    check_no_nul!(path)
    exp = Path.expand(path)
    {exp, realpath(exp)}
  end

  defp check_no_nul!(path) do
    if String.contains?(path, <<0>>) do
      raise ArgumentError, "sandbox path cannot contain NUL bytes"
    end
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
