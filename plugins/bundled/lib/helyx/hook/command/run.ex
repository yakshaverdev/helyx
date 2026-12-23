defmodule Helyx.Hook.Command.Run do
  @moduledoc false
  # Runs hook commands under `Helyx.Watchdog`, redirecting stdout/stderr to private temp files
  # so streams stay separate and background children don't delay exit.

  @max_output_bytes 4 * Helyx.Message.max_result_bytes()

  def max_output_bytes, do: @max_output_bytes

  def run(input, command, cwd) do
    with {:ok, _perl} <- find_perl(),
         {:ok, dir} <- make_temp_dir() do
      out_path = Path.join(dir, "out")
      err_path = Path.join(dir, "err")
      bash = System.find_executable("bash") || "/bin/bash"

      argv = [
        "/bin/sh",
        "-c",
        ~S(exec "$0" -c "$1" >"$2" 2>"$3"),
        bash,
        command,
        out_path,
        err_path
      ]

      try do
        # Run in the private 0700 temp dir when the session has no working directory.
        case Helyx.Watchdog.start(argv, cwd || dir, :open) do
          {:started, port, _pre, _handles} ->
            # JSON contains no raw NUL, so `<<0>>` safely signals watchdog stdin EOF.
            Helyx.Watchdog.write(port, [input, <<0>>])
            status = await_exit(port)
            read_result(status, out_path, err_path)

          {:error, reason} ->
            {:not_started, reason}
        end
      after
        File.rm_rf(dir)
      end
    else
      {:error, reason} -> {:not_started, reason}
    end
  end

  defp find_perl do
    case System.find_executable("perl") do
      nil -> {:error, "perl not found: the command runs under a perl watchdog"}
      perl -> {:ok, perl}
    end
  end

  defp make_temp_dir do
    name =
      "helyx-hook-#{:erlang.unique_integer([:positive, :monotonic])}-#{:rand.uniform(1_000_000)}"

    dir = Path.join(System.tmp_dir!(), name)

    case File.mkdir(dir) do
      :ok ->
        _ = File.chmod(dir, 0o700)
        {:ok, dir}

      {:error, reason} ->
        {:error, "could not create hook output directory: #{:file.format_error(reason)}"}
    end
  end

  defp await_exit(port) do
    receive do
      {^port, {:data, _data}} -> await_exit(port)
      {^port, {:exit_status, status}} -> status
    end
  end

  defp read_result(status, out_path, err_path) do
    with {:ok, stdout, cut?} <- read_bounded(out_path, @max_output_bytes),
         {:ok, stderr, _err_cut?} <- read_bounded(err_path, @max_output_bytes) do
      {:exit, status, stdout, cut?, stderr}
    else
      :error -> :unreadable
    end
  end

  defp read_bounded(path, max) do
    case File.open(path, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          case :file.read(fd, max + 1) do
            :eof -> {:ok, "", false}
            {:ok, data} when byte_size(data) > max -> {:ok, binary_part(data, 0, max), true}
            {:ok, data} -> {:ok, data, false}
            {:error, _reason} -> :error
          end
        after
          _ = File.close(fd)
        end

      {:error, :enoent} ->
        {:ok, "", false}

      {:error, _reason} ->
        :error
    end
  end
end
