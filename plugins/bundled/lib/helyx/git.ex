defmodule Helyx.Git do
  @moduledoc false
  # The git of the diff drawer: the ops `git.diff`, `git.commit`, and
  # `git.push` (`docs/features/wire-protocol.md`). Each command runs through
  # `Helyx.Watchdog.run/4`; with `hold: false` it releases its process group
  # at its end (ADR 0004).

  @git_ms 15_000
  # A commit runs its hooks, and a push its network: both get longer.
  @long_ms 60_000
  @diff_bytes 524_288
  @list_bytes 262_144
  @output_bytes 4_096
  @max_files 1_000
  @max_paths 1_000
  @max_base_bytes 256

  @doc false
  def diff_bytes, do: @diff_bytes

  @doc false
  def max_files, do: @max_files

  @typedoc "A changed file; `added` and `removed` are nil for a binary or untracked file."
  @type file :: %{
          path: String.t(),
          status: String.t(),
          added: non_neg_integer() | nil,
          removed: non_neg_integer() | nil
        }

  @doc """
  The unified diff of the repository of `cwd`, at most `diff_bytes/0`, and
  its changed files, at most `max_files/0`. `truncated` is true when either
  was cut.

  The option `:scope` is `"uncommitted"` (the default: the work tree and the
  index against `HEAD`, and the untracked files in the list) or `"branch"`
  (the commits of `HEAD` since its merge base with `:base`; with no base,
  `origin/HEAD`, else the upstream, else `HEAD`). Takes `:hold`.
  """
  @spec diff(Path.t(), keyword()) ::
          {:ok, %{diff: String.t(), truncated: boolean(), files: [file()]}}
          | {:error, String.t()}
  def diff(cwd, opts \\ []) do
    scope = Keyword.get(opts, :scope, "uncommitted")

    with {:ok, cwd} <- expand_cwd(cwd),
         {:ok, range} <- range(cwd, scope, Keyword.get(opts, :base), opts),
         {:ok, patch} <-
           run(cwd, ["diff", "--no-color", "--no-ext-diff", "--no-renames", range, "--"], opts,
             keep: {:head, @diff_bytes + 1}
           ),
         {:ok, stat} <-
           run(cwd, ["diff", "--no-renames", "--raw", "--numstat", "-z", range, "--"], opts,
             keep: {:head, @list_bytes}
           ),
         {:ok, untracked} <- untracked(cwd, scope, opts) do
      {files, cut} = files(stat, untracked)

      {:ok,
       %{
         diff: Helyx.Text.cap(patch, @diff_bytes, :head),
         truncated: byte_size(patch) > @diff_bytes or cut,
         files: files
       }}
    end
  end

  @doc """
  Stages every change, or only `:paths`, and commits it with `message`.
  Answers the sha of the new commit. Takes `:hold`.
  """
  @spec commit(Path.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def commit(cwd, message, opts \\ []) do
    with {:ok, cwd} <- expand_cwd(cwd),
         :ok <- check_message(message),
         {:ok, paths} <- check_paths(Keyword.get(opts, :paths)),
         paths = Enum.map(paths, &(":(top,literal)" <> &1)),
         {:ok, _out} <- run(cwd, ["add", "-A", "--" | paths], opts),
         {:ok, _out} <-
           run(cwd, ["commit", "--quiet", "-m", message, "--" | paths], opts, limit: @long_ms),
         {:ok, sha} <- run(cwd, ["rev-parse", "HEAD"], opts) do
      {:ok, String.trim(sha)}
    end
  end

  @doc """
  Pushes the current branch to its upstream, or to `origin` with
  `--set-upstream` when it has none. Answers the end of the git output.
  Takes `:hold`.
  """
  @spec push(Path.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def push(cwd, opts \\ []) do
    with {:ok, cwd} <- expand_cwd(cwd) do
      args =
        if verified?(cwd, "@{upstream}", opts),
          do: ["push"],
          else: ["push", "--set-upstream", "origin", "HEAD"]

      with {:ok, out} <- run(cwd, args, opts, limit: @long_ms) do
        {:ok, tail(out)}
      end
    end
  end

  defp expand_cwd(cwd) when is_binary(cwd) do
    if String.trim(cwd) == "" or String.contains?(cwd, <<0>>),
      do: {:error, "working directory is required"},
      else: {:ok, Path.expand(cwd)}
  end

  defp expand_cwd(_cwd), do: {:error, "working directory is required"}

  defp range(_cwd, "uncommitted", nil, _opts), do: {:ok, "HEAD"}
  defp range(_cwd, "uncommitted", _base, _opts), do: {:error, "a base needs the scope branch"}

  defp range(cwd, "branch", nil, opts) do
    base = Enum.find(["origin/HEAD", "@{upstream}"], "HEAD", &verified?(cwd, &1, opts))
    {:ok, base <> "...HEAD"}
  end

  defp range(_cwd, "branch", base, _opts) do
    cond do
      base == "" -> {:error, "the base must be a commit name"}
      byte_size(base) > @max_base_bytes -> {:error, "the base is over #{@max_base_bytes} bytes"}
      String.starts_with?(base, "-") -> {:error, "the base must not start with '-'"}
      String.contains?(base, <<0>>) -> {:error, "the base must have no NUL byte"}
      true -> {:ok, base <> "...HEAD"}
    end
  end

  defp verified?(cwd, ref, opts) do
    args = ["-C", cwd, "rev-parse", "--verify", "--quiet", ref]
    match?({:ok, _out, 0}, git(args, cwd, @git_ms, Keyword.take(opts, [:hold])))
  end

  defp untracked(cwd, "uncommitted", opts),
    do:
      run(cwd, ["ls-files", "--others", "--exclude-standard", "--full-name", "-z"], opts,
        keep: {:head, @list_bytes}
      )

  defp untracked(_cwd, _scope, _opts), do: {:ok, ""}

  # `--raw --numstat -z` gives `:<modes> <shas> <status>\0<path>\0` per file,
  # then `<added>\t<removed>\t<path>\0`; a binary file counts `-`.
  defp files(stat, untracked) do
    {raw, counts} = parse(tokens(stat), [], %{})

    files =
      Enum.map(raw, fn {status, path} ->
        {added, removed} = Map.get(counts, path, {nil, nil})
        %{path: clean(path), status: status, added: added, removed: removed}
      end) ++
        Enum.map(
          tokens(untracked),
          &%{path: clean(&1), status: "untracked", added: nil, removed: nil}
        )

    cut = byte_size(stat) >= @list_bytes or byte_size(untracked) >= @list_bytes
    {Enum.take(files, @max_files), cut or length(files) > @max_files}
  end

  # Ignore a partial last path at the byte limit. Only NUL ends a token.
  defp tokens(out), do: out |> String.split(<<0>>) |> Enum.drop(-1)

  defp parse([":" <> raw, path | rest], files, counts),
    do: parse(rest, [{status(raw), path} | files], counts)

  defp parse([numstat | rest], files, counts) do
    case String.split(numstat, "\t", parts: 3) do
      [added, removed, path] ->
        parse(rest, files, Map.put(counts, path, {count(added), count(removed)}))

      _other ->
        parse(rest, files, counts)
    end
  end

  defp parse([], files, counts), do: {Enum.reverse(files), counts}

  defp status(raw) do
    case raw |> String.split(" ") |> List.last() do
      "A" <> _ -> "added"
      "D" <> _ -> "deleted"
      _other -> "modified"
    end
  end

  defp count("-"), do: nil

  defp count(text) do
    case Integer.parse(text) do
      {n, ""} -> n
      _other -> nil
    end
  end

  defp clean(path), do: String.replace_invalid(path)

  defp check_message(message) do
    cond do
      String.trim(message) == "" -> {:error, "the commit message is empty"}
      String.contains?(message, <<0>>) -> {:error, "the commit message has a NUL byte"}
      true -> :ok
    end
  end

  defp check_paths(nil), do: {:ok, []}
  defp check_paths([]), do: {:error, "the paths are empty: leave them out to commit every change"}

  defp check_paths(paths) when length(paths) > @max_paths,
    do: {:error, "over #{@max_paths} paths"}

  defp check_paths(paths) do
    if Enum.all?(paths, &(&1 != "" and not String.contains?(&1, <<0>>))),
      do: {:ok, paths},
      else: {:error, "a path is empty or has a NUL byte"}
  end

  @doc false
  # The bounded git runner shared with `Helyx.Worktree` and product git modules:
  # the output is kept by `:keep` (`{:head, bytes}` or `{:tail, bytes}`), and
  # `hold: false` releases each group at its end (ADR 0004).
  @spec git([String.t()], Path.t(), pos_integer(), keyword()) ::
          {:ok, binary(), non_neg_integer()} | {:timeout, binary()} | {:error, String.t()}
  def git(args, cwd, limit, opts) do
    case System.find_executable("git") do
      nil ->
        {:error, "git is not on PATH: a worktree needs git"}

      exe ->
        Helyx.Watchdog.run(
          [exe | args],
          cwd,
          limit,
          Keyword.take(opts, [:hold, :env, :keep])
        )
    end
  end

  defp run(cwd, [command | _] = args, opts, run_opts \\ []) do
    limit = Keyword.get(run_opts, :limit, @git_ms)
    env = [env: [{"GIT_TERMINAL_PROMPT", "0"}]]
    git_opts = Keyword.take(opts, [:hold]) ++ Keyword.take(run_opts, [:keep]) ++ env

    case git(["-C", cwd | args], cwd, limit, git_opts) do
      {:ok, out, 0} ->
        {:ok, out}

      {:ok, out, status} ->
        {:error, "git #{command} failed with the exit status #{status}: " <> tail(out)}

      {:timeout, out} ->
        {:error, "git #{command} did not finish in time: the group was released: " <> tail(out)}

      {:error, text} ->
        {:error, text}
    end
  end

  defp tail(out), do: Helyx.Text.cap(out, @output_bytes, :tail)
end
