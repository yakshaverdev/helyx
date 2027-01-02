defmodule Helyx.Provider.OpenAI.Messages do
  @moduledoc false
  # Encodes `Helyx.Context` messages into OpenAI Chat Completions wire maps,
  # handling structured `Data`, inline `Image`, and `FileRef` resolution with
  # per-request binary budgets, repeated-reference deduplication, and explicit
  # omission notices when content cannot be sent.

  alias Helyx.Message
  alias Helyx.Message.{Content, Data, FileRef, Image, Text, Thinking, ToolCall}

  @max_request_images 8
  @max_request_image_bytes 4 * 1_048_576

  @type resolver :: (FileRef.t(), map() -> {:ok, resolved()} | {:error, term()})
  @type resolved ::
          {:image, String.t(), String.t()}
          | {:data, term()}
          | {:text, String.t()}

  @spec encode(Helyx.Context.t(), keyword()) :: [map()]
  def encode(%Helyx.Context{system: system, messages: messages}, opts \\ []) do
    system_message = if system, do: [%{role: "system", content: system}], else: []

    state = %{
      supports_images?: Keyword.get(opts, :supports_images?, true),
      resolver: Keyword.get(opts, :content_resolver),
      resolver_ctx: Keyword.get(opts, :resolver_ctx, %{}),
      seen_refs: MapSet.new(),
      images_used: 0,
      image_bytes_used: 0
    }

    {encoded, _state} = encode_messages(messages, state, [])
    system_message ++ encoded
  end

  # Group contiguous `:tool_result` messages so any tool-returned images follow
  # the entire tool batch in one `role: "user"` message (required by OpenAI Chat Completions).
  defp encode_messages([], state, acc), do: {Enum.reverse(acc), state}

  defp encode_messages([%Message{role: :tool_result} | _] = list, state, acc) do
    {batch, rest} = Enum.split_while(list, &(&1.role == :tool_result))
    {wire_batch, state} = encode_tool_batch(batch, state)
    encode_messages(rest, state, Enum.reverse(wire_batch) ++ acc)
  end

  defp encode_messages([%Message{role: :user} = msg | rest], state, acc) do
    {wire, state} = encode_user(msg, state)
    encode_messages(rest, state, [wire | acc])
  end

  defp encode_messages([%Message{role: :assistant} = msg | rest], state, acc) do
    encode_messages(rest, state, [encode_assistant(msg) | acc])
  end

  defp encode_user(%Message{content: content} = msg, state) do
    if Enum.all?(content, &match?(%Text{}, &1)) do
      {%{role: "user", content: Message.text(msg)}, state}
    else
      {parts, state} = encode_parts(content, state)
      {%{role: "user", content: collapse_parts(parts)}, state}
    end
  end

  defp encode_tool_batch(batch, state) do
    {tool_wires, images, state} =
      Enum.reduce(batch, {[], [], state}, fn msg, {wires, imgs, st} ->
        {wire, msg_imgs, st} = encode_tool_result(msg, st)
        {[wire | wires], imgs ++ msg_imgs, st}
      end)

    wires = Enum.reverse(tool_wires)

    if images == [] do
      {wires, state}
    else
      note = %{type: "text", text: "Attached image(s) returned by the preceding tool call(s):"}
      {wires ++ [%{role: "user", content: [note | images]}], state}
    end
  end

  defp encode_tool_result(%Message{content: content} = msg, state) do
    if Enum.all?(content, &match?(%Text{}, &1)) do
      wire = %{role: "tool", tool_call_id: msg.tool_call_id, content: Message.text(msg)}
      {wire, [], state}
    else
      {parts, state} = encode_parts(content, state)
      {text_parts, image_parts} = Enum.split_with(parts, &(&1.type == "text"))

      extra_note =
        case length(image_parts) do
          0 -> []
          1 -> [%{type: "text", text: "[1 image attached in following user message]"}]
          n -> [%{type: "text", text: "[#{n} images attached in following user message]"}]
        end

      text =
        (text_parts ++ extra_note)
        |> Enum.map(& &1.text)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n")

      wire = %{role: "tool", tool_call_id: msg.tool_call_id, content: text}
      {wire, image_parts, state}
    end
  end

  defp encode_parts(blocks, state) do
    {parts, state} =
      Enum.reduce(blocks, {[], state}, fn block, {acc, st} ->
        {part, st} = encode_block(block, st)
        {[part | acc], st}
      end)

    {Enum.reverse(parts), state}
  end

  defp collapse_parts(parts) do
    if Enum.all?(parts, &(&1.type == "text")) do
      parts |> Enum.map(& &1.text) |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
    else
      Enum.reject(parts, &(&1.type == "text" and &1.text == ""))
    end
  end

  defp encode_block(%Text{text: text}, state), do: {%{type: "text", text: text}, state}

  defp encode_block(%Data{} = block, state),
    do: {%{type: "text", text: Content.render_block(block)}, state}

  defp encode_block(%Image{} = img, state), do: encode_image(img, state)

  defp encode_block(%FileRef{} = ref, state), do: encode_file_ref(ref, state)

  defp encode_block(other, state),
    do: {%{type: "text", text: Content.render_block(other)}, state}

  defp encode_image(%Image{content_type: ct, data: b64, size: size, id: id, revision: rev}, state) do
    bytes = size || div(byte_size(b64) * 3, 4)
    img_key = if is_binary(id), do: {:image, id, rev}, else: nil

    cond do
      already_seen?(state, img_key) ->
        {%{type: "text", text: duplicate_image_notice(id, ct, rev)}, state}

      not state.supports_images? ->
        {text_omission(
           "image",
           ct,
           [id: id, revision: rev],
           "#{bytes} bytes; provider does not support image input"
         ), state}

      over_image_budget?(state, bytes) ->
        {text_omission(
           "image",
           ct,
           [id: id, revision: rev],
           "#{bytes} bytes; request image budget exceeded"
         ), state}

      true ->
        inline_image_part(ct, b64, bytes, img_key, state)
    end
  end

  defp already_seen?(_state, nil), do: false
  defp already_seen?(state, key), do: MapSet.member?(state.seen_refs, key)

  defp over_image_budget?(state, bytes),
    do:
      state.images_used >= @max_request_images or
        state.image_bytes_used + bytes > @max_request_image_bytes

  defp duplicate_image_notice(id, ct, rev) do
    rev_part = if is_binary(rev), do: ", revision=#{rev}", else: ""
    "[image #{id} (#{ct}#{rev_part}): already included earlier in conversation]"
  end

  defp text_omission(kind, ct, opts, reason),
    do: %{type: "text", text: Content.omission_notice(kind, ct, opts, reason)}

  defp inline_image_part(ct, b64, bytes, img_key, state) do
    part = %{type: "image_url", image_url: %{url: "data:#{ct};base64,#{b64}"}}
    seen = if img_key, do: MapSet.put(state.seen_refs, img_key), else: state.seen_refs

    {part,
     %{
       state
       | images_used: state.images_used + 1,
         image_bytes_used: state.image_bytes_used + bytes,
         seen_refs: seen
     }}
  end

  defp encode_file_ref(%FileRef{id: id, content_type: ct, revision: rev} = ref, state) do
    ref_key = {id, rev}

    cond do
      Content.suspicious_credentials?(id) ->
        {%{
           type: "text",
           text: "[omitted file_ref: reference rejected because it may contain credentials]"
         }, state}

      MapSet.member?(state.seen_refs, ref_key) ->
        rev_part = if is_binary(rev), do: ", revision=#{rev}", else: ""

        {%{
           type: "text",
           text: "[file_ref #{id} (#{ct}#{rev_part}): already included earlier in conversation]"
         }, state}

      is_function(state.resolver, 2) ->
        resolve_file_ref(ref, ref_key, state)

      true ->
        {%{type: "text", text: Content.render_block(ref)}, state}
    end
  end

  defp resolve_file_ref(ref, ref_key, state) do
    result =
      try do
        state.resolver.(ref, state.resolver_ctx)
      catch
        _kind, _reason -> {:error, "resolver failed"}
      end

    apply_resolved(ref, ref_key, result, state)
  end

  defp apply_resolved(ref, ref_key, {:ok, {:image, mime, b64}}, state)
       when is_binary(mime) and is_binary(b64) do
    case Content.decode_user_block(%{
           "type" => "image",
           "content_type" => mime,
           "data" => b64,
           "id" => ref.id,
           "revision" => ref.revision
         }) do
      {:ok, %Image{} = img} ->
        {part, next} = encode_image(img, state)
        next = if part.type == "image_url", do: mark_seen(next, ref_key), else: next
        {part, next}

      {:error, :text_too_large} ->
        omitted_ref(ref, "payload exceeds #{Content.max_image_bytes()} byte limit", state)

      {:error, _} ->
        omitted_ref(ref, "resolved image payload is invalid or unsupported", state)
    end
  end

  defp apply_resolved(ref, ref_key, {:ok, {:data, data}}, state) do
    case Content.decode_user_block(%{
           "type" => "data",
           "content_type" => ref.content_type,
           "data" => data,
           "id" => ref.id,
           "revision" => ref.revision
         }) do
      {:ok, %Data{} = block} ->
        {%{type: "text", text: Content.render_block(block)}, mark_seen(state, ref_key)}

      {:error, :text_too_large} ->
        omitted_ref(ref, "payload exceeds #{Content.max_data_bytes()} byte limit", state)

      {:error, _} ->
        omitted_ref(ref, "resolved data payload is invalid", state)
    end
  end

  defp apply_resolved(ref, ref_key, {:ok, {:text, text}}, state) when is_binary(text) do
    header = Content.render_block(ref)
    {%{type: "text", text: header <> "\n" <> Message.cut_result(text)}, mark_seen(state, ref_key)}
  end

  defp apply_resolved(ref, _ref_key, {:error, :expired}, state),
    do: omitted_ref(ref, "reference expired", state)

  defp apply_resolved(ref, _ref_key, {:error, :revoked}, state),
    do: omitted_ref(ref, "access revoked", state)

  defp apply_resolved(ref, _ref_key, {:error, :not_found}, state),
    do: omitted_ref(ref, "reference not found", state)

  defp apply_resolved(ref, _ref_key, {:error, :too_large}, state),
    do: omitted_ref(ref, "payload exceeds limit", state)

  defp apply_resolved(ref, _ref_key, {:error, :unsupported}, state),
    do: omitted_ref(ref, "content type unsupported", state)

  defp apply_resolved(ref, _ref_key, {:error, reason}, state) when is_binary(reason),
    do: omitted_ref(ref, reason, state)

  defp apply_resolved(ref, _ref_key, _other, state),
    do: omitted_ref(ref, "could not resolve reference", state)

  defp omitted_ref(%FileRef{id: id, content_type: ct, revision: rev}, reason, state) do
    msg = Content.omission_notice("file_ref", ct, [id: id, revision: rev], reason)
    {%{type: "text", text: msg}, state}
  end

  defp mark_seen(state, ref_key), do: %{state | seen_refs: MapSet.put(state.seen_refs, ref_key)}

  # Replay thinking as `reasoning_content` for thinking models (e.g. Kimi) across tool-call turns.
  defp encode_assistant(%Message{role: :assistant} = message) do
    %{role: "assistant", content: Message.text(message)}
    |> put_reasoning(message)
    |> put_tool_calls(message)
  end

  defp put_reasoning(wire, message) do
    case for %Thinking{thinking: thinking} <- message.content, into: "", do: thinking do
      "" -> wire
      reasoning -> Map.put(wire, :reasoning_content, reasoning)
    end
  end

  defp put_tool_calls(wire, message) do
    case for %ToolCall{} = call <- message.content, do: wire_call(call) do
      [] -> wire
      calls -> Map.put(wire, :tool_calls, calls)
    end
  end

  defp wire_call(call) do
    %{
      id: call.id,
      type: "function",
      function: %{name: call.name, arguments: JSON.encode!(call.arguments)}
    }
  end
end
