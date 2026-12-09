defmodule Helyx.Provider.OpenAI.ErrorText do
  @moduledoc false
  # Formats HTTP/API errors using only status + safe identifier `type`/`code` fields so echoed API keys cannot leak.

  @max_field_bytes 64
  @field ~r/\A[a-z][a-z0-9_.-]*\z/

  @doc false
  def http(status, body, key), do: text("HTTP #{status}", decode(body, key))

  @doc false
  def api(%{} = error, key), do: text("API error", fields(error, key))
  def api(_error, _key), do: "API error"

  defp text(label, {nil, nil}), do: label
  defp text(label, {nil, code}), do: label <> " (code: " <> code <> ")"
  defp text(label, {type, nil}), do: label <> " (" <> type <> ")"
  defp text(label, {type, code}), do: label <> " (" <> type <> ": " <> code <> ")"

  defp decode(body, key) do
    case Helyx.JSON.decode(body) do
      {:ok, %{"error" => %{} = error}} -> fields(error, key)
      _ -> {nil, nil}
    end
  end

  defp fields(error, key), do: {field(error["type"], key), field(error["code"], key)}

  defp field(value, key) when is_binary(value) and byte_size(value) <= @max_field_bytes do
    if Regex.match?(@field, value) and not holds_key?(value, key), do: value
  end

  defp field(_value, _key), do: nil

  defp holds_key?(_value, nil), do: false
  defp holds_key?(value, key), do: String.contains?(value, key)
end
