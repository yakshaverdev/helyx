defmodule Helyx.Voice.Synthesizer.Cloud do
  @moduledoc """
  Synthesizes speech with an OpenAI-compatible `POST /audio/speech`
  endpoint.

  Options:

    * `:base_url` - the API root (default `https://api.openai.com/v1`).
    * `:api_key` - the bearer key (default the `OPENAI_API_KEY` variable;
      none sends no auth).
    * `:model` - the speech model (default `gpt-4o-mini-tts`).
    * `:voice` - the voice (default `alloy`).
    * `:format` - `mp3` (default), `wav`, `opus`, `aac`, or `flac`.
    * `:speed` - the speed, from 0.25 to 4.0.
    * `:instructions` - how to speak, for models that take it.
    * `:timeout_ms` - the receive timeout (default 60 000).
    * `:req_options` - more `Req` options, last (a test seam).

  `available?/0` is true when `OPENAI_API_KEY` is set; `available?/1` checks
  `opts[:api_key]` and falls back to `OPENAI_API_KEY` when `:api_key` is absent.
  """

  @behaviour Helyx.Voice.Synthesizer

  @default_base_url "https://api.openai.com/v1"
  @default_model "gpt-4o-mini-tts"
  @default_voice "alloy"
  @mimes %{
    "mp3" => "audio/mpeg",
    "wav" => "audio/wav",
    "opus" => "audio/ogg",
    "aac" => "audio/aac",
    "flac" => "audio/flac"
  }
  @message_max_bytes 500

  @impl true
  def synthesize(text, opts) do
    format = Keyword.get(opts, :format, "mp3")

    case Map.fetch(@mimes, format) do
      {:ok, mime} -> post(text, format, opts) |> result(mime)
      :error -> {:error, {:unsupported_format, format}}
    end
  end

  @impl true
  def available?, do: available?([])

  @doc "Tells if `opts[:api_key]` or `OPENAI_API_KEY` is configured."
  @spec available?(keyword()) :: boolean()
  def available?(opts) when is_list(opts) do
    key = Keyword.get_lazy(opts, :api_key, fn -> System.get_env("OPENAI_API_KEY") end)
    is_binary(key) and key != ""
  end

  defp post(text, format, opts) do
    body =
      Map.new(
        [
          model: Keyword.get(opts, :model, @default_model),
          input: text,
          voice: Keyword.get(opts, :voice, @default_voice),
          response_format: format
        ] ++ Keyword.take(opts, [:speed, :instructions])
      )

    [
      base_url: Keyword.get(opts, :base_url, @default_base_url),
      url: "/audio/speech",
      json: body,
      auth: auth(Keyword.get_lazy(opts, :api_key, fn -> System.get_env("OPENAI_API_KEY") end)),
      receive_timeout: Keyword.get(opts, :timeout_ms, 60_000),
      retry: false,
      redirect: false
    ]
    |> Keyword.merge(Keyword.get(opts, :req_options, []))
    |> Req.post()
  end

  defp auth(nil), do: nil
  defp auth(key), do: {:bearer, key}

  defp result({:ok, %Req.Response{status: 200, body: audio}}, mime)
       when is_binary(audio) and audio != "",
       do: {:ok, %{audio: audio, mime: mime}}

  defp result({:ok, %Req.Response{status: 200}}, _mime), do: {:error, :bad_response}

  defp result({:ok, %Req.Response{status: status, body: body}}, _mime),
    do: {:error, {:http_status, status, message(body)}}

  defp result({:error, reason}, _mime), do: {:error, reason}

  defp message(%{"error" => %{"message" => message}}) when is_binary(message),
    do: Helyx.Text.cap(message, @message_max_bytes, :head)

  defp message(_body), do: nil
end
