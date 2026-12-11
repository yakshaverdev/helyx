defmodule Helyx.Voice do
  @moduledoc """
  Speech for Helyx products: transcription through a pluggable
  `Helyx.Voice.Transcriber`, and optional cleanup of the transcript with a
  fast model (`Helyx.Voice.Cleanup`).

      {:ok, text} =
        Helyx.Voice.transcribe(audio,
          transcriber: Helyx.Voice.Transcriber.Cloud,
          language: "en",
          core: core,
          cleanup_model: "openrouter/openai/gpt-5-mini",
          dictionary: [project: ["Helyx", "GenServer"]]
        )

  Text-to-speech backends implement `Helyx.Voice.Synthesizer`, and
  `synthesize/2` reads text aloud through one of them.
  """

  require Logger

  @max_audio_bytes 25 * 1024 * 1024
  @max_speech_bytes 4_096

  @doc "The largest text that `synthesize/2` takes, in bytes."
  @spec max_speech_bytes() :: pos_integer()
  def max_speech_bytes, do: @max_speech_bytes

  @doc """
  Reads `text` aloud with the module in `:synthesizer` (required), which
  gets all of `opts`, and returns the audio and its MIME type.

  Errors: `:empty_text`, `:text_too_large` (over #{@max_speech_bytes}
  bytes), and the errors of the synthesizer.
  """
  @spec synthesize(String.t(), keyword()) ::
          {:ok, %{audio: binary(), mime: String.t()}} | {:error, term()}
  def synthesize(text, _opts) when byte_size(text) == 0, do: {:error, :empty_text}

  def synthesize(text, _opts) when byte_size(text) > @max_speech_bytes,
    do: {:error, :text_too_large}

  def synthesize(text, opts) when is_binary(text),
    do: Keyword.fetch!(opts, :synthesizer).synthesize(text, opts)

  @doc "The largest audio that `transcribe/2` takes, in bytes."
  @spec max_audio_bytes() :: pos_integer()
  def max_audio_bytes, do: @max_audio_bytes

  @doc """
  Transcribes `audio` with the module in `:transcriber` (required), which
  gets all of `opts`.

  With `:core` and `:cleanup_model` (a model ref), the transcript then goes
  through `Helyx.Voice.Cleanup.clean/4`, with the same `opts`. If the
  cleanup fails, the raw transcript comes back, so no dictation is lost.

  Errors: `:empty_audio`, `:audio_too_large` (over #{@max_audio_bytes}
  bytes), and the errors of the transcriber.
  """
  @spec transcribe(binary(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def transcribe(audio, _opts) when byte_size(audio) == 0, do: {:error, :empty_audio}

  def transcribe(audio, _opts) when byte_size(audio) > @max_audio_bytes,
    do: {:error, :audio_too_large}

  def transcribe(audio, opts) when is_binary(audio) do
    transcriber = Keyword.fetch!(opts, :transcriber)

    with {:ok, text} <- transcriber.transcribe(audio, opts) do
      cleanup(text, opts[:core], opts[:cleanup_model], opts)
    end
  end

  defp cleanup(text, core, model, opts) when core != nil and model != nil do
    case Helyx.Voice.Cleanup.clean(core, model, text, opts) do
      {:ok, cleaned} ->
        {:ok, cleaned}

      {:error, reason} ->
        Logger.warning("voice cleanup failed, keeping the raw transcript: #{inspect(reason)}")
        {:ok, text}
    end
  end

  defp cleanup(text, _core, _model, _opts), do: {:ok, text}
end
