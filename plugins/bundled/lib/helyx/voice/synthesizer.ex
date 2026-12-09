defmodule Helyx.Voice.Synthesizer do
  @moduledoc """
  A text-to-speech backend: text in, audio bytes and their MIME type out.
  The symmetric pair of `Helyx.Voice.Transcriber`. No bundled backend
  implements it yet.
  """

  @doc "Synthesizes `text` and returns the audio and its MIME type."
  @callback synthesize(text :: String.t(), opts :: keyword()) ::
              {:ok, %{audio: binary(), mime: String.t()}} | {:error, term()}

  @doc "Tells if the backend can run on this machine now."
  @callback available?() :: boolean()

  @optional_callbacks available?: 0
end
