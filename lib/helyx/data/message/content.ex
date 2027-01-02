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

  @sensitive_exact_keys MapSet.new(~w(
    key pwd auth sig jwt bearer authorization credential credentials awsaccesskeyid
  ))

  @sensitive_key_suffixes ~w(
    token secret password passwd apikey privatekey secretkey accesskey
    signature credential credentials
  )

  @cut_marker "\n[… cut …]\n"
  @text_cut_suffix "\n[… cut: result exceeded 65536 byte text limit]"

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
      init = %{total_bytes: 0, data_bytes: 0, image_bytes: 0, images: 0}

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

  Oversized `Data` or `Image` blocks (or excess inline images, deep JSON,
  mismatched image bytes, or total text past `Helyx.Message.max_result_bytes/0`)
  and credential-bearing `FileRef` blocks are converted into explicit omission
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
        staged =
          acc
          |> Enum.reverse()
          |> maybe_append_block_notice(dropped_count)

        {:ok, apply_tool_text_budget(staged)}

      :error ->
        :error
    end
  end

  def normalize_tool_blocks(_other), do: :error

  @doc """
  Validates aggregate data/image limits for decoded blocks loaded from `Helyx.Store`.
  Raises `ArgumentError` if limits are exceeded. Text-only messages pass untouched.
  """
  @spec check_stored_aggregates!([Message.block()]) :: :ok
  def check_stored_aggregates!(blocks) when is_list(blocks) do
    if Enum.any?(blocks, &match?(%mod{} when mod in [Data, Image, FileRef], &1)) do
      {data_bytes, images, image_bytes} =
        Enum.reduce(blocks, {0, 0, 0}, &accumulate_stored_block/2)

      check_stored_totals!(data_bytes, images, image_bytes)
    else
      :ok
    end
  end

  defp accumulate_stored_block(%Data{data: data}, {db, imgs, ib}) do
    case Message.encoded_size(data) do
      {:ok, bytes} -> {db + bytes, imgs, ib}
      :error -> raise ArgumentError, "invalid stored data payload"
    end
  end

  defp accumulate_stored_block(%Image{size: size, data: data}, {db, imgs, ib}) do
    bytes = if is_integer(size), do: size, else: div(byte_size(data) * 3, 4)
    {db, imgs + 1, ib + bytes}
  end

  defp accumulate_stored_block(_other, acc), do: acc

  defp check_stored_totals!(data_bytes, _images, _image_bytes)
       when data_bytes > @max_total_data_bytes,
       do: raise(ArgumentError, "stored message exceeds total data byte limit")

  defp check_stored_totals!(_data_bytes, images, _image_bytes)
       when images > @max_inline_images,
       do: raise(ArgumentError, "stored message exceeds inline image count limit")

  defp check_stored_totals!(_data_bytes, _images, image_bytes)
       when image_bytes > @max_total_inline_bytes,
       do: raise(ArgumentError, "stored message exceeds inline image byte limit")

  defp check_stored_totals!(_data_bytes, _images, _image_bytes), do: :ok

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
      {:ok, checked, _next, _bytes} -> {:ok, checked}
      {:omitted, _msg} -> {:error, :text_too_large}
      {:depth_exceeded, _msg} -> {:error, :invalid_content}
      {:error, reason} -> {:error, reason}
    end
  end

  defp strict_check_image(block) do
    case check_image(block, %{image_bytes: 0, images: 0}) do
      {:ok, checked, _next} -> {:ok, checked}
      {:omitted, _msg} -> {:error, :text_too_large}
      {:bad_signature, _msg} -> {:error, :invalid_content}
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

  @doc "Whether `ref_id` contains URI userinfo, credential-like parameters, or a malformed URI."
  @spec suspicious_credentials?(String.t()) :: boolean()
  def suspicious_credentials?(id) when is_binary(id) do
    cond do
      Regex.match?(~r/\A[^\/\s]+:[^\/\s]+@[^\/\s]+/, id) ->
        true

      uri_like?(id) ->
        check_uri_credentials(id)

      true ->
        false
    end
  end

  defp uri_like?(s) do
    String.contains?(s, "://") or
      String.starts_with?(s, "//") or
      String.starts_with?(String.downcase(s), "mailto:") or
      (String.contains?(s, "?") and String.contains?(s, "=")) or
      (String.contains?(s, "#") and String.contains?(s, "="))
  end

  defp check_uri_credentials(id) do
    case URI.new(id) do
      {:ok, %URI{userinfo: userinfo}} when is_binary(userinfo) ->
        true

      {:ok, %URI{query: query, fragment: fragment}} ->
        sensitive_kv?(query) or sensitive_fragment?(fragment)

      {:error, _} ->
        true
    end
  end

  defp sensitive_fragment?(nil), do: false
  defp sensitive_fragment?(""), do: false

  defp sensitive_fragment?(fragment) when is_binary(fragment) do
    trimmed = String.trim_leading(fragment, "!")

    if sensitive_kv?(trimmed) do
      true
    else
      case String.split(trimmed, "?", parts: 2) do
        [_route, query] -> sensitive_kv?(query)
        _ -> false
      end
    end
  end

  defp sensitive_kv?(nil), do: false
  defp sensitive_kv?(""), do: false

  defp sensitive_kv?(raw) when is_binary(raw) do
    raw
    |> String.split(["&", ";"], trim: true)
    |> Enum.any?(&sensitive_pair?/1)
  end

  defp sensitive_pair?(pair) do
    key =
      pair
      |> String.split("=", parts: 2)
      |> hd()
      |> safe_decode_key()
      |> String.downcase()
      |> String.trim_leading("!")
      |> String.replace(["-", "_"], "")

    MapSet.member?(@sensitive_exact_keys, key) or
      Enum.any?(@sensitive_key_suffixes, &String.ends_with?(key, &1))
  end

  defp safe_decode_key(key) do
    URI.decode_www_form(key)
  rescue
    ArgumentError -> key
  end

  @doc "Checks whether decoded raster bytes match the declared image MIME type signature."
  @spec matches_image_signature?(String.t(), binary()) :: boolean()
  def matches_image_signature?("image/png", <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>),
    do: true

  def matches_image_signature?("image/jpeg", <<0xFF, 0xD8, 0xFF, _::binary>>), do: true
  def matches_image_signature?("image/gif", <<"GIF87a", _::binary>>), do: true
  def matches_image_signature?("image/gif", <<"GIF89a", _::binary>>), do: true

  def matches_image_signature?("image/webp", <<"RIFF", _::binary-size(4), "WEBP", _::binary>>),
    do: true

  def matches_image_signature?(_mime, _bytes), do: false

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

  defp maybe_append_block_notice(staged, 0), do: staged

  defp maybe_append_block_notice(staged, dropped_count) do
    staged ++
      [
        {:notice,
         "[omitted #{dropped_count} content block(s): exceeded #{@max_blocks} block limit]"}
      ]
  end

  defp validate_user_block(%Text{text: text}, {:ok, acc, budget}) when is_binary(text) do
    cond do
      not String.valid?(text) ->
        {:halt, {:error, :invalid_utf8}}

      budget.total_bytes + byte_size(text) > Input.max_text_bytes() ->
        {:halt, {:error, :text_too_large}}

      true ->
        {:cont,
         {:ok, [%Text{text: text} | acc],
          %{budget | total_bytes: budget.total_bytes + byte_size(text)}}}
    end
  end

  defp validate_user_block(%Data{} = block, {:ok, acc, budget}) do
    case check_data(block, budget) do
      {:ok, checked, next, encoded_bytes} ->
        charge_user_total(checked, acc, next, encoded_bytes + block_meta_bytes(checked))

      {:omitted, _msg} ->
        {:halt, {:error, :text_too_large}}

      {:depth_exceeded, _msg} ->
        {:halt, {:error, :invalid_content}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp validate_user_block(%Image{} = block, {:ok, acc, budget}) do
    case check_image(block, budget) do
      {:ok, checked, next} ->
        charge_user_total(checked, acc, next, byte_size(checked.data) + block_meta_bytes(checked))

      {:omitted, _msg} ->
        {:halt, {:error, :text_too_large}}

      {:bad_signature, _msg} ->
        {:halt, {:error, :invalid_content}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp validate_user_block(%FileRef{} = block, {:ok, acc, budget}) do
    case check_file_ref(block) do
      {:ok, checked} ->
        charge_user_total(checked, acc, budget, block_meta_bytes(checked))

      {:credentials, _msg} ->
        {:halt, {:error, :invalid_content}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp validate_user_block(_other, _acc), do: {:halt, {:error, :invalid_content}}

  defp charge_user_total(checked, acc, budget, delta) do
    if budget.total_bytes + delta > Input.max_text_bytes() do
      {:halt, {:error, :text_too_large}}
    else
      {:cont, {:ok, [checked | acc], %{budget | total_bytes: budget.total_bytes + delta}}}
    end
  end

  defp block_meta_bytes(%Data{content_type: ct, id: id, revision: rev}),
    do: byte_size(ct) + opt_bytes(id) + opt_bytes(rev)

  defp block_meta_bytes(%Image{content_type: ct, id: id, revision: rev, alt: alt}),
    do: byte_size(ct) + opt_bytes(id) + opt_bytes(rev) + opt_bytes(alt)

  defp block_meta_bytes(%FileRef{id: id, content_type: ct, revision: rev, name: name}),
    do: byte_size(id) + byte_size(ct) + opt_bytes(rev) + opt_bytes(name)

  defp opt_bytes(nil), do: 0
  defp opt_bytes(s) when is_binary(s), do: byte_size(s)

  defp normalize_tool_block(%Text{text: text}, {:ok, acc, budget}) when is_binary(text) do
    clean = if String.valid?(text), do: text, else: String.replace_invalid(text)
    {:cont, {:ok, [{:text, clean} | acc], budget}}
  end

  defp normalize_tool_block(%Data{} = block, {:ok, acc, budget}) do
    case check_data(block, budget) do
      {:ok, checked, next, _bytes} -> {:cont, {:ok, [checked | acc], next}}
      {:omitted, msg} -> {:cont, {:ok, [{:notice, msg} | acc], budget}}
      {:depth_exceeded, msg} -> {:cont, {:ok, [{:notice, msg} | acc], budget}}
      {:error, _reason} -> {:halt, :error}
    end
  end

  defp normalize_tool_block(%Image{} = block, {:ok, acc, budget}) do
    case check_image(block, budget) do
      {:ok, checked, next} -> {:cont, {:ok, [checked | acc], next}}
      {:omitted, msg} -> {:cont, {:ok, [{:notice, msg} | acc], budget}}
      {:bad_signature, msg} -> {:cont, {:ok, [{:notice, msg} | acc], budget}}
      {:error, _reason} -> {:halt, :error}
    end
  end

  defp normalize_tool_block(%FileRef{} = block, {:ok, acc, budget}) do
    case check_file_ref(block) do
      {:ok, checked} -> {:cont, {:ok, [checked | acc], budget}}
      {:credentials, msg} -> {:cont, {:ok, [{:notice, msg} | acc], budget}}
      {:error, _reason} -> {:halt, :error}
    end
  end

  defp normalize_tool_block(_other, _acc), do: {:halt, :error}

  # Reserve space for omission notices first so total text (prose + notices) stays
  # strictly <= max_result_bytes, block count stays <= @max_blocks, tail output is
  # preserved on single-pass head+tail cuts, an overflow marker is always emitted
  # when text is cut, and re-running normalize_tool_blocks/1 is strictly idempotent.
  defp apply_tool_text_budget(staged) do
    {notice_bytes, text_bytes} =
      Enum.reduce(staged, {0, 0}, fn
        {:notice, msg}, {nb, tb} -> {nb + byte_size(msg), tb}
        {:text, text}, {nb, tb} -> {nb, tb + byte_size(text)}
        _other, acc -> acc
      end)

    text_cap = max(0, Message.max_result_bytes() - notice_bytes)

    if text_bytes <= text_cap do
      Enum.map(staged, &unwrap_staged_block/1)
    else
      keep_budget = max(0, text_cap - byte_size(@text_cut_suffix))
      {blocks, _left} = Enum.reduce(staged, {[], keep_budget}, &finalize_overflow_block/2)
      Enum.reverse(blocks)
    end
  end

  defp unwrap_staged_block({:notice, msg}), do: %Text{text: msg}
  defp unwrap_staged_block({:text, text}), do: %Text{text: text}
  defp unwrap_staged_block(block), do: block

  defp finalize_overflow_block({:notice, msg}, {acc, left}),
    do: {[%Text{text: msg} | acc], left}

  defp finalize_overflow_block({:text, ""}, {acc, left}),
    do: {[%Text{text: ""} | acc], left}

  defp finalize_overflow_block({:text, _text}, {acc, :done}),
    do: {acc, :done}

  defp finalize_overflow_block({:text, text}, {acc, left}) when byte_size(text) <= left,
    do: {[%Text{text: text} | acc], left - byte_size(text)}

  defp finalize_overflow_block({:text, text}, {acc, left}) do
    trimmed = head_tail_slice(text, left) <> @text_cut_suffix
    {[%Text{text: trimmed} | acc], :done}
  end

  defp finalize_overflow_block(block, {acc, left}), do: {[block | acc], left}

  defp head_tail_slice(_text, budget) when budget <= 0, do: ""

  defp head_tail_slice(text, budget) when byte_size(text) <= budget, do: text

  defp head_tail_slice(text, budget) do
    marker_bytes = byte_size(@cut_marker)

    if budget <= marker_bytes + 1 do
      text |> binary_part(0, budget) |> String.replace_invalid("")
    else
      total = byte_size(text)
      room = budget - marker_bytes
      head_room = div(room, 2)
      tail_room = room - head_room
      head = text |> binary_part(0, head_room) |> String.replace_invalid("")
      tail = text |> binary_part(total - tail_room, tail_room) |> String.replace_invalid("")
      IO.iodata_to_binary([head, @cut_marker, tail])
    end
  end

  defp check_data(%Data{data: data, content_type: ct, id: id, revision: rev}, budget) do
    with true <- valid_mime?(ct),
         true <- optional_meta?(id),
         true <- optional_meta?(rev),
         false <- optional_credentials?(id),
         false <- optional_credentials?(rev) do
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
        classify_invalid_json(data, ct, id, rev)

      true ->
        encode_and_budget_data(data, ct, id, rev, budget)
    end
  end

  defp classify_invalid_json(data, ct, id, rev) do
    if json_types_only?(data) do
      {:depth_exceeded,
       omission_notice(
         "data",
         ct,
         [id: id, revision: rev],
         "nesting exceeds #{@max_data_depth} levels"
       )}
    else
      {:error, :invalid_content}
    end
  end

  defp json_types_only?(nil), do: true
  defp json_types_only?(v) when is_boolean(v) or is_integer(v) or is_float(v), do: true
  defp json_types_only?(v) when is_binary(v), do: String.valid?(v)
  defp json_types_only?(v) when is_list(v), do: Enum.all?(v, &json_types_only?/1)
  defp json_types_only?(%_{}), do: false

  defp json_types_only?(v) when is_map(v),
    do:
      Enum.all?(v, fn {k, val} -> is_binary(k) and String.valid?(k) and json_types_only?(val) end)

  defp json_types_only?(_other), do: false

  defp encode_and_budget_data(data, ct, id, rev, budget) do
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
         %{budget | data_bytes: budget.data_bytes + bytes}, bytes}

      :error ->
        {:error, :invalid_content}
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
         false <- optional_credentials?(id),
         false <- optional_credentials?(rev) do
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
        if matches_image_signature?(ct, raw) do
          verify_image_budget(ct, data, byte_size(raw), size, id, rev, alt, budget)
        else
          {:bad_signature,
           omission_notice(
             "image",
             ct,
             [id: id, revision: rev],
             "image bytes do not match declared #{ct}"
           )}
        end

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
      if suspicious_credentials?(id) or optional_credentials?(rev) or optional_credentials?(name) do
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

  defp optional_credentials?(nil), do: false
  defp optional_credentials?(s) when is_binary(s), do: suspicious_credentials?(s)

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
