defmodule Helyx.Checkpoint do
  @moduledoc """
  Turn checkpoints: snapshots of a work tree kept as hidden git refs
  `refs/helyx/checkpoints/<session_id>/<turn_id>`, so branches and `git log`
  stay clean. A snapshot holds the tracked files and the untracked files that
  `.gitignore` does not exclude. It is built in a temporary index, so the
  index of the user and `HEAD` never change.

  Each git command runs on the bounded runner of `Helyx.Worktree`; every
  function takes `:hold` (with `hold: false` each process group is released
  at its end, ADR 0004).
  """

  alias Helyx.Worktree

  @prefix "refs/helyx/checkpoints/"
  @git_ms 30_000
  @diff_bytes 524_288
  @list_bytes 262_144
  @output_bytes 4_096
  # A session or turn id is base64url (`Helyx.Session.Id`), so it can start
  # with '-'; it only ever goes to git inside a ref, never as an argument.
  @id ~r/\A[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}\z/
  @identity [
    {"GIT_AUTHOR_NAME", "Helyx"},
    {"GIT_AUTHOR_EMAIL", "helyx@localhost"},
    {"GIT_COMMITTER_NAME", "Helyx"},
    {"GIT_COMMITTER_EMAIL", "helyx@localhost"}
  ]

  @typedoc "One checkpoint of a session."
  @type checkpoint :: %{
          turn_id: String.t(),
          ref: String.t(),
          sha: String.t(),
          created_at: DateTime.t()
        }

  @doc false
  def diff_bytes, do: @diff_bytes

  @doc """
  Snapshots the work tree of the repository of `cwd` as the checkpoint of
  `turn_id` in `session_id`, replacing an earlier one of the same turn.
  The snapshot commit has `HEAD` as its parent when `HEAD` exists.
  """
  @spec capture(Path.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{ref: String.t(), sha: String.t()}} | {:error, String.t()}
  def capture(cwd, session_id, turn_id, opts \\ []) do
    with :ok <- check_id(session_id),
         :ok <- check_id(turn_id),
         ref = ref(session_id, turn_id),
         {:ok, repo} <- repository(cwd, opts),
         {:ok, tree} <- snapshot(repo, opts),
         {:ok, sha} <- commit(repo.top, tree, opts),
         {:ok, _out} <- run(repo.top, ["update-ref", ref, sha], opts) do
      {:ok, %{ref: ref, sha: sha}}
    end
  end

  @doc "The checkpoints of `session_id`, the newest first."
  @spec list(Path.t(), String.t(), keyword()) :: {:ok, [checkpoint()]} | {:error, String.t()}
  def list(cwd, session_id, opts \\ []) do
    with :ok <- check_id(session_id),
         {:ok, repo} <- repository(cwd, opts),
         {:ok, checkpoints, _truncated?} <- refs(repo.top, session_id, opts) do
      {:ok, checkpoints}
    end
  end

  @doc """
  The unified diff from the checkpoint `ref_a` to the checkpoint `ref_b`,
  or to the current work tree when `ref_b` is nil, at most `diff_bytes/0`.
  `truncated` is true when the diff was cut.
  """
  @spec diff(Path.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, %{diff: String.t(), truncated: boolean()}} | {:error, String.t()}
  def diff(cwd, ref_a, ref_b, opts \\ []) do
    with :ok <- check_ref(ref_a),
         :ok <- if(ref_b, do: check_ref(ref_b), else: :ok),
         {:ok, repo} <- repository(cwd, opts),
         {:ok, _sha} <- resolve(repo.top, ref_a, opts),
         {:ok, to} <- target(repo, ref_b, opts),
         {:ok, patch} <-
           run(
             repo.top,
             ["diff", "--no-color", "--no-ext-diff", "--no-renames", ref_a, to, "--"],
             opts,
             keep: {:head, @diff_bytes + 1}
           ) do
      {:ok,
       %{
         diff: Helyx.Text.cap(patch, @diff_bytes, :head),
         truncated: byte_size(patch) > @diff_bytes
       }}
    end
  end

  @doc """
  Restores the work tree to the checkpoint of `turn_id` in `session_id`:
  each file of the snapshot gets its content back, and each untracked or
  tracked file that is not ignored and not in the snapshot is deleted. The
  index and `HEAD` do not change.
  """
  @spec restore(Path.t(), String.t(), String.t(), keyword()) :: :ok | {:error, String.t()}
  def restore(cwd, session_id, turn_id, opts \\ []) do
    with :ok <- check_id(session_id),
         :ok <- check_id(turn_id),
         ref = ref(session_id, turn_id),
         {:ok, repo} <- repository(cwd, opts),
         {:ok, sha} <- resolve(repo.top, ref, opts),
         {:ok, current} <- snapshot(repo, opts),
         {:ok, extra} <-
           run(
             repo.top,
             ["diff-tree", "-r", "-z", "--name-only", "--no-renames", "--diff-filter=A"] ++
               [sha, current],
             opts,
             keep: {:head, @list_bytes + 1}
           ),
         :ok <- delete(repo.top, extra) do
      with_index(repo, opts, &checkout_snapshot(repo.top, sha, &1))
    end
  end

  defp checkout_snapshot(top, sha, env) do
    with {:ok, _out} <- run(top, ["read-tree", sha], env),
         {:ok, _out} <- run(top, ["checkout-index", "--all", "--force"], env),
         do: :ok
  end

  @doc """
  Deletes checkpoint refs of `session_id`.

  Pass `:keep` to retain the newest `n` checkpoints and delete only older ones
  (default `0`, deleting all refs; `nil` or `:infinity` deletes nothing).
  """
  @spec prune(Path.t(), String.t(), keyword()) :: :ok | {:error, String.t()}
  def prune(cwd, session_id, opts \\ []) do
    with {:ok, keep} <- check_keep(Keyword.get(opts, :keep, 0)),
         :ok <- check_id(session_id),
         {:ok, repo} <- repository(cwd, opts) do
      prune_refs(repo.top, session_id, keep, opts)
    end
  end

  defp check_keep(keep) when keep in [nil, :infinity], do: {:ok, :none}
  defp check_keep(keep) when is_integer(keep) and keep >= 0, do: {:ok, keep}
  defp check_keep(other), do: {:error, "invalid :keep option: #{inspect(other)}"}

  defp prune_refs(_top, _session_id, :none, _opts), do: :ok

  defp prune_refs(top, session_id, keep, opts) do
    case refs(top, session_id, opts) do
      {:ok, _checkpoints, true} ->
        {:error, "too many checkpoints to prune safely"}

      {:ok, checkpoints, false} ->
        checkpoints
        |> Enum.drop(keep)
        |> Enum.reduce_while(:ok, &delete_ref(top, &1, &2, opts))

      {:error, _} = error ->
        error
    end
  end

  defp delete_ref(top, %{ref: ref}, :ok, opts) do
    case run(top, ["update-ref", "-d", ref], opts) do
      {:ok, _out} -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp ref(session_id, turn_id), do: @prefix <> "#{session_id}/#{turn_id}"

  defp check_id(id) when is_binary(id) do
    if Regex.match?(@id, id) and not String.contains?(id, "..") and
         not String.ends_with?(id, [".", ".lock"]),
       do: :ok,
       else:
         {:error,
          "a checkpoint id must be 1 to 128 bytes of letters, digits, '.', '_', and '-', " <>
            "not start with '.', and have no '..'"}
  end

  defp check_id(_id), do: {:error, "a checkpoint id must be a string"}

  defp check_ref(@prefix <> rest) do
    case String.split(rest, "/") do
      [session_id, turn_id] ->
        with :ok <- check_id(session_id), do: check_id(turn_id)

      _other ->
        {:error, "a checkpoint ref is #{@prefix}<session_id>/<turn_id>"}
    end
  end

  defp check_ref(_ref), do: {:error, "a checkpoint ref is #{@prefix}<session_id>/<turn_id>"}

  defp repository(cwd, opts) do
    cwd = Path.expand(cwd)
    args = ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-path", "index"]

    if File.dir?(cwd) do
      resolve_repository(cwd, args, opts)
    else
      {:error, "the folder #{cwd} does not exist"}
    end
  end

  defp resolve_repository(cwd, args, opts) do
    with {:ok, out} <- run(cwd, args, opts),
         [top, index] <- String.split(out, "\n", trim: true) do
      {:ok, %{top: top, index: index}}
    else
      _other -> {:error, "the folder is not in a git work tree"}
    end
  end

  defp resolve(top, ref, opts) do
    case run(top, ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"], opts) do
      {:ok, sha} -> {:ok, String.trim(sha)}
      {:error, _text} -> {:error, "the checkpoint #{ref} does not exist"}
    end
  end

  defp target(repo, nil, opts), do: snapshot(repo, opts)
  defp target(_repo, ref_b, _opts), do: {:ok, ref_b}

  # The tree of the work tree, built in a copy of the user's index (the copy
  # keeps its stat cache) so the real index never changes.
  defp snapshot(repo, opts) do
    with_index(repo, opts, fn env ->
      with {:ok, _out} <- run(repo.top, ["add", "--all", "--", "."], env),
           {:ok, tree} <- run(repo.top, ["write-tree"], env),
           do: {:ok, String.trim(tree)}
    end)
  end

  defp with_index(repo, opts, fun) do
    tmp = repo.index <> ".helyx-#{System.unique_integer([:positive])}"

    env = [{"GIT_INDEX_FILE", tmp} | Keyword.get(opts, :env, [])]

    try do
      case File.cp(repo.index, tmp) do
        :ok ->
          keep_mtime(repo.index, tmp)
          fun.(Keyword.put(opts, :env, env))

        {:error, :enoent} ->
          fun.(Keyword.put(opts, :env, env))

        {:error, reason} ->
          {:error, "the index was not copied: #{:file.format_error(reason)}"}
      end
    after
      File.rm(tmp)
    end
  end

  # Git trusts a stat entry only when the file is older than the index; a copy
  # with a new mtime would hide a same-size edit made in the second of the
  # index. The copy gets the index's mtime, cut to the second (no later).
  defp keep_mtime(index, copy) do
    with {:ok, %File.Stat{mtime: mtime}} <- File.stat(index, time: :posix),
         do: File.touch(copy, mtime)
  end

  defp commit(top, tree, opts) do
    parent =
      case run(top, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], opts) do
        {:ok, head} -> ["-p", String.trim(head)]
        {:error, _text} -> []
      end

    message = "helyx checkpoint #{System.os_time(:millisecond)}"
    args = ["commit-tree", "--no-gpg-sign", tree | parent] ++ ["-m", message]

    case run(top, args, Keyword.update(opts, :env, @identity, &(@identity ++ &1))) do
      {:ok, sha} -> {:ok, String.trim(sha)}
      error -> error
    end
  end

  defp refs(top, session_id, opts) do
    format = "%(refname)%09%(objectname)%09%(contents:subject)"
    args = ["for-each-ref", "--format=" <> format, @prefix <> session_id <> "/"]

    with {:ok, out} <- run(top, args, opts, keep: {:head, @list_bytes + 1}) do
      truncated? =
        byte_size(out) > @list_bytes or (out != "" and not String.ends_with?(out, "\n"))

      lines = out |> String.split("\n") |> Enum.drop(-1)

      checkpoints =
        for line <- lines,
            [ref, sha, "helyx checkpoint " <> ms] <- [String.split(line, "\t")],
            {ms, ""} <- [Integer.parse(ms)] do
          %{
            turn_id: Path.basename(ref),
            ref: ref,
            sha: sha,
            created_at: DateTime.from_unix!(ms, :millisecond)
          }
        end

      {:ok, Enum.sort_by(checkpoints, & &1.created_at, {:desc, DateTime}), truncated?}
    end
  end

  defp delete(_top, out) when byte_size(out) > @list_bytes,
    do: {:error, "too many paths to restore safely"}

  defp delete(top, out) do
    out
    |> String.split(<<0>>, trim: true)
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case File.rm(Path.join(top, path)) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, "cannot delete #{path}: #{:file.format_error(reason)}"}}
      end
    end)
  end

  defp run(cwd, [command | _] = args, opts, run_opts \\ []) do
    env = [{"GIT_TERMINAL_PROMPT", "0"} | Keyword.get(opts, :env, [])]
    git_opts = [env: env] ++ Keyword.take(opts, [:hold]) ++ Keyword.take(run_opts, [:keep])

    case Worktree.git(["-C", cwd | args], cwd, @git_ms, git_opts) do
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
