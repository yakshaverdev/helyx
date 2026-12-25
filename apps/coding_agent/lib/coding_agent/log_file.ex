defmodule CodingAgent.LogFile do
  @moduledoc """
  Routes VM logs to a rotating file (`server.log`) while a detached
  `helyx serve` runs, suppressing duplicate output on `:default`.
  """

  @filter :helyx_server_log
  @handler :helyx_server_log
  @max_log_bytes 10_485_760

  @typedoc "`:ok` when logs route to the file, or `{:error, notice}` when the path cannot be opened."
  @type held() :: :ok | {:error, String.t()}

  @doc """
  The cap of `server.log`, in bytes, before rotation (keeping one older file, `<path>.0`).
  """
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_log_bytes

  @doc """
  Runs `fun` with VM logs routed to the rotating file handler `:helyx_server_log`
  at `path` and `:default` suppressed. Restores `:default` and flushes/removes
  the file handler on exit.
  """
  @spec run(Path.t(), (held() -> result)) :: result when result: term()
  def run(path, fun) do
    held = path |> check() |> open(path) |> notice(path)

    try do
      hush()
      fun.(held)
    after
      _ = :logger.remove_handler_filter(:default, @filter)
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

  @doc false
  @spec drop(:logger.log_event(), term()) :: :stop
  def drop(_event, _args), do: :stop

  defp close do
    _ = sync(@handler)
    _ = :logger.remove_handler(@handler)
    :ok
  end

  defp sync(handler) do
    _ = :logger_std_h.filesync(handler)
    :ok
  catch
    :exit, {_reason, {:gen_server, :call, _args}} -> :ok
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
    _ = :logger.remove_handler(@handler)
    file = path |> Path.absname() |> String.to_charlist()
    config = %{file: file, max_no_bytes: @max_log_bytes, max_no_files: 1}
    handler = Map.put(settings(), :config, config)

    case :logger.add_handler(@handler, :logger_std_h, handler) do
      :ok -> :ok
      {:error, {:handler_not_added, {:open_failed, _file, reason}}} -> {:error, posix(reason)}
    end
  end

  defp open(error, _path), do: error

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
