defmodule CodingAgent.Lock do
  @moduledoc false
  # Holds an OS flock via the native `priv/helyx_lock` port so the kernel releases
  # the lock when the owner exits.

  import Bitwise

  @reply_ms 5_000
  @max_output_bytes 4096
  @release_ms 1_000

  def release_ms, do: @release_ms

  def executable do
    path = Application.app_dir(:coding_agent, "priv/helyx_lock")

    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} when band(mode, 0o111) != 0 ->
        {:ok, path}

      _other ->
        {:error, {:lock_failed, "helyx_lock executable not found at #{path}"}}
    end
  end

  def check do
    with {:ok, _exe} <- executable(), do: :ok
  end

  def take(path, opts \\ []) do
    with {:ok, exe} <- resolve_exe(opts),
         nonce = Base.encode16(:crypto.strong_rand_bytes(8)),
         {:ok, port} <- open_port(exe, nonce, Path.rootname(path) <> ".lock") do
      case read_answer(port, &answer(&1, nonce)) do
        :ok ->
          {:ok, port}

        :locked ->
          close(port)
          {:error, :locked}

        {:error, text} ->
          close(port)
          {:error, {:lock_failed, String.replace_invalid(text, "")}}
      end
    end
  end

  defp open_port(exe, nonce, lock_path) do
    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, @max_output_bytes},
        args: [nonce, lock_path]
      ])

    {:ok, port}
  rescue
    e in ErlangError ->
      {:error, {:lock_failed, "could not start lock helper: #{:file.format_error(e.original)}"}}
  end

  defp resolve_exe(opts) do
    case Keyword.fetch(opts, :lock_exe) do
      {:ok, exe} when is_binary(exe) -> {:ok, exe}
      {:ok, _other} -> {:error, {:lock_failed, "helyx_lock executable not found"}}
      :error -> executable()
    end
  end

  defp answer(line, nonce) do
    case String.split(line, " ", parts: 3) do
      [^nonce, "ok"] -> :ok
      [^nonce, "locked"] -> :locked
      [^nonce, "error", reason] -> {:error, "cannot open the lock file: " <> reason}
      _other -> :other
    end
  end

  # data is a closure so secrets do not sit in call frames or stacktraces.
  def write_file(port, path, data) when is_function(data, 0),
    do: command(port, fn -> ["w", field(path), field(data.())] end)

  def remove_file(port, path), do: command(port, fn -> ["r", field(path)] end)

  defp field(text), do: [<<IO.iodata_length(text)::32>>, text]

  defp command(port, frame) do
    if send_bytes(port, frame) do
      with {:error, text} <- read_answer(port, &reply/1),
           do: {:error, String.replace_invalid(text, "")}
    else
      {:error, "the lock has ended"}
    end
  end

  defp reply("done"), do: :ok
  defp reply("fail " <> reason), do: {:error, reason}
  defp reply(_line), do: :other

  defp read_answer(port, parse),
    do: read_answer(port, parse, "", System.monotonic_time(:millisecond) + @reply_ms)

  # Keep reading after :exit_status until port :EXIT so trailing non-EOL bytes are not lost.
  defp read_answer(port, parse, pre, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      wait when wait > 0 ->
        receive do
          {^port, {:data, {:eol, line}}}
          when byte_size(pre) + byte_size(line) < @max_output_bytes ->
            case parse.(line) do
              :other -> read_answer(port, parse, pre <> line <> "\n", deadline)
              answer -> answer
            end

          {^port, {:data, {:noeol, part}}}
          when byte_size(pre) + byte_size(part) < @max_output_bytes ->
            read_answer(port, parse, pre <> part, deadline)

          {^port, {:data, _over}} ->
            {:error, "lock helper wrote #{@max_output_bytes} bytes with no answer in them"}

          {^port, {:exit_status, _}} ->
            read_answer(port, parse, pre, deadline)

          {:EXIT, ^port, _reason} ->
            {:error, "lock helper ended with no answer: " <> pre}
        after
          wait -> no_answer()
        end

      _past ->
        no_answer()
    end
  end

  defp no_answer, do: {:error, "lock helper gave no answer in #{@reply_ms} ms"}

  def release(nil), do: :ok

  def release(port) do
    if send_bytes(port, fn -> "x" end) do
      receive do
        {^port, {:exit_status, _status}} -> :ok
      after
        @release_ms -> :ok
      end
    end

    close(port)
    :ok
  end

  # Evaluate frame inside rescue so failed writes drop stacktraces containing secrets.
  defp send_bytes(port, frame) do
    Port.command(port, frame.())
  rescue
    ArgumentError -> false
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> false
  end
end
