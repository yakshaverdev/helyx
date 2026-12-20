defmodule CodingAgent.Files do
  @moduledoc """
  The file tree and the quick viewer of a working directory.

  `tree/2` lists the files under a directory: in a git repository it asks
  git, so `.gitignore` holds and `.git/` never shows; elsewhere it walks the
  directory and skips the VCS and build directories. `read/3` reads one file
  under the directory, capped, and never outside it.
  """

  alias Helyx.Worktree

  @git_ms 15_000
  @max_entries 2_000
  @entries_limit 5_000
  # The bytes of `ls-files` output kept: enough for the entries limit of long paths.
  @list_bytes 4_194_304
  @max_bytes 262_144
  @bytes_limit 4_194_304
  @sniff_bytes 8_192
  @skip_dirs ~w(.git .hg .svn _build deps node_modules target)

  @typedoc ~s[One entry of a tree: `type` is `"file"`, `"symlink"`, or `"directory"` (a submodule).]
  @type entry :: %{path: String.t(), type: String.t(), size: non_neg_integer()}

  @typedoc "One file read by `read/3`; `content` is nil for a binary file."
  @type file :: %{
          path: String.t(),
          binary: boolean(),
          size: non_neg_integer(),
          content: String.t() | nil,
          truncated: boolean()
        }

  @doc """
  The files under `cwd`, sorted by path, each path relative to `cwd`.
  `truncated` is true when there were more than `:max_entries`.

  Options: `:prefix`, a directory relative to `cwd` to list alone;
  `:max_entries`, default #{@max_entries}, clamped to 1..#{@entries_limit};
  `:hold` for the git runner, default false.
  """
  @spec tree(Path.t(), keyword()) ::
          {:ok, %{entries: [entry()], truncated: boolean()}} | {:error, term()}
  def tree(cwd, opts \\ []) do
    cwd = Path.expand(cwd)
    max = opts |> Keyword.get(:max_entries, @max_entries) |> clamp(1, @entries_limit)

    with {:ok, prefix} <- prefix(cwd, Keyword.get(opts, :prefix)),
         {:ok, paths, cut} <- paths(cwd, prefix, max, Keyword.get(opts, :hold, false)) do
      entries = paths |> Enum.flat_map(&entry(cwd, &1)) |> Enum.sort_by(& &1.path)
      {:ok, %{entries: entries, truncated: cut}}
    end
  end

  @doc """
  Reads `rel_path` under `cwd`: at most `:max_bytes` (default #{@max_bytes},
  clamped to 1..#{@bytes_limit}) from the byte `:offset` (default 0), cut at
  UTF-8 character boundaries; a cut character at the offset is skipped. A file
  with a NUL byte in its first #{@sniff_bytes} bytes is binary and has no
  content. A path that is absolute, or that leaves `cwd` by `..` or a
  symlink, is `{:error, :outside_root}`.
  """
  @spec read(Path.t(), String.t(), keyword()) :: {:ok, file()} | {:error, term()}
  def read(cwd, rel_path, opts \\ []) do
    cwd = Path.expand(cwd)
    max = opts |> Keyword.get(:max_bytes, @max_bytes) |> clamp(1, @bytes_limit)
    offset = max(Keyword.get(opts, :offset, 0), 0)

    with {:ok, safe} <- inside(cwd, rel_path),
         path = Path.join(cwd, safe),
         {:ok, %File.Stat{type: :regular, size: size}} <- regular(path),
         {:ok, data} <- head(path, offset, max + 1) do
      text = boundary(data, offset)
      {:ok, file(rel_path, size, offset + byte_size(data) - byte_size(text), text, max)}
    end
  end

  # Drop the continuation bytes of a character that starts before the offset.
  defp boundary(data, 0), do: data
  defp boundary(<<2::2, _::6, rest::binary>>, offset), do: boundary(rest, offset)
  defp boundary(data, _offset), do: data

  # `start` is the byte of the file where `data` starts.
  defp file(rel_path, size, start, data, max) do
    if String.contains?(binary_part(data, 0, min(byte_size(data), @sniff_bytes)), <<0>>) do
      %{path: rel_path, binary: true, size: size, content: nil, truncated: false}
    else
      content = Helyx.Text.cap(data, max, :head)

      %{
        path: rel_path,
        binary: false,
        size: size,
        content: content,
        truncated: start + byte_size(content) < size
      }
    end
  end

  defp regular(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} = ok -> ok
      {:ok, _stat} -> {:error, :not_regular}
      {:error, reason} -> {:error, reason}
    end
  end

  defp head(path, offset, bytes) do
    File.open(path, [:read, :binary], fn io ->
      {:ok, _position} = :file.position(io, offset)

      case IO.binread(io, bytes) do
        :eof -> ""
        data -> data
      end
    end)
  end

  # The path relative to `cwd`, normalized, when it stays under `cwd`
  # through `..` and every symlink.
  defp inside(cwd, path) when is_binary(path) do
    if String.contains?(path, <<0>>) do
      {:error, :outside_root}
    else
      case :filelib.safe_relative_path(path, cwd) do
        :unsafe -> {:error, :outside_root}
        safe -> {:ok, IO.chardata_to_string(safe)}
      end
    end
  end

  defp prefix(_cwd, nil), do: {:ok, ""}

  defp prefix(cwd, prefix) do
    with {:ok, safe} <- inside(cwd, prefix) do
      cond do
        safe == "" -> {:ok, ""}
        File.dir?(Path.join(cwd, safe)) -> {:ok, safe}
        true -> {:error, :not_directory}
      end
    end
  end

  defp paths(cwd, prefix, max, hold) do
    if git_repo?(cwd, hold), do: ls_files(cwd, prefix, max, hold), else: walk(cwd, prefix, max)
  end

  defp git_repo?(cwd, hold) do
    args = ["-C", cwd, "rev-parse", "--is-inside-work-tree"]
    match?({:ok, "true" <> _, 0}, Worktree.git(args, cwd, @git_ms, hold: hold))
  end

  defp ls_files(cwd, prefix, max, hold) do
    spec = if prefix == "", do: [], else: [prefix]
    args = ["-C", cwd, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--"]
    env = [{"GIT_LITERAL_PATHSPECS", "1"}, {"GIT_TERMINAL_PROMPT", "0"}]
    opts = [hold: hold, env: env, keep: {:head, @list_bytes}]

    case Worktree.git(args ++ spec, cwd, @git_ms, opts) do
      {:ok, out, 0} ->
        full = byte_size(out) < @list_bytes
        paths = String.split(out, <<0>>, trim: true)
        # A cut output ends in a partial path.
        paths = if full, do: paths, else: Enum.drop(paths, -1)
        # `--cached` and `--others` come one after the other, and `--cached`
        # lists a path once per unmerged stage.
        paths = paths |> Enum.sort() |> Enum.dedup()
        {:ok, Enum.take(paths, max), not full or length(paths) > max}

      {:ok, out, status} ->
        {:error, "git ls-files failed with the exit status #{status}: " <> tail(out)}

      {:timeout, _out} ->
        {:error, "git ls-files did not finish in time"}

      {:error, text} ->
        {:error, text}
    end
  end

  # Walks in name order and stops after `max + 1` files.
  defp walk(cwd, prefix, max) do
    {paths, count} = walk_dir(cwd, prefix, {[], 0}, max + 1)
    {:ok, paths |> Enum.reverse() |> Enum.take(max), count > max}
  end

  defp walk_dir(_cwd, _rel, {_paths, count} = acc, limit) when count >= limit, do: acc

  defp walk_dir(cwd, rel, acc, limit) do
    case File.ls(Path.join(cwd, rel)) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce(acc, fn name, acc -> walk_entry(cwd, join(rel, name), name, acc, limit) end)

      {:error, _reason} ->
        acc
    end
  end

  defp walk_entry(_cwd, _rel, _name, {_paths, count} = acc, limit) when count >= limit, do: acc

  defp walk_entry(cwd, rel, name, {paths, count} = acc, limit) do
    case File.lstat(Path.join(cwd, rel)) do
      {:ok, %File.Stat{type: :directory}} ->
        if name in @skip_dirs, do: acc, else: walk_dir(cwd, rel, acc, limit)

      {:ok, %File.Stat{type: type}} when type in [:regular, :symlink] ->
        {[rel | paths], count + 1}

      _other ->
        acc
    end
  end

  defp join("", name), do: name
  defp join(dir, name), do: dir <> "/" <> name

  defp entry(cwd, path) do
    case File.lstat(Path.join(cwd, path)) do
      {:ok, %File.Stat{type: type, size: size}} when type in [:regular, :symlink, :directory] ->
        [%{path: String.replace_invalid(path), type: type_name(type), size: size}]

      # A tracked file deleted from the work tree.
      _other ->
        []
    end
  end

  defp type_name(:regular), do: "file"
  defp type_name(:symlink), do: "symlink"
  defp type_name(:directory), do: "directory"

  defp tail(out), do: Helyx.Text.cap(out, 4_096, :tail)

  defp clamp(n, low, high) when is_integer(n), do: n |> max(low) |> min(high)
end
