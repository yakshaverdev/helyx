defmodule Helyx.Message.Content do
  @moduledoc """
  Validation, bounds, credential guards, and plain-text rendering for portable
  `Helyx.Message` content blocks (`Text`, `Data`, `Image`, `FileRef`).
  """

  alias Helyx.Message
  alias Helyx.Message.{Data, FileRef, Image, Text}
  alias Helyx.Session.Input

  @max_blocks 32
  @max_data_bytes 65_536
  @max_total_data_bytes 131_072
  @max_data_depth 64
  @max_image_bytes 1_048_576
  @max_image_b64_bytes div(@max_image_bytes + 2, 3) * 4
  @max_inline_images 4
  @max_total_inline_bytes 2 * 1_048_576
  @max_meta_bytes 256
  @max_alt_bytes 512
  @max_file_size 1_099_511_627_776

  @allowed_image_types ~w(image/png image/jpeg image/webp image/gif)
  @mime_regex ~r/\A[a-z0-9][a-z0-9!#$&^_.+-]{0,63}\/[a-z0-9][a-z0-9!#$&^_.+-]{0,127}\z/

  @sensitive_query_keys MapSet.new(~w(
    token access_token id_token refresh_token key api_key apikey secret
    client_secret password passwd pwd auth authorization sig signature
    x-amz-signature x-amz-credential x-amz-security-token x-goog-signature
    x-goog-credential
  ))

  @type user_block :: Text.t() | Data.t() | Image.t() | FileRef.t()
  @type result_block :: Text.t() | Data.t() | Image.t() | FileRef.t()

  @doc "Maximum number of content blocks in one user message or tool result."
  @spec max_blocks() :: pos_integer()
  def max_blocks, do: @max_blocks

  @doc "Maximum JSON-encoded byte size of one `Helyx.Message.Data` block."
  @spec max_data_bytes() :: pos_integer()
  def max_data_bytes, do: @max_data_bytes

  @doc "Maximum decoded byte size of one inline `Helyx.Message.Image` block."
  @spec max_image_bytes() :: pos_integer()
  def max_image_bytes, do: @max_image_bytes

  @doc "Maximum total decoded inline binary bytes in one message."
  @spec max_total_inline_bytes() :: pos_integer()
  def max_total_inline_bytes, do: @max_total_inline_bytes

  @doc "Maximum number of inline images in one message."
  @spec max_inline_images() :: pos_integer()
  def max_inline_images, do: @max_inline_images

  @doc "Allowed MIME types for inline `Helyx.Message.Image` blocks."
  @spec allowed_image_types() :: [String.t()]
  def allowed_image_types, do: @allowed_image_types

  @doc """
  Validates a non-empty list of user content blocks strictly. Returns
  `{:ok, canonical_blocks}` or `{:error, :invalid_content | :invalid_utf8 | :text_too_large}`.
  """
  @spec validate_user_blocks(term()) ::
          {:ok, [user_block()]} | {:error, :invalid_content | :invalid_utf8 | :text_too_large}
  def validate_user_blocks(blocks) when is_list(blocks) and blocks != [] do
    if length(blocks) > @max_blocks do
      {:error, :text_too_large}
    else
      init = %{text_bytes: 0, data_bytes: 0, image_bytes: 0, images: 0}

      blocks
      |> Enum.reduce_while({:ok, [], init}, &validate_user_block/2)
      |> case do
        {:ok, acc, _budget} -> {:ok, Enum.reverse(acc)}
        {:error, _} = err -> err
      end
    end
  end

  def validate_user_blocks(_other), do: {:error, :invalid_content}

  @doc """
  Validates and normalizes a non-empty list of tool result blocks.

  Oversized `Data` or `Image` blocks (or excess inline images) and
  credential-bearing `FileRef` blocks are converted into explicit omission
  `%Helyx.Message.Text{}` notices rather than truncating JSON or leaking
  credentials. Malformed structs or invalid types return `:error`.
  """
  @spec normalize_tool_blocks(term()) :: {:ok, [result_block()]} | :error
  def normalize_tool_blocks(blocks) when is_list(blocks) and blocks != [] do
    {kept, dropped_count} = split_excess_blocks(blocks)
    init = %{data_bytes: 0, image_bytes: 0, images: 0}

    kept
    |> Enum.reduce_while({:ok, [], init}, &normalize_tool_block/2)
    |> case do
      {:ok, acc, _budget} ->
        result = Enum.reverse(acc)

        if dropped_count > 0 do
          {:ok,
           result ++
             [
               %Text{
                 text:
                   "[omitted #{dropped_count} content block(s): exceeded #{@max_blocks} block limit]"
               }
             ]}
        else
          {:ok, result}
        end

      :error ->
        :error
    end
  end

  def normalize_tool_blocks(_other), do: :error

  @doc """
  Decodes a JSON map from the wire or store into a `%Text{}`, `%Data{}`,
  `%Image{}`, or `%FileRef{}` block, validating shape and bounds.
  """
  @spec decode_user_block(term()) ::
          {:ok, user_block()} | {:error, :invalid_content | :invalid_utf8 | :text_too_large}
  def decode_user_block(%{"type" => "text", "text" => text} = map)
      when map_size(map) == 2 and is_binary(text) do
    with :ok <- Input.text(text), do: {:ok, %Text{text: text}}
  end

  def decode_user_block(%{"type" => "data", "data" => data} = map) do
    if unknown_keys?(map, ~w(type data content_type id revision)) do
      {:error, :invalid_content}
    else
      block = %Data{
        data: data,
        content_type: Map.get(map, "content_type", "application/json"),
        id: Map.get(map, "id"),
        revision: Map.get(map, "revision")
      }

      strict_check_data(block)
    end
  end

  def decode_user_block(%{"type" => "image", "content_type" => ct, "data" => data} = map) do
    if unknown_keys?(map, ~w(type content_type data size id revision alt)) do
      {:error, :invalid_content}
    else
      block = %Image{
        content_type: ct,
        data: data,
        size: Map.get(map, "size"),
        id: Map.get(map, "id"),
        revision: Map.get(map, "revision"),
        alt: Map.get(map, "alt")
      }

      strict_check_image(block)
    end
  end

  def decode_user_block(%{"type" => "file_ref", "id" => id, "content_type" => ct} = map) do
    if unknown_keys?(map, ~w(type id content_type size revision name)) do
      {:error, :invalid_content}
    else
      block = %FileRef{
        id: id,
        content_type: ct,
        size: Map.get(map, "size"),
        revision: Map.get(map, "revision"),
        name: Map.get(map, "name")
      }

      strict_check_file_ref(block)
    end
  end

  def decode_user_block(_other), do: {:error, :invalid_content}

  defp strict_check_data(block) do
    case check_data(block, %{data_bytes: 0}) do
      {:ok, checked, _} -> {:ok, checked}
      {:omitted, _msg} -> {:error, :text_too_large}
      {:error, reason} -> {:error, reason}
    end
  end

  defp strict_check_image(block) do
    case check_image(block, %{image_bytes: 0, images: 0}) do
      {:ok, checked, _} -> {:ok, checked}
      {:omitted, _msg} -> {:error, :text_too_large}
      {:error, reason} -> {:error, reason}
    end
  end

  defp strict_check_file_ref(block) do
    case check_file_ref(block) do
      {:ok, checked} -> {:ok, checked}
      {:credentials, _} -> {:error, :invalid_content}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Decodes a list of wire user content blocks and validates aggregate limits."
  @spec decode_user_blocks(term()) ::
          {:ok, [user_block()]} | {:error, :invalid_content | :invalid_utf8 | :text_too_large}
  def decode_user_blocks(list) when is_list(list) and list != [] do
    if length(list) > @max_blocks do
      {:error, :text_too_large}
    else
      with {:ok, blocks} <- decode_each_user_block(list) do
        validate_user_blocks(blocks)
      end
    end
  end

  def decode_user_blocks(_other), do: {:error, :invalid_content}

  defp decode_each_user_block(list) do
    Enum.reduce_while(list, {:ok, []}, fn raw, {:ok, acc} ->
      case decode_user_block(raw) do
        {:ok, block} -> {:cont, {:ok, [block | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, blocks} -> {:ok, Enum.reverse(blocks)}
      {:error, _} = err -> err
    end
  end

  @doc "Whether `ref_id` contains URI userinfo or credential-like query/fragment parameters."
  @spec suspicious_credentials?(String.t()) :: boolean()
  def suspicious_credentials?(id) when is_binary(id) do
    case URI.new(id) do
      {:ok, %URI{userinfo: userinfo}} when is_binary(userinfo) ->
        true

      {:ok, %URI{query: query, fragment: fragment}} ->
        sensitive_kv?(query) or sensitive_kv?(fragment)

      _other ->
        false
    end
  end

  defp sensitive_kv?(nil), do: false
  defp sensitive_kv?(""), do: false

  defp sensitive_kv?(raw) when is_binary(raw) do
    raw
    |> URI.query_decoder()
    |> Enum.any?(fn {key, _val} ->
      MapSet.member?(@sensitive_query_keys, String.downcase(key))
    end)
  end

  @doc """
  Renders content blocks into lossless plain text for text-only consumers
  (compaction, Markdown export, hooks, nested calls, text-only harnesses).

  `Data` blocks are rendered as exact JSON with identity/revision metadata.
  `Image` and `FileRef` blocks render explicit notices rather than silently
  disappearing.
  """
  @spec render_blocks([Message.block()]) :: String.t()
  def render_blocks(blocks) when is_list(blocks) do
    blocks
    |> Enum.map(&render_block/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  @doc "Renders a single block to plain text."
  @spec render_block(Message.block()) :: String.t()
  def render_block(%Text{text: text}), do: text
  def render_block(%Message.Thinking{thinking: thinking}), do: thinking

  def render_block(%Message.ToolCall{name: name, arguments: args}),
    do: "[tool_call #{name} #{JSON.encode!(args)}]"

  def render_block(%Data{data: data, content_type: ct, id: id, revision: rev}) do
    meta = format_meta(id: id, revision: rev)
    "[data #{ct}#{meta}]\n#{JSON.encode!(data)}"
  end

  def render_block(%Image{content_type: ct, size: size, id: id, revision: rev, alt: alt}) do
    size_part = if is_integer(size), do: ", #{size} bytes", else: ""
    meta = format_meta(id: id, revision: rev)
    alt_part = if is_binary(alt) and alt != "", do: " — #{alt}", else: ""
    "[omitted image #{ct}#{size_part}#{meta}#{alt_part}: image not shown in text]"
  end

  def render_block(%FileRef{id: id, content_type: ct, size: size, revision: rev, name: name}) do
    parts =
      [
        ct,
        if(is_binary(name), do: "name=#{name}"),
        if(is_integer(size), do: "#{size} bytes"),
        if(is_binary(rev), do: "revision=#{rev}")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    "[file_ref #{id} (#{parts})]"
  end

  @doc """
  Flattens a multi-block tool result for nested tool callers (e.g. `codemode`).
  Preserves exact JSON when a single `Data` block is returned.
  """
  @spec nested_text([result_block()]) :: String.t()
  def nested_text([%Data{data: data}]), do: JSON.encode!(data)
  def nested_text(blocks) when is_list(blocks), do: render_blocks(blocks)

  @doc "Formats an explicit omission notice for a content block."
  @spec omission_notice(String.t(), String.t() | nil, keyword(), String.t()) :: String.t()
  def omission_notice(kind, content_type, meta_opts, reason) do
    ct_part = if is_binary(content_type) and content_type != "", do: " " <> content_type, else: ""
    meta = format_meta(meta_opts)
    "[omitted #{kind}#{ct_part}#{meta}: #{reason}]"
  end

  @doc "Checks whether `mime` is a valid MIME type string."
  @spec valid_mime?(term()) :: boolean()
  def valid_mime?(mime) when is_binary(mime) and byte_size(mime) in 3..@max_meta_bytes do
    String.valid?(mime) and Regex.match?(@mime_regex, String.downcase(mime))
  end

  def valid_mime?(_other), do: false

  # Internal validation

  defp split_excess_blocks(blocks) do
    if length(blocks) > @max_blocks do
      {Enum.take(blocks, @max_blocks - 1), length(blocks) - (@max_blocks - 1)}
    else
      {blocks, 0}
    end
  end

  defp validate_user_block(%Text{text: text}, {:ok, acc, budget}) when is_binary(text) do
    cond do
      not String.valid?(text) ->
        {:halt, {:error, :invalid_utf8}}

      budget.text_bytes + byte_size(text) > Input.max_text_bytes() ->
        {:halt, {:error, :text_too_large}}

      true ->
        {:cont,
         {:ok, [%Text{text: text} | acc],
          %{budget | text_bytes: budget.text_bytes + byte_size(text)}}}
    end
  end

  defp validate_user_block(%Data{} = block, {:ok, acc, budget}) do
    case check_data(block, budget) do
      {:ok, checked, next} -> {:cont, {:ok, [checked | acc], next}}
      {:omitted, _msg} -> {:halt, {:error, :text_too_large}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp validate_user_block(%Image{} = block, {:ok, acc, budget}) do
    case check_image(block, budget) do
      {:ok, checked, next} -> {:cont, {:ok, [checked | acc], next}}
      {:omitted, _msg} -> {:halt, {:error, :text_too_large}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp validate_user_block(%FileRef{} = block, {:ok, acc, budget}) do
    case check_file_ref(block) do
      {:ok, checked} -> {:cont, {:ok, [checked | acc], budget}}
      {:credentials, _msg} -> {:halt, {:error, :invalid_content}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp validate_user_block(_other, _acc), do: {:halt, {:error, :invalid_content}}

  defp normalize_tool_block(%Text{text: text}, {:ok, acc, budget}) when is_binary(text) do
    {:cont, {:ok, [%Text{text: Message.cut_result(text)} | acc], budget}}
  end

  defp normalize_tool_block(%Data{} = block, {:ok, acc, budget}) do
    case check_data(block, budget) do
      {:ok, checked, next} -> {:cont, {:ok, [checked | acc], next}}
      {:omitted, msg} -> {:cont, {:ok, [%Text{text: msg} | acc], budget}}
      {:error, _reason} -> {:halt, :error}
    end
  end

  defp normalize_tool_block(%Image{} = block, {:ok, acc, budget}) do
    case check_image(block, budget) do
      {:ok, checked, next} -> {:cont, {:ok, [checked | acc], next}}
      {:omitted, msg} -> {:cont, {:ok, [%Text{text: msg} | acc], budget}}
      {:error, _reason} -> {:halt, :error}
    end
  end

  defp normalize_tool_block(%FileRef{} = block, {:ok, acc, budget}) do
    case check_file_ref(block) do
      {:ok, checked} -> {:cont, {:ok, [checked | acc], budget}}
      {:credentials, msg} -> {:cont, {:ok, [%Text{text: msg} | acc], budget}}
      {:error, _reason} -> {:halt, :error}
    end
  end

  defp normalize_tool_block(_other, _acc), do: {:halt, :error}

  defp check_data(%Data{data: data, content_type: ct, id: id, revision: rev}, budget) do
    with true <- valid_mime?(ct),
         true <- optional_meta?(id),
         true <- optional_meta?(rev),
         false <- is_binary(id) and suspicious_credentials?(id) do
      check_data_payload(data, String.downcase(ct), id, rev, budget)
    else
      _ -> {:error, :invalid_content}
    end
  end

  defp check_data_payload(data, ct, id, rev, budget) do
    cond do
      :erlang.external_size(data) > 4 * @max_data_bytes + 64 ->
        {:omitted,
         omission_notice(
           "data",
           ct,
           [id: id, revision: rev],
           "payload exceeds #{@max_data_bytes} byte limit"
         )}

      not Input.json_value?(data, 0, @max_data_depth) ->
        {:error, :invalid_content}

      true ->
        case Message.encoded_size(data) do
          {:ok, bytes} when bytes > @max_data_bytes ->
            {:omitted,
             omission_notice(
               "data",
               ct,
               [id: id, revision: rev],
               "#{bytes} bytes exceeds #{@max_data_bytes} byte limit"
             )}

          {:ok, bytes} when budget.data_bytes + bytes > @max_total_data_bytes ->
            {:omitted,
             omission_notice(
               "data",
               ct,
               [id: id, revision: rev],
               "message data budget of #{@max_total_data_bytes} bytes exceeded"
             )}

          {:ok, bytes} ->
            {:ok, %Data{data: data, content_type: ct, id: id, revision: rev},
             %{budget | data_bytes: budget.data_bytes + bytes}}

          :error ->
            {:error, :invalid_content}
        end
    end
  end

  defp check_image(
         %Image{content_type: ct, data: data, size: size, id: id, revision: rev, alt: alt},
         budget
       ) do
    with true <- is_binary(ct) and String.downcase(ct) in @allowed_image_types,
         ct = String.downcase(ct),
         true <- is_binary(data) and String.valid?(data),
         true <- is_nil(size) or (is_integer(size) and size >= 0),
         true <- optional_meta?(id),
         true <- optional_meta?(rev),
         true <- optional_alt?(alt),
         false <- is_binary(id) and suspicious_credentials?(id) do
      check_image_bytes(ct, data, size, id, rev, alt, budget)
    else
      _ -> {:error, :invalid_content}
    end
  end

  defp check_image_bytes(ct, data, size, id, rev, alt, budget) do
    if byte_size(data) > @max_image_b64_bytes do
      approx = div(byte_size(data) * 3, 4)

      {:omitted,
       omission_notice(
         "image",
         ct,
         [id: id, revision: rev],
         "~#{approx} bytes exceeds #{@max_image_bytes} byte limit"
       )}
    else
      decode_and_budget_image(ct, data, size, id, rev, alt, budget)
    end
  end

  defp decode_and_budget_image(ct, data, size, id, rev, alt, budget) do
    case Base.decode64(data) do
      {:ok, raw} when byte_size(raw) > 0 ->
        verify_image_budget(ct, data, byte_size(raw), size, id, rev, alt, budget)

      _other ->
        {:error, :invalid_content}
    end
  end

  defp verify_image_budget(_ct, _data, decoded_bytes, size, _id, _rev, _alt, _budget)
       when is_integer(size) and size != decoded_bytes,
       do: {:error, :invalid_content}

  defp verify_image_budget(ct, _data, decoded_bytes, _size, id, rev, _alt, _budget)
       when decoded_bytes > @max_image_bytes do
    {:omitted,
     omission_notice(
       "image",
       ct,
       [id: id, revision: rev],
       "#{decoded_bytes} bytes exceeds #{@max_image_bytes} byte limit"
     )}
  end

  defp verify_image_budget(ct, _data, _decoded_bytes, _size, id, rev, _alt, %{images: count})
       when count >= @max_inline_images do
    {:omitted,
     omission_notice(
       "image",
       ct,
       [id: id, revision: rev],
       "exceeded #{@max_inline_images} inline images per message"
     )}
  end

  defp verify_image_budget(ct, _data, decoded_bytes, _size, id, rev, _alt, %{image_bytes: used})
       when used + decoded_bytes > @max_total_inline_bytes do
    {:omitted,
     omission_notice(
       "image",
       ct,
       [id: id, revision: rev],
       "message inline media budget of #{@max_total_inline_bytes} bytes exceeded"
     )}
  end

  defp verify_image_budget(ct, data, decoded_bytes, _size, id, rev, alt, budget) do
    {:ok,
     %Image{
       content_type: ct,
       data: data,
       size: decoded_bytes,
       id: id,
       revision: rev,
       alt: alt
     },
     %{
       budget
       | images: budget.images + 1,
         image_bytes: budget.image_bytes + decoded_bytes
     }}
  end

  defp check_file_ref(%FileRef{id: id, content_type: ct, size: size, revision: rev, name: name}) do
    with true <- valid_meta?(id),
         true <- valid_mime?(ct),
         true <- is_nil(size) or (is_integer(size) and size in 0..@max_file_size),
         true <- optional_meta?(rev),
         true <- optional_meta?(name) do
      if suspicious_credentials?(id) do
        {:credentials,
         "[omitted file_ref: reference rejected because it may contain credentials]"}
      else
        {:ok,
         %FileRef{
           id: id,
           content_type: String.downcase(ct),
           size: size,
           revision: rev,
           name: name
         }}
      end
    else
      _ -> {:error, :invalid_content}
    end
  end

  defp valid_meta?(s) when is_binary(s) and byte_size(s) in 1..@max_meta_bytes do
    String.valid?(s) and not has_control?(s)
  end

  defp valid_meta?(_other), do: false

  defp optional_meta?(nil), do: true
  defp optional_meta?(s), do: valid_meta?(s)

  defp optional_alt?(nil), do: true

  defp optional_alt?(s) when is_binary(s) and byte_size(s) <= @max_alt_bytes,
    do: String.valid?(s) and not has_control?(s)

  defp optional_alt?(_other), do: false

  defp has_control?(s), do: Regex.match?(~r/[\x00-\x1F\x7F]/, s)

  defp unknown_keys?(map, allowed), do: Enum.any?(Map.keys(map), &(&1 not in allowed))

  defp format_meta(opts) do
    pairs =
      for {key, val} <- opts, is_binary(val) and val != "", do: "#{key}=#{val}"

    case pairs do
      [] -> ""
      list -> " (" <> Enum.join(list, ", ") <> ")"
    end
  end
end
