defmodule CodingAgent.LogFile do
  @moduledoc """
  Holds the log of the VM while the TUI owns the terminal: no log line
  reaches the terminal, and the lines go to a file.
  """

  @filter :helyx_tui_log
  @handler :helyx_tui_log
  @max_log_bytes 10_485_760

  @typedoc "`:ok` when the lines go to the file, or the notice of a run with no file log."
  @type held() :: :ok | {:error, String.t()}

  @doc """
  The cap of a log file, in bytes, before the sink rotates it: the log of
  the TUI at this size and the log of `server.log` before a write passes
  it. Each keeps one older file, `<path>.0`.
  """
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_log_bytes

  @doc """
  Runs `fun` with the log held: the file handler `:helyx_tui_log` writes
  the events to `path`, then a filter on the `:default` handler drops
  every event, and the events that `:default` has queued go to the
  terminal before `fun` starts. `fun` gets `:ok`, or `{:error, notice}` when
  `path` is there and not a regular file, or does not open: then no file
  log runs, and no line reaches the terminal either. At the end the
  filter on `:default` goes, then a filter closes the file handler, also
  when `fun` raises; the file handler stays for the next hold. One process holds at a time. Returns the result of `fun`
  (`docs/features/coding-agent.md`, "TUI").
  """
  @spec run(Path.t(), (held() -> result)) :: result when result: term()
  def run(path, fun) do
    held = path |> check() |> open(path) |> notice(path)

    try do
      hush()
      drain()
      fun.(held)
    after
      release()
      close()
    end
  end

  defp hush do
    case :logger.add_handler_filter(:default, @filter, {&__MODULE__.drop/2, :held}) do
      :ok -> :ok
      {:error, {:not_found, :default}} -> :ok
      {:error, {:already_exist, @filter}} -> :ok
    end
  end

  # Flush events queued on `:default` before the TUI takes over the terminal.
  defp drain do
    case :logger.get_handler_config(:default) do
      {:ok, %{module: :logger_std_h}} -> sync(:default)
      _none_or_other -> :ok
    end
  end

  defp release do
    _ = :logger.remove_handler_filter(:default, @filter)
    :ok
  end

  defp sync(handler) do
    _ = :logger_std_h.filesync(handler)
    :ok
  catch
    :exit, {_reason, {:gen_server, :call, _args}} -> :ok
  end

  @doc false
  @spec drop(:logger.log_event(), term()) :: :stop
  def drop(_event, _args), do: :stop

  # Flush before exit because the VM may halt right after the TUI returns.
  defp close do
    case :logger.add_handler_filter(@handler, @filter, {&__MODULE__.drop/2, :closed}) do
      :ok -> sync(@handler)
      {:error, _not_found_or_closed} -> :ok
    end
  end

  # Use `lstat` so a FIFO or symlink is rejected before opening can block the logger.
  defp check(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :directory}} -> {:error, "is a folder"}
      {:ok, %File.Stat{type: :symlink}} -> {:error, "is a symbolic link"}
      {:ok, %File.Stat{}} -> {:error, "is not a regular file"}
      {:error, reason} -> {:error, posix(reason)}
    end
  end

  defp open(:ok, path) do
    file = path |> Path.absname() |> String.to_charlist()

    case :logger.get_handler_config(@handler) do
      {:ok, %{config: %{file: ^file}}} ->
        _ = :logger.remove_handler_filter(@handler, @filter)
        :ok

      {:ok, _other} ->
        :ok = :logger.remove_handler(@handler)
        add(file)

      {:error, {:not_found, @handler}} ->
        add(file)
    end
  end

  defp open(error, _path), do: error

  defp add(file) do
    config = %{file: file, max_no_bytes: @max_log_bytes, max_no_files: 1}
    handler = Map.put(settings(), :config, config)

    case :logger.add_handler(@handler, :logger_std_h, handler) do
      :ok -> :ok
      {:error, {:handler_not_added, {:open_failed, _file, reason}}} -> {:error, posix(reason)}
    end
  end

  # Mirror `:default` config while stripping any leftover drop filter from a killed holder.
  defp settings do
    case :logger.get_handler_config(:default) do
      {:ok, default} ->
        default
        |> Map.take([:level, :formatter, :filter_default])
        |> Map.put(:filters, List.keydelete(default.filters, @filter, 0))

      {:error, {:not_found, :default}} ->
        %{formatter: Logger.default_formatter()}
    end
  end

  defp notice(:ok, _path), do: :ok

  defp notice({:error, why}, path),
    do: {:error, CodingAgent.clean_line("no log file for this run (#{why}): #{path}")}

  defp posix(reason), do: "does not open: " <> to_string(:file.format_error(reason))
end
