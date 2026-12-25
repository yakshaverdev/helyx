defmodule Helyx.Voice.Transcriber do
  @moduledoc """
  A speech-to-text backend: audio bytes in, a transcript out.

  `Helyx.Voice.transcribe/2` checks the size of the audio before it calls a
  backend, and passes its options through. The bundled backends are
  `Helyx.Voice.Transcriber.Cloud` (an OpenAI-compatible endpoint) and
  `Helyx.Voice.Transcriber.Local` (a local ASR command).
  """

  @doc "Transcribes `audio` and returns the text."
  @callback transcribe(audio :: binary(), opts :: keyword()) ::
              {:ok, String.t()} | {:error, term()}
end
