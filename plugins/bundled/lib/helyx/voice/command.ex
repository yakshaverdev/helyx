defmodule Helyx.Voice.Command do
  @moduledoc false
  # Runs a local speech command under `Helyx.Watchdog` in its own process group,
  # with no tool hands (`hold: false`, ADR 0004), and releases the group when
  # the command ends or times out. Stderr joins stdout.

  alias Helyx.Watchdog.Group

  @output_max_bytes 1024 * 1024

  @doc false
  @spec run([String.t()], pos_integer()) :: {:ok, binary()} | {:error, term()}
  def run(argv, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case Helyx.Watchdog.start(argv, System.tmp_dir!(), nil, deadline: deadline, hold: false) do
      {:error, reason} ->
        {:error, {:start, reason}}

      {:started, port, pre, handles} ->
        case read(port, pre, deadline) do
          {:exit, out, 0} ->
            release(handles, :deliver)
            {:ok, out}

          {:exit, out, status} ->
            release(handles, :deliver)
            {:error, {:exit_status, status, Helyx.Text.cap(out, 2_000, :tail)}}

          {:stop, reason} ->
            release(handles, :cancel)
            Helyx.Watchdog.close(port)
            {:error, reason}
        end
    end
  end

  @doc false
  # Calls `fun` with a fresh temporary path for each extension and removes them all after.
  @spec with_temp([String.t()], ([Path.t()] -> result)) :: result when result: var
  def with_temp(extensions, fun) do
    paths =
      for ext <- extensions,
          do: Path.join(System.tmp_dir!(), "helyx-voice-#{random()}.#{ext}")

    try do
      fun.(paths)
    after
      Enum.each(paths, &File.rm/1)
    end
  end

  @doc false
  # Gives the audio a command wrote to `output`; an empty or missing file is `:no_audio`.
  @spec read_audio(Path.t(), String.t()) ::
          {:ok, %{audio: binary(), mime: String.t()}} | {:error, :no_audio}
  def read_audio(output, mime) do
    case File.read(output) do
      {:ok, audio} when audio != "" -> {:ok, %{audio: audio, mime: mime}}
      _ -> {:error, :no_audio}
    end
  end

  # Check the deadline before receiving so queued port messages cannot starve the timeout.
  defp read(port, out, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left <= 0 ->
        {:stop, :timeout}

      _left when byte_size(out) > @output_max_bytes ->
        {:stop, :output_too_large}

      left ->
        receive do
          {^port, {:data, data}} -> read(port, out <> data, deadline)
          {^port, {:exit_status, status}} -> {:exit, out, status}
        after
          left -> {:stop, :timeout}
        end
    end
  end

  defp release(handles, mode) do
    _held =
      Group.release(handles, mode, System.monotonic_time(:millisecond) + Group.max_cancel_ms())

    :ok
  end

  defp random, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
end
