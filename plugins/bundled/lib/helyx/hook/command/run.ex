defmodule Helyx.Hook.Command.Run do
  @moduledoc false
  # Runs the command of `Helyx.Hook.Command` (docs/features/command-hook.md):
  # `bash -c <command>` under `Helyx.Watchdog`, in its own process group that
  # the hook Task holds before the command runs, with `input` on standard input
  # followed by end of file. Standard output and standard error are redirected
  # to private temp files so the two streams stay separate and a background
  # child keeping them open does not delay the exit status.

  # The bytes kept of each stream: four times the result bound, so a
  # reason at that bound fits with JSON escapes.
  @max_output_bytes 4 * Helyx.Message.max_result_bytes()

  def max_output_bytes, do: @max_output_bytes

  # Returns `{:exit, status, stdout, stdout_cut?, stderr}`,
  # `{:not_started, reason}`, or `:unreadable`.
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
        case Helyx.Watchdog.start(argv, cwd, :open) do
          {:started, port, _pre, _handles} ->
            # JSON holds no raw NUL, so the NUL ends the input (`Helyx.Watchdog`).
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

  # `Helyx.Watchdog.start/4` needs perl; the hook has no `check/0` that
  # reports it at the start of a session, as the bash tool has.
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
