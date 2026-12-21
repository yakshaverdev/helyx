defmodule Helyx.ProtectedPath do
  @moduledoc false

  @max_links 40

  @spec check(Path.t()) :: :ok | {:error, String.t()}
  def check(path) when is_binary(path) do
    if String.contains?(path, <<0>>) do
      {:error, "path cannot contain NUL bytes"}
    else
      expanded = Path.expand(path)

      with :ok <- check_segments(Path.split(expanded)),
           {:ok, resolved} <- realpath(expanded) do
        check_segments(Path.split(resolved))
      end
    end
  end

  # Note: path checks are check-then-write (without O_NOFOLLOW opens); they
  # guard direct file-tool writes and symlink targets against git/safe-mode tampering.
  defp check_segments(segments) do
    lower = Enum.map(segments, &String.downcase/1)

    cond do
      List.last(lower) == ".git" ->
        {:error, "protected git path (.git)"}

      protected_git_subpath?(lower) ->
        {:error, "protected git metadata path (.git hooks/config/gitdir/commondir)"}

      protected_safe_mode_path?(lower) ->
        {:error, "protected safe-mode marker (.helyx/safe_mode)"}

      true ->
        :ok
    end
  end

  defp protected_git_subpath?([]), do: false

  defp protected_git_subpath?([".git" | rest]) when rest != [] do
    "hooks" in rest or
      List.last(rest) in ["config", "config.worktree", "gitdir", "commondir"] or
      protected_git_subpath?(rest)
  end

  defp protected_git_subpath?([_ | rest]), do: protected_git_subpath?(rest)

  defp protected_safe_mode_path?([]), do: false

  defp protected_safe_mode_path?([".helyx", next | rest]) do
    next == "safe_mode" or String.starts_with?(next, "safe_mode.tmp-") or
      protected_safe_mode_path?([next | rest])
  end

  defp protected_safe_mode_path?([_ | rest]), do: protected_safe_mode_path?(rest)

  # Resolves `.`, `..`, and symlinks from the left; non-existent tail components stay intact.
  defp realpath(path), do: walk(Path.split(path), "/", 0)

  defp walk([], acc, _links), do: {:ok, acc}
  defp walk(["/" | rest], _acc, links), do: walk(rest, "/", links)
  defp walk(["." | rest], acc, links), do: walk(rest, acc, links)
  defp walk([".." | rest], acc, links), do: walk(rest, Path.dirname(acc), links)

  defp walk([part | rest], acc, links) do
    next = Path.join(acc, part)

    case File.read_link(next) do
      {:ok, _target} when links >= @max_links ->
        {:error, "too many symbolic links"}

      {:ok, target} ->
        full_target = if Path.type(target) == :absolute, do: target, else: Path.join(acc, target)
        walk(Path.split(full_target) ++ rest, "/", links + 1)

      {:error, _reason} ->
        walk(rest, next, links)
    end
  end
end
