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

  Text-to-speech backends implement `Helyx.Voice.Synthesizer`.
  """

  require Logger

  @max_audio_bytes 25 * 1024 * 1024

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
