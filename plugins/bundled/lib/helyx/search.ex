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

  @spec grep(map(), Path.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def grep(args, cwd, opts \\ []) do
    with {:ok, rg} <- find_rg(opts),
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

      run_rg(
        rg,
        rg_args,
        cwd,
        :grep,
        args["limit"],
        Keyword.get(opts, :deadline_ms, @deadline_ms)
      )
    end
  end

  @spec find(map(), Path.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def find(args, cwd, opts \\ []) do
    with {:ok, rg} <- find_rg(opts),
         {:ok, target} <- resolve_target(args["path"], cwd, :dir) do
      rg_args =
        ["--files", "--color=never", "--sort=path", "--glob", args["glob"]] ++
          skip_globs() ++
          [target]

      run_rg(
        rg,
        rg_args,
        cwd,
        :find,
        args["limit"],
        Keyword.get(opts, :deadline_ms, @deadline_ms)
      )
    end
  end

  defp find_rg(opts) do
    rg = Keyword.get_lazy(opts, :rg, fn -> System.find_executable("rg") end)

    case {rg, System.find_executable("perl")} do
      {nil, _} -> {:error, "rg (ripgrep) is not on PATH"}
      {_, nil} -> {:error, "perl not found on PATH: rg runs under a perl watchdog"}
      {path, _} -> {:ok, path}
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

  defmodule Output do
    @moduledoc false
    defstruct [:kind, :left, :bytes, partial: "", lines: [], count: 0]

    def push(acc, chunk) do
      case :binary.split(chunk, "\n") do
        [part] -> append(acc, part)
        [part, rest] -> acc |> append(part) |> finish() |> push(rest)
      end
    end

    # Keep only enough bytes for the visible prefix. Count later lines
    # without retaining the port buffers they came from.
    defp append(acc, part) do
      cap = if acc.left == 0, do: 1, else: Helyx.Search.budget() + 3
      n = min(byte_size(part), cap - byte_size(acc.partial))
      %{acc | partial: acc.partial <> binary_part(part, 0, n)}
    end

    def finish(%{partial: ""} = acc), do: acc

    def finish(%{partial: raw} = acc) do
      line = Helyx.Search.line(acc.kind, String.trim_leading(raw, "./"))
      bytes = acc.bytes - byte_size(line) - if(acc.lines == [], do: 0, else: 1)
      acc = %{acc | partial: "", count: acc.count + 1}

      if bytes < 0 or acc.left == 0 do
        %{acc | left: 0}
      else
        %{acc | left: acc.left - 1, bytes: bytes, lines: [line | acc.lines]}
      end
    end
  end

  defp run_rg(rg, args, cwd, kind, limit, deadline_ms) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    output = %Output{kind: kind, left: limit, bytes: budget()}

    case Helyx.Watchdog.start([rg | args], cwd, nil, deadline: deadline, hold: false) do
      {:error, reason} ->
        {:error, reason}

      {:started, port, pre, handles} ->
        try do
          case read_rg(port, Output.push(output, pre), deadline) do
            {:exit, result, 0} ->
              release(handles, :deliver)
              {:ok, format(Output.finish(result))}

            {:exit, _result, 1} ->
              release(handles, :deliver)
              {:ok, "no match"}

            {:exit, result, _code} ->
              release(handles, :deliver)
              {:error, String.trim(format(Output.finish(result)))}

            :timeout ->
              release(handles, :cancel)
              {:error, "search timed out after #{deadline_ms} ms"}
          end
        after
          Helyx.Watchdog.close(port)
          flush_port(port)
        end
    end
  end

  # Check the deadline before receiving so queued port messages cannot starve the timeout.
  defp read_rg(port, output, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left <= 0 ->
        :timeout

      left ->
        receive do
          {^port, {:data, data}} -> read_rg(port, Output.push(output, data), deadline)
          {^port, {:exit_status, status}} -> {:exit, output, status}
        after
          left -> :timeout
        end
    end
  end

  defp release(handles, mode) do
    deadline = System.monotonic_time(:millisecond) + Helyx.Watchdog.Group.max_cancel_ms()
    _held = Helyx.Watchdog.Group.release(handles, mode, deadline)
    :ok
  rescue
    ErlangError -> :ok
  end

  defp flush_port(port) do
    receive do
      {^port, _} -> flush_port(port)
    after
      0 -> :ok
    end
  end

  defp format(%Output{count: 0}), do: "no match"

  defp format(%Output{lines: lines, count: total, kind: kind}) do
    kept = length(lines)
    body = lines |> Enum.reverse() |> Enum.join("\n")
    unit = if kind == :grep, do: "lines", else: "paths"

    if kept < total,
      do: body <> "\n#{kept} of #{total} #{unit} shown; #{total - kept} more not shown",
      else: body
  end

  @doc false
  def line(:grep, line) when byte_size(line) > @max_line_bytes,
    do: Helyx.Text.cap(line, @max_line_bytes, :head) <> @cut_mark

  def line(_, line), do: line
end
