defmodule Helyx.Voice.Transcriber.Local do
  @moduledoc """
  Transcribes audio with a local ASR command, such as whisper.cpp
  `whisper-cli` or a Nemotron GGUF runner, and a model from
  `Helyx.Voice.ModelCache`.

  The audio goes to a temporary file, which is removed at the end. The
  command runs under `Helyx.Watchdog` in its own process group, with no
  tool hands (`hold: false`, ADR 0004): this module releases the group
  when the command ends or times out. Its trimmed output is the
  transcript; stderr joins stdout, so the command must not log there
  (for whisper.cpp, pass `-nt -np`).

  Options:

    * `:command` (required) - the argv; each `{model}` and `{audio}` in
      an argument becomes the model path and the audio path.
    * `:model` (required) - the model file name in the cache.
    * `:cache` - the options of `Helyx.Voice.ModelCache.find/2`.
    * `:language` - a language code to override detection.
    * `:language_flag` - the flag before the language (default `-l`).
    * `:format` - the audio file extension (default `wav`).
    * `:timeout_ms` - the time limit of the command (default 120 000).
  """

  @behaviour Helyx.Voice.Transcriber

  alias Helyx.Watchdog.Group

  @default_timeout_ms 120_000
  @output_max_bytes 1024 * 1024

  @impl true
  def transcribe(audio, opts) do
    command = Keyword.fetch!(opts, :command)

    with {:ok, model} <-
           Helyx.Voice.ModelCache.find(Keyword.fetch!(opts, :model), opts[:cache] || []) do
      file = Path.join(System.tmp_dir!(), "helyx-voice-#{random()}.#{opts[:format] || "wav"}")

      try do
        File.write!(file, audio)

        argv =
          Enum.map(
            command,
            &(&1 |> String.replace("{model}", model) |> String.replace("{audio}", file))
          )

        run(argv ++ language(opts), Keyword.get(opts, :timeout_ms, @default_timeout_ms))
      after
        File.rm(file)
      end
    end
  end

  defp language(opts) do
    case opts[:language] do
      nil -> []
      language -> [Keyword.get(opts, :language_flag, "-l"), language]
    end
  end

  defp run(argv, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case Helyx.Watchdog.start(argv, System.tmp_dir!(), nil, deadline: deadline, hold: false) do
      {:error, reason} ->
        {:error, {:start, reason}}

      {:started, port, pre, handles} ->
        case read(port, pre, deadline) do
          {:exit, out, 0} ->
            release(handles, :deliver)
            {:ok, String.trim(out)}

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
