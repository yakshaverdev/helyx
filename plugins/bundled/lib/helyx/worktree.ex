defmodule Helyx.Worktree do
  @moduledoc false

  @max_worktrees 32
  @max_listed 64
  @git_ms 30_000
  @setup_ms 600_000
  @output_bytes 4_096
  @list_bytes 262_144
  @status_bytes 1_048_576
  @max_base_bytes 256
  @name ~r/\A[a-z0-9][a-z0-9._\/-]{0,63}\z/

  @doc false
  def max_worktrees, do: @max_worktrees

  @doc false
  def git_ms, do: @git_ms

  @doc false
  def setup_ms, do: @setup_ms

  @doc false
  def setup_output_bytes, do: @output_bytes

  @doc """
  Creates the worktree at `<root>/<repo>-<hash>/<branch>`, on the new branch
  `helyx/<branch>` at `base` (`HEAD` when nil), and runs the setup script
  when the base commit has one: the `runOnWorktreeCreate` scripts of
  `.helyx/project.json` (`Helyx.ProjectConfig`), else
  `.helyx/worktree-setup`. The result holds the worktree `path`, its
  `branch`, the `setup` output (`nil` when no script ran), and `rel`, the
  folder of `folder` inside the worktree. The caller owns the worktree: a
  failure after the add keeps it. See `docs/features/worktree-sessions.md`.

  With `start_from_origin: true` and no `base`, the worktree starts at the
  remote default branch `origin/HEAD` names, after one fetch of that branch;
  a failed fetch keeps the local ref, and a repository with no `origin/HEAD`
  starts at `HEAD`. A `base` wins over it.

  With `hold: false`, the caller is not a tool call: each git process group
  is released when its command ends, as the hands would (ADR 0004). The
  options `:root`, `:setup_ms`, and `:add_ms` replace the worktree root and
  the deadlines of the setup and of the add, for tests only.
  """
  @spec create(Path.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, %{path: Path.t(), branch: String.t(), setup: String.t() | nil, rel: Path.t()}}
          | {:error, String.t()}
  def create(folder, branch, base, opts \\ []) do
    with {:ok, folder} <- expand_folder(folder),
         :ok <- check_name(branch),
         {:ok, repo} <- repository(folder, opts),
         :ok <- check_git_name(folder, branch, opts),
         :ok <- check_new_branch(repo.top, branch, opts),
         {:ok, base} <- origin(base, repo.top, opts),
         :ok <- check_base(base, repo.top, opts),
         {:ok, path} <- path(repo, branch, opts),
         :ok <- add(repo.top, path, branch, base, opts),
         {:ok, setup} <- setup(repo.top, path, branch, opts) do
      {:ok, %{path: path, branch: "helyx/" <> branch, setup: setup, rel: repo.rel}}
    end
  end

  @doc """
  The folder of a session in the worktree that `create/4` made: the
  subfolder of the source folder when the base commit has it, else the root.
  """
  @spec cwd(%{:path => Path.t(), :rel => Path.t(), optional(atom()) => term()}) :: Path.t()
  def cwd(%{path: path, rel: rel}) do
    nested = Path.expand(rel, path)
    if File.dir?(nested), do: nested, else: path
  end

  @typedoc "The state of one worktree: `ahead` and `behind` count against its upstream."
  @type status :: %{
          branch: String.t() | nil,
          head: String.t() | nil,
          dirty: non_neg_integer(),
          ahead: non_neg_integer() | nil,
          behind: non_neg_integer() | nil
        }

  @doc """
  The worktrees of the repository of `folder`, the main checkout first, each
  with its `path` and its `status/2`. A bare or prunable entry is left out.
  Takes the option `:hold` of `create/4`.
  """
  @spec list(Path.t(), keyword()) ::
          {:ok, [%{:path => Path.t(), optional(atom()) => term()}]} | {:error, String.t()}
  def list(folder, opts \\ []) do
    with {:ok, folder} <- expand_folder(folder),
         {:ok, repo} <- repository(folder, opts),
         {:ok, paths} <- worktrees(repo.top, opts),
         do: statuses(paths, opts)
  end

  @doc """
  The branch (nil when detached), the head commit (nil before the first
  commit), the count of changed and untracked files, and the commits ahead
  of and behind the upstream (nil with no upstream) of the worktree at
  `path`. Takes the option `:hold` of `create/4`.
  """
  @spec status(Path.t(), keyword()) :: {:ok, status()} | {:error, String.t()}
  def status(path, opts \\ []) do
    path = Path.expand(path)
    args = ["--no-optional-locks", "-C", path, "status", "--porcelain=v2", "--branch"]

    case git(args, path, git_ms(), Keyword.put(opts, :keep, {:head, @status_bytes})) do
      {:ok, out, 0} ->
        {:ok, out |> String.split("\n", trim: true) |> Enum.reduce(new_status(), &status_line/2)}

      {:ok, out, status} ->
        {:error, "git status failed with the exit status #{status}: " <> tail(out)}

      {:timeout, out} ->
        {:error, "git status did not finish in time: the group was released: " <> tail(out)}

      {:error, text} ->
        {:error, text}
    end
  end

  @doc """
  Removes the worktree that `create/4` made at `path`, then prunes the
  worktree records of its repository. The branch stays. A worktree with a
  changed or untracked file gives `{:error, :dirty_worktree}` unless
  `force: true`. Takes the `:hold` and test-only `:root` options of `create/4`.
  """
  @spec remove(Path.t(), keyword()) :: :ok | {:error, :dirty_worktree | String.t()}
  def remove(path, opts \\ []) do
    with {:ok, path} <- expand_folder(path),
         :ok <- check_owned(path, opts),
         {:ok, common} <- linked(path, opts),
         :ok <- check_clean(path, opts),
         :ok <- remove_worktree(common, path, opts) do
      prune(common, opts)
    end
  end

  defp expand_folder(folder) when is_binary(folder) do
    if String.trim(folder) == "" or String.contains?(folder, <<0>>),
      do: {:error, "working directory is required"},
      else: {:ok, Path.expand(folder)}
  end

  defp expand_folder(_folder), do: {:error, "working directory is required"}

  defp check_name(branch) do
    if Regex.match?(@name, branch) and not String.contains?(branch, ".."),
      do: :ok,
      else:
        {:error,
         "the branch must be 1 to 64 bytes of lowercase letters, digits, " <>
           "'.', '_', '/', and '-', with no '..'"}
  end

  defp repository(folder, opts) do
    case rev_parse(folder, ["--show-toplevel", "--git-common-dir", "--show-prefix"], opts) do
      {:ok, [top, _common, prefix]} ->
        {:ok, %{top: top, rel: rel(prefix)}}

      {:ok, _other} ->
        {:error, "the folder is not in a git repository"}

      {:exit, _out} ->
        {:error, "the folder is not in a git repository"}

      {:error, text} ->
        {:error, text}
    end
  end

  defp rel(""), do: "."
  defp rel(prefix), do: String.trim_trailing(prefix, "/")

  defp rev_parse(folder, args, opts) do
    case git(["-C", folder, "rev-parse" | args], folder, git_ms(), opts) do
      {:ok, out, 0} ->
        {:ok, lines(out)}

      {:ok, out, _status} ->
        {:exit, out}

      {:timeout, out} ->
        {:error, "git rev-parse did not finish in time: the group was released: " <> tail(out)}

      {:error, text} ->
        {:error, text}
    end
  end

  defp lines(out), do: out |> String.split("\n") |> Enum.drop(-1)

  defp check_git_name(folder, branch, opts) do
    case git(["check-ref-format", "--branch", branch], folder, git_ms(), opts) do
      {:ok, _out, 0} -> :ok
      {:ok, _out, _status} -> {:error, "helyx/#{branch} is not a valid git branch name"}
      {:timeout, _out} -> {:error, "git did not check the branch name in time"}
      {:error, text} -> {:error, text}
    end
  end

  defp check_new_branch(top, branch, opts) do
    case git(
           ["-C", top, "rev-parse", "--verify", "--quiet", "refs/heads/helyx/" <> branch],
           top,
           git_ms(),
           opts
         ) do
      {:ok, _out, 0} -> {:error, "the branch helyx/#{branch} exists already"}
      {:ok, _out, _status} -> :ok
      {:timeout, _out} -> {:error, "git did not read the branches in time"}
      {:error, text} -> {:error, text}
    end
  end

  # A failed fetch keeps the local ref of the remote default branch.
  defp origin(nil, top, opts) do
    if Keyword.get(opts, :start_from_origin, false) do
      args = ["-C", top, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]

      case git(args, top, git_ms(), opts) do
        {:ok, out, 0} -> fetched(top, String.trim(out), opts)
        {:ok, _out, _status} -> {:ok, nil}
        {:timeout, _out} -> {:error, "git did not read origin/HEAD in time"}
        {:error, text} -> {:error, text}
      end
    else
      {:ok, nil}
    end
  end

  defp origin(base, _top, _opts), do: {:ok, base}

  defp fetched(top, "origin/" <> branch = ref, opts) do
    env = [env: [{"GIT_TERMINAL_PROMPT", "0"}]]
    args = ["-C", top, "fetch", "--quiet", "--no-tags", "origin", branch]
    _ = git(args, top, git_ms(), opts ++ env)
    {:ok, ref}
  end

  defp fetched(_top, _ref, _opts), do: {:ok, nil}

  defp check_base(nil, _top, _opts), do: :ok

  defp check_base(base, top, opts) do
    cond do
      base == "" ->
        {:error, "the base must be a commit name"}

      byte_size(base) > @max_base_bytes ->
        {:error, "the base is over #{@max_base_bytes} bytes"}

      String.starts_with?(base, "-") ->
        {:error, "the base must not start with '-'"}

      String.contains?(base, <<0>>) ->
        {:error, "the base must have no NUL byte"}

      true ->
        resolve_base(base, top, opts)
    end
  end

  defp resolve_base(base, top, opts) do
    args = ["-C", top, "rev-parse", "--verify", "--quiet", base <> "^{commit}"]

    case git(args, top, git_ms(), opts) do
      {:ok, _out, 0} -> :ok
      {:ok, _out, _status} -> {:error, "the base #{base} does not resolve to a commit"}
      {:timeout, _out} -> {:error, "git did not resolve the base #{base} in time"}
      {:error, text} -> {:error, text}
    end
  end

  defp path(repo, branch, opts) do
    dir = Path.join(root(opts), repo_dir(repo.top))
    path = Path.join(dir, String.replace(branch, "/", "-"))

    cond do
      File.exists?(path) ->
        {:error, "the path #{path} exists already"}

      length(entries(dir)) >= max_worktrees() ->
        {:error,
         "this repository holds #{max_worktrees()} worktrees already; " <>
           "remove one with `git worktree remove`"}

      true ->
        case make_dirs(Path.dirname(path)) do
          :ok ->
            {:ok, path}

          {:error, reason} ->
            {:error, "the worktree folder was not made: #{:file.format_error(reason)}"}
        end
    end
  end

  defp make_dirs(path) do
    if File.dir?(path), do: :ok, else: mkdir(path)
  end

  defp mkdir(path) do
    with :ok <- make_dirs(Path.dirname(path)) do
      case File.mkdir(path) do
        :ok -> File.chmod(path, 0o700)
        {:error, :eexist} -> made(path)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp made(path) do
    if File.dir?(path), do: :ok, else: {:error, :eexist}
  end

  defp entries(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, :enoent} -> []
    end
  end

  defp root(opts) do
    core = Keyword.get(opts, :core) || Helyx.PluginConfig.current_core()

    Keyword.get(opts, :root) ||
      Helyx.PluginConfig.get(core, :worktree_root) ||
      Path.join(System.user_home!(), ".helyx/worktrees")
  end

  defp repo_dir(top) do
    hash = :sha256 |> :crypto.hash(top) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    Path.basename(top) <> "-" <> hash
  end

  defp add(top, path, branch, base, opts) do
    name = "helyx/" <> branch
    limit = Keyword.get(opts, :add_ms, git_ms())

    case git(["-C", top, "worktree", "add", "-b", name, path, base || "HEAD"], top, limit, opts) do
      {:ok, _out, 0} ->
        :ok

      {:ok, out, status} ->
        {:error, "git worktree add failed with the exit status #{status}: " <> tail(out)}

      {:timeout, out} ->
        {:error,
         "git worktree add did not finish in time: the group was released; " <>
           partial(top, path, branch, opts) <> ": " <> tail(out)}

      {:error, text} ->
        {:error, "git worktree add did not start: " <> text}
    end
  end

  # Double `--force` removes a worktree left locked by a timed-out `git worktree add`.
  defp partial(top, path, branch, opts) do
    name = "helyx/" <> branch
    _ = git(["-C", top, "worktree", "remove", "--force", "--force", path], top, git_ms(), opts)
    _ = File.rm_rf(path)
    _ = git(["-C", top, "worktree", "prune"], top, git_ms(), opts)
    _ = git(["-C", top, "branch", "-D", name], top, git_ms(), opts)

    if not File.exists?(path) and check_new_branch(top, branch, opts) == :ok,
      do: "its partial worktree was removed",
      else: "a part of the worktree #{path} or of the branch #{name} can remain"
  end

  # Run only the setup committed at the base commit (inside `path`), never untracked source files.
  # Project scripts with `runOnWorktreeCreate` replace `.helyx/worktree-setup`.
  defp setup(top, path, branch, opts) do
    case Helyx.ProjectConfig.load(path) do
      {:ok, config} ->
        case Enum.filter(config.scripts, & &1.run_on_worktree_create) do
          [] -> setup_script(top, path, branch, opts)
          scripts -> run_project_setup(top, path, branch, scripts, opts)
        end

      {:error, text} ->
        {:error,
         "the project config of the worktree #{path} on the branch helyx/#{branch}: " <> text}
    end
  end

  defp setup_script(top, path, branch, opts) do
    script = Path.join([path, ".helyx", "worktree-setup"])

    case File.stat(script) do
      {:ok, %File.Stat{type: :regular}} -> run_setup(top, path, branch, script, opts)
      _other -> {:ok, nil}
    end
  end

  defp run_project_setup(top, path, branch, scripts, opts) do
    limit = Keyword.get(opts, :setup_ms, setup_ms())
    env = [env: [{"HELYX_SOURCE_REPO", top}]]

    case run_scripts(scripts, path, limit, Keyword.take(opts, [:hold]) ++ env) do
      {:ok, out} -> {:ok, out}
      {:error, text} -> {:error, text <> " (the branch helyx/#{branch})"}
    end
  end

  @doc """
  Runs each project script in order with `bash -c` in `path`, all under one
  deadline `limit` in milliseconds, through `Helyx.Watchdog` as the setup
  script runs. Takes the options `:hold` and `:env`. The first failure
  stops the run and names the script and `path`. The result is the output
  tail of the scripts, `nil` when the list is empty.
  """
  @spec run_scripts([Helyx.ProjectConfig.Script.t()], Path.t(), non_neg_integer(), keyword()) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def run_scripts([], _path, _limit, _opts), do: {:ok, nil}

  def run_scripts(scripts, path, limit, opts) do
    bash = System.find_executable("bash") || "/bin/bash"
    deadline = System.monotonic_time(:millisecond) + limit
    opts = Keyword.take(opts, [:hold, :env])

    Enum.reduce_while(scripts, {:ok, ""}, fn script, {:ok, acc} ->
      left = max(deadline - System.monotonic_time(:millisecond), 0)
      name = "the project script #{script.id} in the worktree #{path}"

      case run([bash, "-c", script.command], path, left, opts) do
        {:ok, out, 0} ->
          {:cont, {:ok, tail(acc <> out)}}

        {:ok, out, status} ->
          {:halt, {:error, "#{name} failed with the exit status #{status}: #{tail(out)}"}}

        {:timeout, out} ->
          {:halt,
           {:error,
            "#{name} did not finish in #{div(limit, 1000)} s: the group was released: #{tail(out)}"}}

        {:error, text} ->
          {:halt, {:error, "#{name} did not start: " <> text}}
      end
    end)
  end

  defp run_setup(top, path, branch, script, opts) do
    limit = Keyword.get(opts, :setup_ms, setup_ms())
    bash = System.find_executable("bash") || "/bin/bash"

    env = [env: [{"HELYX_SOURCE_REPO", top}]]

    case run([bash, script], path, limit, Keyword.take(opts, [:hold]) ++ env) do
      {:ok, out, 0} ->
        {:ok, tail(out)}

      {:ok, out, status} ->
        {:error,
         "the setup script of the worktree #{path} on the branch helyx/#{branch} " <>
           "failed with the exit status #{status}: #{tail(out)}"}

      {:timeout, out} ->
        {:error,
         "the setup script of the worktree #{path} on the branch helyx/#{branch} " <>
           "did not finish in #{div(limit, 1000)} s: the group was released: #{tail(out)}"}

      {:error, text} ->
        {:error,
         "the setup script of the worktree #{path} on the branch helyx/#{branch} " <>
           "did not start: " <> text}
    end
  end

  defp worktrees(top, opts) do
    args = ["-C", top, "worktree", "list", "--porcelain"]

    case git(args, top, git_ms(), Keyword.put(opts, :keep, {:head, @list_bytes})) do
      {:ok, out, 0} when byte_size(out) < @list_bytes ->
        listed(out)

      {:ok, _out, 0} ->
        {:error, "the worktree list is over #{@list_bytes} bytes"}

      {:ok, out, status} ->
        {:error, "git worktree list failed with the exit status #{status}: " <> tail(out)}

      {:timeout, out} ->
        {:error,
         "git worktree list did not finish in time: the group was released: " <> tail(out)}

      {:error, text} ->
        {:error, text}
    end
  end

  defp statuses(paths, opts) do
    paths
    |> Enum.reduce_while([], fn path, acc ->
      case status(path, opts) do
        {:ok, status} -> {:cont, [Map.put(status, :path, path) | acc]}
        {:error, _text} = error -> {:halt, error}
      end
    end)
    |> case do
      {:error, _text} = error -> error
      items -> {:ok, Enum.reverse(items)}
    end
  end

  defp listed(out) do
    paths =
      for block <- String.split(out, "\n\n", trim: true),
          lines = String.split(block, "\n", trim: true),
          "bare" not in lines and not Enum.any?(lines, &String.starts_with?(&1, "prunable")),
          "worktree " <> path <- lines,
          do: path

    if length(paths) > @max_listed,
      do: {:error, "the repository has over #{@max_listed} worktrees"},
      else: {:ok, paths}
  end

  defp new_status, do: %{branch: nil, head: nil, dirty: 0, ahead: nil, behind: nil}

  defp status_line("# branch.oid (initial)", status), do: status
  defp status_line("# branch.oid " <> oid, status), do: %{status | head: oid}
  defp status_line("# branch.head (detached)", status), do: status
  defp status_line("# branch.head " <> name, status), do: %{status | branch: name}

  defp status_line("# branch.ab " <> counts, status) do
    case Regex.run(~r/\A\+(\d+) -(\d+)\z/, counts) do
      [_all, ahead, behind] ->
        %{status | ahead: String.to_integer(ahead), behind: String.to_integer(behind)}

      nil ->
        status
    end
  end

  defp status_line("#" <> _header, status), do: status
  defp status_line(_entry, status), do: %{status | dirty: status.dirty + 1}

  defp check_owned(path, opts) do
    base = root(opts)

    if String.starts_with?(path, Path.expand(base) <> "/"),
      do: :ok,
      else: {:error, "the path is not a worktree that Helyx made under #{base}"}
  end

  # A linked worktree has its own git dir apart from the common one; the main checkout has not.
  defp linked(path, opts) do
    args = ["--path-format=absolute", "--show-toplevel", "--git-common-dir", "--git-dir"]

    case rev_parse(path, args, opts) do
      {:ok, [^path, common, git_dir]} when common != git_dir -> {:ok, common}
      {:ok, _other} -> {:error, "the path is not the root of a linked worktree"}
      {:exit, _out} -> {:error, "the path is not a git worktree"}
      {:error, text} -> {:error, text}
    end
  end

  defp check_clean(path, opts) do
    if Keyword.get(opts, :force, false) do
      :ok
    else
      case status(path, opts) do
        {:ok, %{dirty: 0}} -> :ok
        {:ok, _dirty} -> {:error, :dirty_worktree}
        {:error, text} -> {:error, text}
      end
    end
  end

  defp remove_worktree(common, path, opts) do
    force = if Keyword.get(opts, :force, false), do: ["--force"], else: []

    case git(
           ["--git-dir", common, "worktree", "remove" | force] ++ [path],
           common,
           git_ms(),
           opts
         ) do
      {:ok, _out, 0} ->
        :ok

      {:ok, out, status} ->
        {:error, "git worktree remove failed with the exit status #{status}: " <> tail(out)}

      {:timeout, out} ->
        {:error,
         "git worktree remove did not finish in time: the group was released: " <> tail(out)}

      {:error, text} ->
        {:error, text}
    end
  end

  defp prune(common, opts) do
    case git(["--git-dir", common, "worktree", "prune"], common, git_ms(), opts) do
      {:ok, _out, 0} ->
        :ok

      {:ok, out, status} ->
        {:error, "git worktree prune failed with the exit status #{status}: " <> tail(out)}

      {:timeout, _out} ->
        {:error, "git worktree prune did not finish in time"}

      {:error, text} ->
        {:error, text}
    end
  end

  @doc false
  # The bounded git runner, shared with `Helyx.Git`: the output is kept by
  # `:keep` (`{:head, bytes}` or `{:tail, bytes}`), and `hold: false`
  # releases each group at its end (ADR 0004).
  @spec git([String.t()], Path.t(), pos_integer(), keyword()) ::
          {:ok, binary(), non_neg_integer()} | {:timeout, binary()} | {:error, String.t()}
  def git(args, cwd, limit, opts) do
    case System.find_executable("git") do
      nil -> {:error, "git is not on PATH: a worktree needs git"}
      exe -> run([exe | args], cwd, limit, Keyword.take(opts, [:hold, :env, :keep]))
    end
  end

  # With `hold: false` no hands hold the handles, so the command releases its own groups at its end.
  defp run(argv, cwd, limit, opts) do
    deadline = System.monotonic_time(:millisecond) + limit
    {keep, opts} = Keyword.pop(opts, :keep, {:tail, 2 * @output_bytes})
    hold = Keyword.get(opts, :hold, true)

    case Helyx.Watchdog.start(argv, cwd, nil, [deadline: deadline] ++ opts) do
      {:error, reason} ->
        {:error, reason}

      {:started, port, pre, handles} ->
        result =
          case read(port, pre, deadline, keep) do
            {:exit, out, status} -> {:ok, out, status}
            {:timeout, out} -> {:timeout, stop(port, handles, out, keep)}
          end

        if not hold, do: release(handles)
        result
    end
  end

  defp release(handles) do
    deadline = System.monotonic_time(:millisecond) + Helyx.Watchdog.Group.max_cancel_ms()
    _held = Helyx.Watchdog.Group.release(handles, :deliver, deadline)
    :ok
  end

  # Check the deadline before receiving so queued port messages cannot starve the timeout.
  defp read(port, out, deadline, keep) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left <= 0 ->
        {:timeout, out}

      left ->
        receive do
          {^port, {:data, data}} -> read(port, keep(out, data, keep), deadline, keep)
          {^port, {:exit_status, status}} -> {:exit, out, status}
        after
          left -> {:timeout, out}
        end
    end
  end

  defp stop(port, handles, out, keep) do
    deadline = System.monotonic_time(:millisecond) + Helyx.Watchdog.Group.max_cancel_ms()
    release = Task.async(fn -> Helyx.Watchdog.Group.release(handles, :cancel, deadline) end)

    out =
      case read(port, out, deadline, keep) do
        {:exit, out, _status} ->
          out

        {:timeout, out} ->
          Helyx.Watchdog.close(port)
          out
      end

    left = max(deadline - System.monotonic_time(:millisecond), 0)
    _held = Task.yield(release, left) || Task.shutdown(release, :brutal_kill)
    out
  end

  defp keep(out, data, {:tail, cap}) when byte_size(out) + byte_size(data) <= cap,
    do: out <> data

  defp keep(out, data, {:tail, cap}) do
    all = out <> data
    binary_part(all, byte_size(all) - cap, cap)
  end

  defp keep(out, _data, {:head, cap}) when byte_size(out) >= cap, do: out

  defp keep(out, data, {:head, cap}),
    do: binary_part(out <> data, 0, min(byte_size(out) + byte_size(data), cap))

  defp tail(out), do: Helyx.Text.cap(out, setup_output_bytes(), :tail)
end
