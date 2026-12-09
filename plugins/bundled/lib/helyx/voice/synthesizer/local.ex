defmodule Helyx.Voice.Synthesizer.Local do
  @moduledoc """
  Synthesizes speech with a local TTS command, such as Piper or a Kokoro
  runner, and a model (ONNX, GGUF) from `Helyx.Voice.ModelCache`.

  The text goes to a temporary file, and the command writes the audio to
  another temporary file; both are removed at the end. The command runs
  under `Helyx.Watchdog` in its own process group, so a timeout leaves no
  process behind. For a command that reads stdin, wrap it:
  `["sh", "-c", "piper -m \\"$1\\" -f \\"$3\\" < \\"$2\\"", "sh", "{model}", "{text}", "{output}"]`.

  Options:

    * `:command` (required) - the argv; each `{model}`, `{text}`, and
      `{output}` in an argument becomes the model path, the text file path,
      and the audio output path.
    * `:model` (required) - the model file name in the cache.
    * `:cache` - the options of `Helyx.Voice.ModelCache.find/2`.
    * `:format` - the audio file extension: `wav` (default), `mp3`,
      `ogg`, or `flac`.
    * `:timeout_ms` - the time limit of the command (default 120 000).

  `available?/0` reads these options from the `:voice_synthesizer` config
  of `:helyx_plugins`; see `available?/1`.
  """

  @behaviour Helyx.Voice.Synthesizer

  alias Helyx.Voice.Command

  @default_timeout_ms 120_000
  @mimes %{
    "wav" => "audio/wav",
    "mp3" => "audio/mpeg",
    "ogg" => "audio/ogg",
    "flac" => "audio/flac"
  }

  @impl true
  def synthesize(text, opts) do
    command = Keyword.fetch!(opts, :command)
    format = Keyword.get(opts, :format, "wav")

    with {:ok, mime} <- mime(format),
         {:ok, model} <-
           Helyx.Voice.ModelCache.find(Keyword.fetch!(opts, :model), opts[:cache] || []) do
      Command.with_temp(["txt", format], &run_synth(&1, text, command, model, mime, opts))
    end
  end

  defp run_synth([input, output], text, command, model, mime, opts) do
    File.write!(input, text)
    argv = Enum.map(command, &fill(&1, model, input, output))

    with {:ok, _out} <- Command.run(argv, Keyword.get(opts, :timeout_ms, @default_timeout_ms)) do
      Command.read_audio(output, mime)
    end
  end

  @impl true
  def available?, do: available?(Application.get_env(:helyx_plugins, :voice_synthesizer, []))

  @doc """
  Tells if the executable of `opts[:command]` is found and the model
  `opts[:model]` is verified in the cache.
  """
  @spec available?(keyword()) :: boolean()
  def available?(opts) do
    with [program | _] <- opts[:command],
         path when is_binary(path) <- System.find_executable(program),
         {:ok, _model} <- Helyx.Voice.ModelCache.find(opts[:model], opts[:cache] || []) do
      true
    else
      _ -> false
    end
  end

  defp mime(format) do
    case Map.fetch(@mimes, format) do
      {:ok, mime} -> {:ok, mime}
      :error -> {:error, {:unsupported_format, format}}
    end
  end

  defp fill(arg, model, input, output) do
    arg
    |> String.replace("{model}", model)
    |> String.replace("{text}", input)
    |> String.replace("{output}", output)
  end
end
