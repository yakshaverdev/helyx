defmodule Helyx.Provider.OpenAI.Messages do
  @moduledoc false
  # Encodes `Helyx.Context` messages into OpenAI Chat Completions wire maps.
  #
  # One unified newest-first planner allocates shared per-request budgets
  # (inline + resolved images, resolver calls, and resolved text/data bytes) so
  # the newest screenshots and file references always win, deduplicates by
  # `{id, revision}` or content hash, caches every resolution outcome, and emits
  # messages in chronological order with explicit omission notices.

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

  @ephemeral_cache %{type: "ephemeral"}

  @spec encode(Helyx.Context.t(), keyword()) :: [map()]
  def encode(
        %Helyx.Context{system: system, ephemeral: ephemeral, messages: messages} = context,
        opts \\ []
      ) do
    cache_control? = Keyword.get(opts, :cache_control?, false)
    system_message = encode_system(context, system, cache_control?)
    parts_plan = plan_newest_first(messages, opts)
    encoded = encode_messages(Enum.with_index(messages), parts_plan, [])

    encoded =
      if cache_control?,
        do: mark_last_conversation_message(encoded),
        else: encoded

    trailing =
      case Helyx.Context.render_ephemeral(ephemeral) do
        nil -> []
        reminder -> [%{role: "user", content: reminder}]
      end

    system_message ++ encoded ++ trailing
  end

  @doc false
  # Encodes JSON with deterministically sorted object keys so tool schemas,
  # replayed tool arguments, and request prefixes stay byte-identical across
  # turns and VM restarts.
  @spec canonical_json!(term()) :: String.t()
  def canonical_json!(term) do
    term
    |> JSON.encode_to_iodata!(&canonical_encoder/2)
    |> IO.iodata_to_binary()
  end

  defp canonical_encoder(map, encoder) when is_map(map) and not is_struct(map) do
    pairs =
      map
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(&elem(&1, 0))

    entries =
      Enum.map(pairs, fn {k, v} ->
        [JSON.encode_to_iodata!(k), ?:, encoder.(v, encoder)]
      end)

    [?{, Enum.intersperse(entries, ?,), ?}]
  end

  defp canonical_encoder(other, encoder), do: JSON.protocol_encode(other, encoder)

  defp encode_system(context, _system, false) do
    case Helyx.Context.system_text(context) do
      nil -> []
      text -> [%{role: "system", content: text}]
    end
  end

  defp encode_system(_context, system, true) do
    case Enum.reject(system, &(&1 == "")) do
      [] -> []
      blocks -> [%{role: "system", content: system_parts(blocks)}]
    end
  end

  defp system_parts([single]),
    do: [%{type: "text", text: single, cache_control: @ephemeral_cache}]

  defp system_parts(many) do
    last_idx = length(many) - 1

    many
    |> Enum.with_index()
    |> Enum.map(fn {text, idx} ->
      base = %{type: "text", text: text}

      if idx == 0 or idx == last_idx,
        do: Map.put(base, :cache_control, @ephemeral_cache),
        else: base
    end)
  end

  defp mark_last_conversation_message(messages) do
    messages
    |> Enum.reverse()
    |> mark_first_cacheable([])
  end

  defp mark_first_cacheable([], acc), do: acc

  defp mark_first_cacheable([msg | rest], acc) do
    case attach_cache_control(msg) do
      {:ok, marked} -> Enum.reverse(rest, [marked | acc])
      :skip -> mark_first_cacheable(rest, [msg | acc])
    end
  end

  defp attach_cache_control(%{role: role, content: text} = msg)
       when role in ["user", "assistant", "tool"] and is_binary(text) do
    if String.trim(text) != "",
      do: {:ok, %{msg | content: [%{type: "text", text: text, cache_control: @ephemeral_cache}]}},
      else: :skip
  end

  defp attach_cache_control(%{role: role, content: parts} = msg)
       when role in ["user", "assistant", "tool"] and is_list(parts) do
    case mark_last_text_part(Enum.reverse(parts), []) do
      {:ok, marked_parts} -> {:ok, %{msg | content: marked_parts}}
      :skip -> :skip
    end
  end

  defp attach_cache_control(_msg), do: :skip

  defp mark_last_text_part([], _acc), do: :skip

  defp mark_last_text_part([%{type: "text", text: text} = part | rest], acc)
       when is_binary(text) do
    if String.trim(text) != "",
      do: {:ok, Enum.reverse(rest, [Map.put(part, :cache_control, @ephemeral_cache) | acc])},
      else: mark_last_text_part(rest, [part | acc])
  end

  defp mark_last_text_part([part | rest], acc), do: mark_last_text_part(rest, [part | acc])

  # Unified newest-first pass over all `%Image{}` and `%FileRef{}` blocks.
  defp plan_newest_first(messages, opts) do
    init = %{
      supports_images?: Keyword.get(opts, :supports_images?, true),
      resolver: Keyword.get(opts, :content_resolver),
      resolver_ctx: Keyword.get(opts, :resolver_ctx, %{}),
      parts: %{},
      seen_image_keys: MapSet.new(),
      images_used: 0,
      image_bytes_used: 0,
      resolved_cache: %{},
      resolver_calls: 0,
      resolved_bytes_used: 0
    }

    messages
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce(init, fn {%Message{content: content}, msg_idx}, acc ->
      content
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.reduce(acc, &plan_block(&1, msg_idx, &2))
    end)
    |> Map.fetch!(:parts)
  end

  defp plan_block({%Image{} = img, block_idx}, msg_idx, state),
    do: plan_inline_image(img, {msg_idx, block_idx}, state)

  defp plan_block({%FileRef{} = ref, block_idx}, msg_idx, state),
    do: plan_file_ref(ref, {msg_idx, block_idx}, state)

  defp plan_block(_other, _msg_idx, state), do: state

  defp plan_inline_image(
         %Image{content_type: ct, data: b64, size: size, id: id, revision: rev},
         slot,
         %{supports_images?: false} = state
       ) do
    bytes = size || div(byte_size(b64) * 3, 4)

    put_part(
      state,
      slot,
      text_omission(
        "image",
        ct,
        [id: id, revision: rev],
        "#{bytes} bytes; provider does not support image input"
      )
    )
  end

  defp plan_inline_image(
         %Image{content_type: ct, data: b64, size: size, id: id, revision: rev},
         slot,
         state
       ) do
    bytes = size || div(byte_size(b64) * 3, 4)
    key = image_dedup_key(id, rev, b64)

    cond do
      MapSet.member?(state.seen_image_keys, key) ->
        put_part(state, slot, %{type: "text", text: duplicate_image_notice(id, ct, rev)})

      fits_image_budget?(state, bytes) ->
        state
        |> put_part(slot, %{type: "image_url", image_url: %{url: "data:#{ct};base64,#{b64}"}})
        |> consume_image_budget(key, bytes)

      true ->
        put_part(
          state,
          slot,
          text_omission(
            "image",
            ct,
            [id: id, revision: rev],
            "#{bytes} bytes; request image budget exceeded"
          )
        )
    end
  end

  defp plan_file_ref(%FileRef{id: id, content_type: ct, revision: rev} = ref, slot, state) do
    ref_key = {id, rev}

    cond do
      Content.suspicious_credentials?(id) ->
        put_part(state, slot, %{
          type: "text",
          text: "[omitted file_ref: reference rejected because it may contain credentials]"
        })

      Map.has_key?(state.resolved_cache, ref_key) ->
        put_part(state, slot, cached_ref_part(ref, Map.fetch!(state.resolved_cache, ref_key)))

      not is_function(state.resolver, 2) ->
        put_part(state, slot, %{type: "text", text: Content.render_block(ref)})

      not state.supports_images? and String.starts_with?(ct, "image/") ->
        omit_and_cache(state, slot, ref, ref_key, "provider does not support image input")

      state.resolver_calls >= @max_resolver_calls ->
        omit_and_cache(state, slot, ref, ref_key, "request reference resolution limit exceeded")

      true ->
        resolve_file_ref(state, slot, ref, ref_key)
    end
  end

  defp resolve_file_ref(state, slot, ref, ref_key) do
    state = %{state | resolver_calls: state.resolver_calls + 1}

    result =
      try do
        state.resolver.(ref, state.resolver_ctx)
      catch
        _kind, _reason -> {:error, :failed}
      end

    apply_resolved(state, slot, ref, ref_key, result)
  end

  defp apply_resolved(state, slot, ref, ref_key, {:ok, {:image, mime, b64}})
       when is_binary(mime) and is_binary(b64) do
    if state.supports_images? do
      apply_resolved_image(state, slot, ref, ref_key, mime, b64)
    else
      omit_and_cache(state, slot, ref, ref_key, "provider does not support image input")
    end
  end

  defp apply_resolved(state, slot, ref, ref_key, {:ok, {:data, data}}) do
    case Content.decode_user_block(%{
           "type" => "data",
           "content_type" => ref.content_type,
           "data" => data,
           "id" => ref.id,
           "revision" => ref.revision
         }) do
      {:ok, %Data{} = block} ->
        apply_resolved_text_budget(state, slot, ref, ref_key, Content.render_block(block))

      {:error, :text_too_large} ->
        omit_and_cache(
          state,
          slot,
          ref,
          ref_key,
          "payload exceeds #{Content.max_data_bytes()} byte limit"
        )

      {:error, _} ->
        omit_and_cache(state, slot, ref, ref_key, "resolved data payload is invalid")
    end
  end

  defp apply_resolved(state, slot, ref, ref_key, {:ok, {:text, text}}) when is_binary(text) do
    rendered = Content.render_block(ref) <> "\n" <> Message.cut_result(text)
    apply_resolved_text_budget(state, slot, ref, ref_key, rendered)
  end

  defp apply_resolved(state, slot, ref, ref_key, {:error, reason}),
    do: omit_and_cache(state, slot, ref, ref_key, safe_resolver_error(reason))

  defp apply_resolved(state, slot, ref, ref_key, _other),
    do: omit_and_cache(state, slot, ref, ref_key, "could not resolve reference")

  defp apply_resolved_image(state, slot, ref, ref_key, mime, b64) do
    case Content.decode_user_block(%{
           "type" => "image",
           "content_type" => mime,
           "data" => b64,
           "id" => ref.id,
           "revision" => ref.revision
         }) do
      {:ok, %Image{} = img} ->
        place_resolved_image(state, slot, ref, ref_key, img)

      {:error, :text_too_large} ->
        omit_and_cache(
          state,
          slot,
          ref,
          ref_key,
          "payload exceeds #{Content.max_image_bytes()} byte limit"
        )

      {:error, _} ->
        omit_and_cache(
          state,
          slot,
          ref,
          ref_key,
          "resolved image payload is invalid or unsupported"
        )
    end
  end

  defp place_resolved_image(state, slot, ref, ref_key, %Image{} = img) do
    img_key = image_dedup_key(img.id, img.revision, img.data)
    bytes = img.size || div(byte_size(img.data) * 3, 4)

    cond do
      MapSet.member?(state.seen_image_keys, img_key) ->
        state
        |> put_part(slot, cached_ref_part(ref, :inlined))
        |> cache_ref(ref_key, :inlined)

      fits_image_budget?(state, bytes) ->
        part = %{
          type: "image_url",
          image_url: %{url: "data:#{img.content_type};base64,#{img.data}"}
        }

        state
        |> put_part(slot, part)
        |> cache_ref(ref_key, :inlined)
        |> consume_image_budget(img_key, bytes)

      true ->
        omit_and_cache(state, slot, ref, ref_key, "#{bytes} bytes; request image budget exceeded")
    end
  end

  defp apply_resolved_text_budget(state, slot, ref, ref_key, rendered) do
    bytes = byte_size(rendered)

    if state.resolved_bytes_used + bytes > @max_request_resolved_bytes do
      omit_and_cache(state, slot, ref, ref_key, "request resolved content budget exceeded")
    else
      state
      |> put_part(slot, %{type: "text", text: rendered})
      |> cache_ref(ref_key, :inlined)
      |> Map.put(:resolved_bytes_used, state.resolved_bytes_used + bytes)
    end
  end

  defp fits_image_budget?(state, bytes),
    do:
      state.images_used < @max_request_images and
        state.image_bytes_used + bytes <= @max_request_image_bytes

  defp consume_image_budget(state, key, bytes) do
    %{
      state
      | seen_image_keys: MapSet.put(state.seen_image_keys, key),
        images_used: state.images_used + 1,
        image_bytes_used: state.image_bytes_used + bytes
    }
  end

  defp image_dedup_key(id, rev, _b64) when is_binary(id) and is_binary(rev),
    do: {:image_rev, id, rev}

  defp image_dedup_key(_id, _rev, b64),
    do: {:image_hash, :crypto.hash(:sha256, b64)}

  defp duplicate_image_notice(id, ct, rev) do
    label = if is_binary(id), do: " #{id}", else: ""
    rev_part = if is_binary(rev), do: ", revision=#{rev}", else: ""
    "[image#{label} (#{ct}#{rev_part}): already included in conversation]"
  end

  defp cached_ref_part(%FileRef{id: id, content_type: ct, revision: rev}, :inlined) do
    rev_part = if is_binary(rev), do: ", revision=#{rev}", else: ""
    %{type: "text", text: "[file_ref #{id} (#{ct}#{rev_part}): already included in conversation]"}
  end

  defp cached_ref_part(ref, {:omitted, reason}), do: omitted_part(ref, reason)

  # Map only known atoms to fixed public messages so raw resolver diagnostics
  # (which may contain URLs or tokens) never reach the model.
  defp safe_resolver_error(:expired), do: "reference expired"
  defp safe_resolver_error(:revoked), do: "access revoked"
  defp safe_resolver_error(:not_found), do: "reference not found"
  defp safe_resolver_error(:too_large), do: "payload exceeds limit"
  defp safe_resolver_error(:unsupported), do: "content type unsupported"
  defp safe_resolver_error(:timeout), do: "resolution timed out"
  defp safe_resolver_error(_other), do: "could not resolve reference"

  defp text_omission(kind, ct, opts, reason),
    do: %{type: "text", text: Content.omission_notice(kind, ct, opts, reason)}

  defp omit_and_cache(state, slot, ref, ref_key, reason) do
    state
    |> put_part(slot, omitted_part(ref, reason))
    |> cache_ref(ref_key, {:omitted, reason})
  end

  defp omitted_part(%FileRef{id: id, content_type: ct, revision: rev}, reason) do
    %{
      type: "text",
      text: Content.omission_notice("file_ref", ct, [id: id, revision: rev], reason)
    }
  end

  defp put_part(state, slot, part), do: %{state | parts: Map.put(state.parts, slot, part)}

  defp cache_ref(state, ref_key, outcome),
    do: %{state | resolved_cache: Map.put(state.resolved_cache, ref_key, outcome)}

  # Chronological encoding pass: purely reads pre-planned parts and groups
  # contiguous `:tool_result` messages so any tool images follow the batch.
  defp encode_messages([], _plan, acc), do: Enum.reverse(acc)

  defp encode_messages([{%Message{role: :tool_result}, _} | _] = list, plan, acc) do
    {batch, rest} = Enum.split_while(list, fn {msg, _} -> msg.role == :tool_result end)
    wire_batch = encode_tool_batch(batch, plan)
    encode_messages(rest, plan, Enum.reverse(wire_batch) ++ acc)
  end

  defp encode_messages([{%Message{role: :user} = msg, msg_idx} | rest], plan, acc),
    do: encode_messages(rest, plan, [encode_user(msg, msg_idx, plan) | acc])

  defp encode_messages([{%Message{role: :assistant} = msg, _msg_idx} | rest], plan, acc),
    do: encode_messages(rest, plan, [encode_assistant(msg) | acc])

  defp encode_user(%Message{content: content}, msg_idx, plan) do
    if Enum.all?(content, &match?(%Text{}, &1)) do
      %{role: "user", content: join_text_blocks(content)}
    else
      %{role: "user", content: content |> encode_parts(msg_idx, plan) |> collapse_parts()}
    end
  end

  defp encode_tool_batch(batch, plan) do
    {tool_wires, images} =
      Enum.reduce(batch, {[], []}, fn {msg, msg_idx}, {wires, imgs} ->
        {wire, msg_imgs} = encode_tool_result(msg, msg_idx, plan)
        {[wire | wires], imgs ++ msg_imgs}
      end)

    wires = Enum.reverse(tool_wires)

    if images == [] do
      wires
    else
      note = %{type: "text", text: "Attached image(s) returned by the preceding tool call(s):"}
      wires ++ [%{role: "user", content: [note | images]}]
    end
  end

  defp encode_tool_result(%Message{content: content} = msg, msg_idx, plan) do
    if Enum.all?(content, &match?(%Text{}, &1)) do
      {%{role: "tool", tool_call_id: msg.tool_call_id, content: join_text_blocks(content)}, []}
    else
      parts = encode_parts(content, msg_idx, plan)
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

      {%{role: "tool", tool_call_id: msg.tool_call_id, content: text}, image_parts}
    end
  end

  defp join_text_blocks([%Text{text: text}]), do: text
  defp join_text_blocks(blocks), do: Content.render_blocks(blocks)

  defp encode_parts(blocks, msg_idx, plan) do
    blocks
    |> Enum.with_index()
    |> Enum.map(fn {block, block_idx} -> encode_block(block, {msg_idx, block_idx}, plan) end)
  end

  defp collapse_parts(parts) do
    if Enum.all?(parts, &(&1.type == "text")) do
      parts |> Enum.map(& &1.text) |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
    else
      Enum.reject(parts, &(&1.type == "text" and &1.text == ""))
    end
  end

  defp encode_block(%Text{text: text}, _slot, _plan), do: %{type: "text", text: text}

  defp encode_block(%Data{} = block, _slot, _plan),
    do: %{type: "text", text: Content.render_block(block)}

  defp encode_block(%Image{}, slot, plan), do: Map.fetch!(plan, slot)
  defp encode_block(%FileRef{}, slot, plan), do: Map.fetch!(plan, slot)

  defp encode_block(other, _slot, _plan),
    do: %{type: "text", text: Content.render_block(other)}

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
      function: %{name: call.name, arguments: canonical_json!(call.arguments)}
    }
  end
end
