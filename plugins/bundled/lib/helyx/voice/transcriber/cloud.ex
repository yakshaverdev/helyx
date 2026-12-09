defmodule Helyx.Voice.Transcriber.Cloud do
  @moduledoc """
  Transcribes audio with an OpenAI-compatible `POST /audio/transcriptions`
  endpoint.

  Options:

    * `:base_url` - the API root (default `https://api.openai.com/v1`).
    * `:api_key` - the bearer key (default the `OPENAI_API_KEY` variable;
      none sends no auth).
    * `:model` - the transcription model (default `gpt-4o-mini-transcribe`).
    * `:language` - an ISO-639-1 language code to override detection.
    * `:prompt` - hint text, such as dictionary terms to spell right.
    * `:filename` - the upload name; its extension tells the format
      (default `audio.wav`).
    * `:timeout_ms` - the receive timeout (default 60 000).
    * `:req_options` - more `Req` options, last (a test seam).
  """

  @behaviour Helyx.Voice.Transcriber

  @default_base_url "https://api.openai.com/v1"
  @default_model "gpt-4o-mini-transcribe"
  @message_max_bytes 500

  @impl true
  def transcribe(audio, opts) do
    form =
      [
        file: {audio, filename: Keyword.get(opts, :filename, "audio.wav")},
        model: Keyword.get(opts, :model, @default_model),
        response_format: "json"
      ] ++ Keyword.take(opts, [:language, :prompt])

    [
      base_url: Keyword.get(opts, :base_url, @default_base_url),
      url: "/audio/transcriptions",
      form_multipart: form,
      auth: auth(Keyword.get_lazy(opts, :api_key, fn -> System.get_env("OPENAI_API_KEY") end)),
      receive_timeout: Keyword.get(opts, :timeout_ms, 60_000),
      retry: false,
      redirect: false
    ]
    |> Keyword.merge(Keyword.get(opts, :req_options, []))
    |> Req.post()
    |> result()
  end

  defp auth(nil), do: nil
  defp auth(key), do: {:bearer, key}

  defp result({:ok, %Req.Response{status: 200, body: %{"text" => text}}}) when is_binary(text),
    do: {:ok, text}

  defp result({:ok, %Req.Response{status: 200}}), do: {:error, :bad_response}

  defp result({:ok, %Req.Response{status: status, body: body}}),
    do: {:error, {:http_status, status, message(body)}}

  defp result({:error, reason}), do: {:error, reason}

  defp message(%{"error" => %{"message" => message}}) when is_binary(message),
    do: Helyx.Text.cap(message, @message_max_bytes, :head)

  defp message(_body), do: nil
end
