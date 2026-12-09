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

  alias Helyx.Voice.Command

  @default_timeout_ms 120_000

  @impl true
  def transcribe(audio, opts) do
    command = Keyword.fetch!(opts, :command)

    with {:ok, model} <-
           Helyx.Voice.ModelCache.find(Keyword.fetch!(opts, :model), opts[:cache] || []) do
      Command.with_temp(
        [opts[:format] || "wav"],
        &run_transcribe(&1, audio, command, model, opts)
      )
    end
  end

  defp run_transcribe([file], audio, command, model, opts) do
    File.write!(file, audio)

    argv =
      Enum.map(
        command,
        &(&1 |> String.replace("{model}", model) |> String.replace("{audio}", file))
      )

    with {:ok, out} <-
           Command.run(
             argv ++ language(opts),
             Keyword.get(opts, :timeout_ms, @default_timeout_ms)
           ),
         do: {:ok, String.trim(out)}
  end

  defp language(opts) do
    case opts[:language] do
      nil -> []
      language -> [Keyword.get(opts, :language_flag, "-l"), language]
    end
  end
end
