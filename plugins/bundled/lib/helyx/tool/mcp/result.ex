defmodule Helyx.Tool.MCP.Result do
  @moduledoc false

  def reply(%{"result" => result}), do: {:ok, result}

  def reply(%{"error" => %{"message" => text}}) when is_binary(text),
    do: {:error, Helyx.Text.cap(text, 2_000, :head)}

  def reply(_message), do: {:error, "an answer with no result"}

  def call(reply, opts \\ [])
  def call({:ok, result}, opts), do: text(result, opts)
  def call({:error, text}, _opts), do: {:error, "the MCP server answered an error: " <> text}

  def text(result, opts \\ [])

  def text(%{} = result, opts) do
    prefer_structured? = Keyword.get(opts, :prefer_structured?, false)

    text =
      cond do
        prefer_structured? and result["structuredContent"] != nil ->
          structured(result["structuredContent"])

        match?([_ | _], result["content"]) ->
          Enum.map_join(result["content"], "\n", &block/1)

        true ->
          structured(result["structuredContent"])
      end

    if result["isError"] == true, do: {:error, text}, else: {:ok, text}
  end

  def text(_result, _opts), do: {:error, "the MCP server gave a result that is not an object"}

  defp block(%{"type" => "text", "text" => text}) when is_binary(text), do: text

  defp block(%{"type" => type, "data" => data} = block)
       when type in ["image", "audio"] and is_binary(data),
       do: "[#{type} #{string(block["mimeType"])}, #{decoded_size(data)} bytes, not shown]"

  defp block(%{"type" => "resource_link", "uri" => uri} = block) when is_binary(uri),
    do: "[resource #{string(block["name"])}: #{uri}]"

  defp block(%{"type" => "resource", "resource" => %{"text" => text}}) when is_binary(text),
    do: text

  defp block(%{"type" => "resource", "resource" => %{"blob" => blob} = resource})
       when is_binary(blob),
       do: "[resource #{string(resource["uri"])}, #{decoded_size(blob)} bytes, not shown]"

  defp block(_block), do: "[a content block that Helyx does not show]"

  defp structured(nil), do: ""
  defp structured(value), do: JSON.encode!(value)

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: "?"

  defp decoded_size(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> byte_size(bytes)
      :error -> byte_size(data)
    end
  end
end
