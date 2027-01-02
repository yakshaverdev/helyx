defmodule Helyx.Tool.MCP.Result do
  @moduledoc false

  alias Helyx.Message.{Content, Data, FileRef, Image, Text}

  def reply(%{"result" => result}), do: {:ok, result}

  def reply(%{"error" => %{"message" => text}}) when is_binary(text),
    do: {:error, Helyx.Text.cap(text, 2_000, :head)}

  def reply(_message), do: {:error, "an answer with no result"}

  def call(reply, opts \\ [])
  def call({:ok, result}, opts), do: text(result, opts)
  def call({:error, text}, _opts), do: {:error, "the MCP server answered an error: " <> text}

  def text(result, opts \\ [])

  def text(%{} = result, opts) do
    status = if result["isError"] == true, do: :error, else: :ok

    if Keyword.get(opts, :prefer_structured?, false) and result["structuredContent"] != nil do
      {status, structured(result["structuredContent"])}
    else
      {status, decode_result(result)}
    end
  end

  def text(_result, _opts), do: {:error, "the MCP server gave a result that is not an object"}

  defp decode_result(result) do
    content_blocks =
      case result["content"] do
        [_ | _] = list -> Enum.map(list, &decode_block/1)
        _other -> []
      end

    structured_blocks =
      case result["structuredContent"] do
        nil -> []
        value -> [%Data{data: value}]
      end

    blocks = content_blocks ++ structured_blocks
    collapse_blocks(blocks)
  end

  defp collapse_blocks([]), do: ""

  defp collapse_blocks(blocks) do
    if Enum.all?(blocks, &match?(%Text{}, &1)) do
      Enum.map_join(blocks, "\n", & &1.text)
    else
      blocks
    end
  end

  defp decode_block(%{"type" => "text", "text" => text}) when is_binary(text),
    do: %Text{text: text}

  defp decode_block(%{"type" => "image", "data" => data} = block) when is_binary(data),
    do: decode_image(block["mimeType"], data, nil)

  defp decode_block(%{"type" => "audio", "data" => data} = block) when is_binary(data) do
    %Text{
      text:
        Content.omission_notice(
          "audio",
          opt_string(block["mimeType"]),
          [],
          "#{decoded_size(data)} bytes; inline audio not supported"
        )
    }
  end

  defp decode_block(%{"type" => "resource_link", "uri" => uri} = block) when is_binary(uri) do
    decode_resource_link(uri, block)
  end

  defp decode_block(%{"type" => "resource", "resource" => %{"text" => text}})
       when is_binary(text),
       do: %Text{text: text}

  defp decode_block(%{"type" => "resource", "resource" => %{"blob" => blob} = resource})
       when is_binary(blob) do
    mime = opt_string(resource["mimeType"])

    if is_binary(mime) and String.downcase(mime) in Content.allowed_image_types() do
      decode_image(mime, blob, opt_safe_id(resource["uri"]))
    else
      %Text{
        text:
          Content.omission_notice(
            "resource",
            mime,
            [id: opt_safe_id(resource["uri"])],
            "#{decoded_size(blob)} bytes; binary resource not shown"
          )
      }
    end
  end

  defp decode_block(_block), do: %Text{text: "[a content block that Helyx does not show]"}

  defp decode_image(mime, raw_data, id) do
    cleaned = String.replace(raw_data, ~r/[\s\r\n]+/, "")
    mime_str = opt_string(mime)
    lower = if is_binary(mime_str), do: String.downcase(mime_str), else: nil

    cond do
      lower not in Content.allowed_image_types() ->
        omitted_image(mime_str, id, "unsupported image content type")

      byte_size(cleaned) > div(Content.max_image_bytes() + 2, 3) * 4 ->
        approx = div(byte_size(cleaned) * 3, 4)

        omitted_image(
          lower,
          id,
          "~#{approx} bytes exceeds #{Content.max_image_bytes()} byte limit"
        )

      true ->
        decode_image_b64(lower, cleaned, id)
    end
  end

  defp decode_image_b64(mime, cleaned, id) do
    max_bytes = Content.max_image_bytes()

    case Base.decode64(cleaned) do
      {:ok, bytes} when byte_size(bytes) > 0 and byte_size(bytes) <= max_bytes ->
        if Content.matches_image_signature?(mime, bytes) do
          %Image{content_type: mime, data: cleaned, size: byte_size(bytes), id: id}
        else
          omitted_image(mime, id, "image bytes do not match declared #{mime}")
        end

      {:ok, <<>>} ->
        omitted_image(mime, id, "empty image data")

      {:ok, bytes} ->
        omitted_image(mime, id, "#{byte_size(bytes)} bytes exceeds #{max_bytes} byte limit")

      :error ->
        omitted_image(mime, id, "invalid base64 image data")
    end
  end

  defp omitted_image(mime, id, reason),
    do: %Text{text: Content.omission_notice("image", mime, [id: id], reason)}

  defp decode_resource_link(uri, block) do
    mime =
      case opt_string(block["mimeType"]) do
        m when is_binary(m) ->
          if Content.valid_mime?(m), do: String.downcase(m), else: "application/octet-stream"

        nil ->
          "application/octet-stream"
      end

    name = opt_meta(block["name"])
    size = opt_non_neg_int(block["size"])

    cond do
      Content.suspicious_credentials?(uri) ->
        %Text{text: "[omitted file_ref: reference rejected because it may contain credentials]"}

      valid_ref_id?(uri) ->
        %FileRef{id: uri, content_type: mime, name: name, size: size}

      true ->
        %Text{
          text:
            Content.omission_notice(
              "file_ref",
              mime,
              [name: name],
              "resource link exceeds metadata limits"
            )
        }
    end
  end

  defp valid_ref_id?(s),
    do:
      byte_size(s) in 1..256 and String.valid?(s) and
        not Regex.match?(~r/[\x00-\x1F\x7F]/, s)

  defp opt_safe_id(s) when is_binary(s) do
    if valid_ref_id?(s) and not Content.suspicious_credentials?(s), do: s, else: nil
  end

  defp opt_safe_id(_), do: nil

  defp opt_meta(s) when is_binary(s) do
    if valid_ref_id?(s) and not Content.suspicious_credentials?(s), do: s, else: nil
  end

  defp opt_meta(_), do: nil

  defp opt_string(s) when is_binary(s) and s != "", do: s
  defp opt_string(_), do: nil

  defp opt_non_neg_int(n) when is_integer(n) and n >= 0, do: n
  defp opt_non_neg_int(_), do: nil

  defp structured(nil), do: ""
  defp structured(value), do: JSON.encode!(value)

  defp decoded_size(data) do
    cleaned = String.replace(data, ~r/[\s\r\n]+/, "")

    case Base.decode64(cleaned) do
      {:ok, bytes} -> byte_size(bytes)
      :error -> byte_size(data)
    end
  end
end
