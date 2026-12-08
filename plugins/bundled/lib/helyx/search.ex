defmodule Helyx.Search do
  @moduledoc false
  # Thin wrapper around `rg` (ripgrep) for the `grep` and `find` tools.

  @deadline_ms 10_000
  @max_entries 50_000
  @max_file_bytes 2_097_152
  @max_line_bytes 500
  @max_pattern_bytes 1_000
  @max_glob_bytes 256
  @max_context_lines 5
  @max_grep_limit 1_000
  @default_grep_limit 100
  @max_find_limit 2_000
  @default_find_limit 200
  @last_lines_bytes 256
  @skipped ~w(.git _build deps node_modules target .elixir_ls)
  @cut_mark "…"

  @type tool :: :grep | :find

  def max_pattern_bytes, do: @max_pattern_bytes
  def max_glob_bytes, do: @max_glob_bytes
  def max_context_lines, do: @max_context_lines
  def max_grep_limit, do: @max_grep_limit
  def default_grep_limit, do: @default_grep_limit
  def max_find_limit, do: @max_find_limit
  def default_find_limit, do: @default_find_limit
  def max_entries(_tool), do: @max_entries
  def max_file_bytes, do: @max_file_bytes
  def max_line_bytes, do: @max_line_bytes
  def budget, do: Helyx.Message.max_result_bytes() - @last_lines_bytes
  def deadline_ms(_tool), do: @deadline_ms

  @spec grep(map(), Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def grep(args, cwd) do
    with {:ok, rg} <- find_rg(),
         {:ok, target} <- resolve_target(args["path"], cwd, :any) do
      rg_args =
        [
          "--no-heading",
          "--with-filename",
          "--line-number",
          "--color=never",
          "--sort=path",
          "--max-filesize",
          Integer.to_string(@max_file_bytes)
        ] ++
          if(args["ignore_case"], do: ["--ignore-case"], else: []) ++
          if(args["context"] > 0, do: ["-C", Integer.to_string(args["context"])], else: []) ++
          if(is_binary(args["glob"]), do: ["--glob", args["glob"]], else: []) ++
          skip_globs() ++
          ["--", args["pattern"], target]

      case run_rg(rg, rg_args, cwd) do
        {:ok, ""} -> {:ok, "no match"}
        {:ok, output} -> {:ok, format_grep(output, args["limit"])}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @spec find(map(), Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def find(args, cwd) do
    with {:ok, rg} <- find_rg(),
         {:ok, target} <- resolve_target(args["path"], cwd, :dir) do
      rg_args =
        ["--files", "--color=never", "--sort=path", "--glob", args["glob"]] ++
          skip_globs() ++
          [target]

      case run_rg(rg, rg_args, cwd) do
        {:ok, ""} -> {:ok, "no match"}
        {:ok, output} -> {:ok, format_find(output, args["limit"])}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp find_rg do
    case System.find_executable("rg") do
      nil -> {:error, "rg (ripgrep) is not on PATH"}
      path -> {:ok, path}
    end
  end

  defp resolve_target(nil, _cwd, _kind), do: {:ok, "."}

  defp resolve_target(path, cwd, kind) do
    if String.contains?(path, <<0>>) do
      {:error, "path contains a NUL byte"}
    else
      full = Path.expand(path, cwd)

      case File.stat(full) do
        {:ok, %{type: :directory}} ->
          {:ok, Path.relative_to(full, cwd)}

        {:ok, %{type: :regular}} when kind == :any ->
          {:ok, Path.relative_to(full, cwd)}

        {:ok, %{type: :regular}} ->
          {:error, "cannot search #{path}: not a folder"}

        {:ok, %{type: other}} ->
          {:error, "cannot search #{path}: unsupported file type #{other}"}

        {:error, reason} ->
          {:error, "cannot search #{path}: #{:file.format_error(reason)}"}
      end
    end
  end

  defp skip_globs, do: Enum.flat_map(@skipped, &["--glob", "!#{&1}/**"])

  defp run_rg(rg, args, cwd) do
    task =
      Task.async(fn ->
        System.cmd(rg, args, cd: cwd, stderr_to_stdout: true)
      end)

    case Task.yield(task, @deadline_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, 0}} -> {:ok, output}
      {:ok, {_output, 1}} -> {:ok, ""}
      {:ok, {error, _code}} -> {:error, String.trim(error)}
      nil -> {:error, "search timed out after #{@deadline_ms} ms"}
    end
  end

  defp format_grep(output, limit) do
    lines =
      output
      |> String.split("\n", trim: true)
      |> Enum.map(&(&1 |> String.trim_leading("./") |> trim_line()))

    total = length(lines)
    shown = lines |> Enum.take(limit) |> take_budget(budget())
    kept = length(shown)

    body = Enum.join(shown, "\n")

    if kept < total do
      body <> "\n#{kept} of #{total} lines shown; #{total - kept} more not shown"
    else
      body
    end
  end

  defp format_find(output, limit) do
    paths =
      output
      |> String.split("\n", trim: true)
      |> Enum.map(&String.trim_leading(&1, "./"))

    total = length(paths)
    shown = paths |> Enum.take(limit) |> take_budget(budget())
    kept = length(shown)

    body = Enum.join(shown, "\n")

    if kept < total do
      body <> "\n#{kept} of #{total} paths shown; #{total - kept} more not shown"
    else
      body
    end
  end

  defp trim_line(line) when byte_size(line) <= @max_line_bytes, do: line
  defp trim_line(line), do: Helyx.Text.cap(line, @max_line_bytes, :head) <> @cut_mark

  defp take_budget(lines, max_bytes) do
    {kept, _used} =
      Enum.reduce_while(lines, {[], 0}, fn line, {acc, used} ->
        size = byte_size(line) + if(acc == [], do: 0, else: 1)

        if used + size <= max_bytes do
          {:cont, {[line | acc], used + size}}
        else
          {:halt, {acc, used}}
        end
      end)

    Enum.reverse(kept)
  end
end
