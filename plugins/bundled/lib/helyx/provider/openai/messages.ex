defmodule Helyx.Provider.OpenAI.Messages do
  @moduledoc false
  # Encodes `Helyx.Context` messages into OpenAI Chat Completions wire maps,
  # handling structured `Data`, inline `Image`, and `FileRef` resolution with
  # newest-first per-request image budgets, content-hash/revision deduplication,
  # bounded cached resolution, and explicit omission notices.

  alias Helyx.Message
  alias Helyx.Message.{Content, Data, FileRef, Image, Text, Thinking, ToolCall}

  @max_request_images 8
  @max_request_image_bytes 4 * 1_048_576
  @max_resolver_calls 16
  @max_request_resolved_bytes 262_144

  @type resolver :: (FileRef.t(), map() -> {:ok, resolved()} | {:error, term()})
  @type resolved ::
          {:image, String.t(), String.t()}
          | {:data, term()}
          | {:text, String.t()}

  @spec encode(Helyx.Context.t(), keyword()) :: [map()]
  def encode(%Helyx.Context{system: system, messages: messages}, opts \\ []) do
    system_message = if system, do: [%{role: "system", content: system}], else: []
    supports_images? = Keyword.get(opts, :supports_images?, true)
    plan = plan_inline_images(messages, supports_images?)

    state = %{
      supports_images?: supports_images?,
      resolver: Keyword.get(opts, :content_resolver),
      resolver_ctx: Keyword.get(opts, :resolver_ctx, %{}),
      image_decisions: plan.decisions,
      seen_image_keys: plan.seen_keys,
      images_used: plan.images_used,
      image_bytes_used: plan.image_bytes_used,
      resolved_cache: %{},
      resolver_calls: 0,
      resolved_bytes_used: 0
    }

    indexed = Enum.with_index(messages)
    {encoded, _state} = encode_messages(indexed, state, [])
    system_message ++ encoded
  end

  # Pre-scan inline images newest-first so the latest screenshots win the
  # request image budget and identical images are deduplicated without dropping
  # updated screenshots that share an id with a nil revision.
  defp plan_inline_images(_messages, false),
    do: %{decisions: %{}, seen_keys: MapSet.new(), images_used: 0, image_bytes_used: 0}

  defp plan_inline_images(messages, true) do
    init = %{decisions: %{}, seen_keys: MapSet.new(), images_used: 0, image_bytes_used: 0}

    messages
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce(init, fn {%Message{content: content}, msg_idx}, acc ->
      content
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.reduce(acc, &plan_inline_block(&1, msg_idx, &2))
    end)
  end

  defp plan_inline_block({%Image{} = img, block_idx}, msg_idx, acc) do
    key = image_dedup_key(img.id, img.revision, img.data)
    bytes = img.size || div(byte_size(img.data) * 3, 4)
    slot = {msg_idx, block_idx}

    cond do
      MapSet.member?(acc.seen_keys, key) ->
        %{acc | decisions: Map.put(acc.decisions, slot, :duplicate)}

      acc.images_used < @max_request_images and
          acc.image_bytes_used + bytes <= @max_request_image_bytes ->
        %{
          acc
          | decisions: Map.put(acc.decisions, slot, :inline),
            seen_keys: MapSet.put(acc.seen_keys, key),
            images_used: acc.images_used + 1,
            image_bytes_used: acc.image_bytes_used + bytes
        }

      true ->
        %{acc | decisions: Map.put(acc.decisions, slot, :budget_exceeded)}
    end
  end

  defp plan_inline_block(_other, _msg_idx, acc), do: acc

  defp image_dedup_key(id, rev, _b64) when is_binary(id) and is_binary(rev),
    do: {:image_rev, id, rev}

  defp image_dedup_key(_id, _rev, b64),
    do: {:image_hash, :crypto.hash(:sha256, b64)}

  # Group contiguous `:tool_result` messages so any tool-returned images follow
  # the entire tool batch in one `role: "user"` message (required by OpenAI Chat Completions).
  defp encode_messages([], state, acc), do: {Enum.reverse(acc), state}

  defp encode_messages([{%Message{role: :tool_result}, _} | _] = list, state, acc) do
    {batch, rest} = Enum.split_while(list, fn {msg, _} -> msg.role == :tool_result end)
    {wire_batch, state} = encode_tool_batch(batch, state)
    encode_messages(rest, state, Enum.reverse(wire_batch) ++ acc)
  end

  defp encode_messages([{%Message{role: :user} = msg, msg_idx} | rest], state, acc) do
    {wire, state} = encode_user(msg, msg_idx, state)
    encode_messages(rest, state, [wire | acc])
  end

  defp encode_messages([{%Message{role: :assistant} = msg, _msg_idx} | rest], state, acc) do
    encode_messages(rest, state, [encode_assistant(msg) | acc])
  end

  defp encode_user(%Message{content: content}, msg_idx, state) do
    if Enum.all?(content, &match?(%Text{}, &1)) do
      {%{role: "user", content: join_text_blocks(content)}, state}
    else
      {parts, state} = encode_parts(content, msg_idx, state)
      {%{role: "user", content: collapse_parts(parts)}, state}
    end
  end

  defp encode_tool_batch(batch, state) do
    {tool_wires, images, state} =
      Enum.reduce(batch, {[], [], state}, fn {msg, msg_idx}, {wires, imgs, st} ->
        {wire, msg_imgs, st} = encode_tool_result(msg, msg_idx, st)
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

  defp encode_tool_result(%Message{content: content} = msg, msg_idx, state) do
    if Enum.all?(content, &match?(%Text{}, &1)) do
      wire = %{role: "tool", tool_call_id: msg.tool_call_id, content: join_text_blocks(content)}
      {wire, [], state}
    else
      {parts, state} = encode_parts(content, msg_idx, state)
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

  defp join_text_blocks([%Text{text: text}]), do: text
  defp join_text_blocks(blocks), do: Content.render_blocks(blocks)

  defp encode_parts(blocks, msg_idx, state) do
    {parts, state} =
      blocks
      |> Enum.with_index()
      |> Enum.reduce({[], state}, fn {block, block_idx}, {acc, st} ->
        {part, st} = encode_block(block, {msg_idx, block_idx}, st)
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

  defp encode_block(%Text{text: text}, _slot, state), do: {%{type: "text", text: text}, state}

  defp encode_block(%Data{} = block, _slot, state),
    do: {%{type: "text", text: Content.render_block(block)}, state}

  defp encode_block(%Image{} = img, slot, state), do: encode_inline_image(img, slot, state)

  defp encode_block(%FileRef{} = ref, _slot, state), do: encode_file_ref(ref, state)

  defp encode_block(other, _slot, state),
    do: {%{type: "text", text: Content.render_block(other)}, state}

  defp encode_inline_image(
         %Image{content_type: ct, data: b64, size: size, id: id, revision: rev},
         slot,
         state
       ) do
    bytes = size || div(byte_size(b64) * 3, 4)

    case Map.get(state.image_decisions, slot) do
      :inline ->
        {%{type: "image_url", image_url: %{url: "data:#{ct};base64,#{b64}"}}, state}

      :duplicate ->
        {%{type: "text", text: duplicate_image_notice(id, ct, rev)}, state}

      :budget_exceeded ->
        {text_omission(
           "image",
           ct,
           [id: id, revision: rev],
           "#{bytes} bytes; request image budget exceeded"
         ), state}

      nil ->
        {text_omission(
           "image",
           ct,
           [id: id, revision: rev],
           "#{bytes} bytes; provider does not support image input"
         ), state}
    end
  end

  defp duplicate_image_notice(id, ct, rev) do
    label = if is_binary(id), do: " #{id}", else: ""
    rev_part = if is_binary(rev), do: ", revision=#{rev}", else: ""
    "[image#{label} (#{ct}#{rev_part}): already included in conversation]"
  end

  defp text_omission(kind, ct, opts, reason),
    do: %{type: "text", text: Content.omission_notice(kind, ct, opts, reason)}

  defp encode_file_ref(%FileRef{id: id, content_type: ct, revision: rev} = ref, state) do
    ref_key = {id, rev}

    cond do
      Content.suspicious_credentials?(id) ->
        {%{
           type: "text",
           text: "[omitted file_ref: reference rejected because it may contain credentials]"
         }, state}

      Map.has_key?(state.resolved_cache, ref_key) ->
        {cached_ref_part(ref, Map.fetch!(state.resolved_cache, ref_key)), state}

      not is_function(state.resolver, 2) ->
        {%{type: "text", text: Content.render_block(ref)}, state}

      not state.supports_images? and String.starts_with?(ct, "image/") ->
        omit_and_cache(ref, ref_key, "provider does not support image input", state)

      state.resolver_calls >= @max_resolver_calls ->
        omit_and_cache(ref, ref_key, "request reference resolution limit exceeded", state)

      true ->
        resolve_file_ref(ref, ref_key, state)
    end
  end

  defp cached_ref_part(%FileRef{id: id, content_type: ct, revision: rev}, :inlined) do
    rev_part = if is_binary(rev), do: ", revision=#{rev}", else: ""

    %{
      type: "text",
      text: "[file_ref #{id} (#{ct}#{rev_part}): already included earlier in conversation]"
    }
  end

  defp cached_ref_part(ref, {:omitted, reason}), do: omitted_part(ref, reason)

  defp resolve_file_ref(ref, ref_key, state) do
    state = %{state | resolver_calls: state.resolver_calls + 1}

    result =
      try do
        state.resolver.(ref, state.resolver_ctx)
      catch
        _kind, _reason -> {:error, :failed}
      end

    apply_resolved(ref, ref_key, result, state)
  end

  defp apply_resolved(ref, ref_key, {:ok, {:image, mime, b64}}, state)
       when is_binary(mime) and is_binary(b64) do
    if state.supports_images? do
      apply_resolved_image(ref, ref_key, mime, b64, state)
    else
      omit_and_cache(ref, ref_key, "provider does not support image input", state)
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
        apply_resolved_text_budget(ref, ref_key, Content.render_block(block), state)

      {:error, :text_too_large} ->
        omit_and_cache(
          ref,
          ref_key,
          "payload exceeds #{Content.max_data_bytes()} byte limit",
          state
        )

      {:error, _} ->
        omit_and_cache(ref, ref_key, "resolved data payload is invalid", state)
    end
  end

  defp apply_resolved(ref, ref_key, {:ok, {:text, text}}, state) when is_binary(text) do
    rendered = Content.render_block(ref) <> "\n" <> Message.cut_result(text)
    apply_resolved_text_budget(ref, ref_key, rendered, state)
  end

  defp apply_resolved(ref, ref_key, {:error, reason}, state),
    do: omit_and_cache(ref, ref_key, safe_resolver_error(reason), state)

  defp apply_resolved(ref, ref_key, _other, state),
    do: omit_and_cache(ref, ref_key, "could not resolve reference", state)

  defp apply_resolved_image(ref, ref_key, mime, b64, state) do
    case Content.decode_user_block(%{
           "type" => "image",
           "content_type" => mime,
           "data" => b64,
           "id" => ref.id,
           "revision" => ref.revision
         }) do
      {:ok, %Image{} = img} ->
        place_resolved_image(ref, ref_key, img, state)

      {:error, :text_too_large} ->
        omit_and_cache(
          ref,
          ref_key,
          "payload exceeds #{Content.max_image_bytes()} byte limit",
          state
        )

      {:error, _} ->
        omit_and_cache(ref, ref_key, "resolved image payload is invalid or unsupported", state)
    end
  end

  defp place_resolved_image(ref, ref_key, %Image{} = img, state) do
    img_key = image_dedup_key(img.id, img.revision, img.data)
    bytes = img.size || div(byte_size(img.data) * 3, 4)

    cond do
      MapSet.member?(state.seen_image_keys, img_key) ->
        {cached_ref_part(ref, :inlined), cache_ref(state, ref_key, :inlined)}

      state.images_used >= @max_request_images or
          state.image_bytes_used + bytes > @max_request_image_bytes ->
        omit_and_cache(ref, ref_key, "#{bytes} bytes; request image budget exceeded", state)

      true ->
        part = %{
          type: "image_url",
          image_url: %{url: "data:#{img.content_type};base64,#{img.data}"}
        }

        next =
          state
          |> cache_ref(ref_key, :inlined)
          |> Map.put(:seen_image_keys, MapSet.put(state.seen_image_keys, img_key))
          |> Map.put(:images_used, state.images_used + 1)
          |> Map.put(:image_bytes_used, state.image_bytes_used + bytes)

        {part, next}
    end
  end

  defp apply_resolved_text_budget(ref, ref_key, rendered, state) do
    bytes = byte_size(rendered)

    if state.resolved_bytes_used + bytes > @max_request_resolved_bytes do
      omit_and_cache(ref, ref_key, "request resolved content budget exceeded", state)
    else
      next =
        state
        |> cache_ref(ref_key, :inlined)
        |> Map.put(:resolved_bytes_used, state.resolved_bytes_used + bytes)

      {%{type: "text", text: rendered}, next}
    end
  end

  # Map only known atoms to fixed public messages so raw resolver diagnostics
  # (which may contain URLs or tokens) never reach the model.
  defp safe_resolver_error(:expired), do: "reference expired"
  defp safe_resolver_error(:revoked), do: "access revoked"
  defp safe_resolver_error(:not_found), do: "reference not found"
  defp safe_resolver_error(:too_large), do: "payload exceeds limit"
  defp safe_resolver_error(:unsupported), do: "content type unsupported"
  defp safe_resolver_error(:timeout), do: "resolution timed out"
  defp safe_resolver_error(_other), do: "could not resolve reference"

  defp omit_and_cache(ref, ref_key, reason, state) do
    {omitted_part(ref, reason), cache_ref(state, ref_key, {:omitted, reason})}
  end

  defp omitted_part(%FileRef{id: id, content_type: ct, revision: rev}, reason) do
    %{
      type: "text",
      text: Content.omission_notice("file_ref", ct, [id: id, revision: rev], reason)
    }
  end

  defp cache_ref(state, ref_key, outcome),
    do: %{state | resolved_cache: Map.put(state.resolved_cache, ref_key, outcome)}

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
