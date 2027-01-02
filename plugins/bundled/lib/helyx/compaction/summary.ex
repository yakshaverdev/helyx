defmodule Helyx.Compaction.Summary do
  @keep_tokens 20_000
  @reserve_tokens 16_384
  @max_result_bytes 2_000

  @moduledoc """
  Compaction plugin that summarizes older transcript messages.

  Each build prepends the stored summary (`opts[:summary]`) before the first
  kept message (or all messages if ModelContext dropped that message). With
  `:auto`, triggers when estimated tokens exceed the context window minus
  #{@reserve_tokens} (clamped to the window); with `:manual`, summarizes
  immediately.
  """

  @behaviour Helyx.Compaction

  @unknown_window "no summary: the context window of the model is unknown; " <>
                    "set it in the :models config of :helyx_plugins"

  alias Helyx.{Context, Message, ModelRef}
  alias Helyx.Session.Totals

  @system "You write the summary of a conversation between a user and a coding agent. " <>
            "The agent continues the work from your summary alone, without the messages. " <>
            "Do not continue the conversation and do not answer it. Write only the summary."

  @sections """
  Use these sections, in this order:

  ## Goal
  ## Constraints and preferences
  ## Progress
  ### Done
  ### In progress
  ### Blocked
  ## Key decisions
  ## Next steps
  ## Critical context

  Keep exact names, values, paths, and error texts that the work needs. Be brief.
  """

  @impl true
  def compact(context, opts) do
    summary = opts[:summary]
    sent = with_summary(context, summary)

    case opts[:trigger] do
      nil -> sent
      trigger -> triggered(trigger, context, sent, summary, opts)
    end
  end

  defp triggered(trigger, context, sent, summary, opts) do
    tokens = estimate(context, sent, summary)

    case {trigger, window(context.messages, opts[:model], opts[:core])} do
      {:manual, nil} -> {:error, @unknown_window}
      {:auto, nil} -> sent
      {:auto, window} when tokens <= window - min(@reserve_tokens, window) -> sent
      _over_or_manual -> plan(context.messages, sent, summary, tokens, opts)
    end
  end

  defp with_summary(context, nil), do: context

  defp with_summary(context, summary) do
    framed =
      "The earlier part of this conversation was compacted into this summary:\n\n" <>
        "<summary>\n#{summary.text}\n</summary>"

    {before, kept} = Enum.split(context.messages, start(context.messages, summary))

    # Preserve synthetic ModelContext-injected messages (`id == nil`) after the summary.
    added = Enum.filter(before, &is_nil(&1.id))
    %{context | messages: [Message.user(framed) | added ++ kept]}
  end

  defp start(messages, summary),
    do: length(messages) - length(Helyx.Summary.kept(messages, summary))

  defp plan(messages, sent, summary, tokens, opts) do
    start = start(messages, summary)

    case cut(messages, start) do
      nil ->
        sent

      cut ->
        span = Enum.slice(messages, start, cut - start)
        prompt = Message.user(prompt(span, summary, opts))

        {:summarize,
         %Helyx.Summary.Plan{
           context: %Context{system: [@system], messages: [prompt]},
           first_kept_id: Enum.at(messages, cut).id,
           tokens_before: tokens
         }}
    end
  end

  defp cut(messages, start) do
    # Count only unsummarized messages from `start` onward; `keep_from` counts down from the tail index.
    sizes = messages |> Enum.drop(start) |> Enum.map(&div(Message.bytes(&1), 4))

    with from when from != nil <- keep_from(Enum.reverse(sizes), length(messages) - 1, 0) do
      cuts =
        for {%Message{role: role, id: id}, index} <- Enum.with_index(messages),
            index > start and role in [:user, :assistant] and is_binary(id),
            do: index

      Enum.find(cuts, &(&1 >= from)) || List.last(cuts)
    end
  end

  defp keep_from([], _index, _sum), do: nil

  defp keep_from([size | rest], index, sum) do
    if sum + size >= @keep_tokens, do: index, else: keep_from(rest, index - 1, sum + size)
  end

  defp prompt(span, summary, opts) do
    previous =
      if summary,
        do:
          "\n<previous-summary>\n#{summary.text}\n</previous-summary>\n\n" <>
            "Update the previous summary with the new messages above. Keep what still holds, " <>
            "and move work that is now done to Done.\n",
        else: "\nSummarize the conversation above.\n"

    instructions =
      case opts[:instructions] do
        "" -> ""
        text -> "\nThe user asks: #{text}\n"
      end

    "<conversation>\n" <>
      Enum.map_join(span, "\n\n", &serialize/1) <>
      "\n</conversation>\n" <> previous <> instructions <> "\n" <> @sections
  end

  defp serialize(%Message{role: :tool_result, content: content}) do
    {parts, _budget} =
      Enum.reduce(
        content,
        {[], %{text_left: @max_result_bytes, data_left: @max_result_bytes}},
        &serialize_result_block/2
      )

    rendered =
      parts
      |> Enum.reverse()
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    "[Tool result]: " <> rendered
  end

  defp serialize(%Message{role: role, content: content}) do
    label = if role == :user, do: "[User]", else: "[Assistant]"
    Enum.map_join(content, "\n", &block(label, &1))
  end

  defp serialize_result_block(%Message.Text{text: text}, {acc, %{text_left: left} = budget}) do
    cond do
      text == "" ->
        {acc, budget}

      left <= 0 ->
        {acc, budget}

      byte_size(text) <= left ->
        {[text | acc], %{budget | text_left: left - byte_size(text)}}

      true ->
        {[Helyx.Text.cap(text, left, :head) | acc], %{budget | text_left: 0}}
    end
  end

  defp serialize_result_block(%Message.Data{} = block, {acc, %{data_left: left} = budget}) do
    {rendered, used} = render_bounded_data(block, left)
    {[rendered | acc], %{budget | data_left: max(0, left - used)}}
  end

  defp serialize_result_block(other, {acc, budget}),
    do: {[Message.Content.render_block(other) | acc], budget}

  defp block(label, %Message.Text{text: text}), do: "#{label}: #{text}"
  defp block(_label, %Message.Thinking{thinking: text}), do: "[Assistant thinking]: #{text}"

  defp block(_label, %Message.ToolCall{name: name, arguments: args}),
    do: "[Assistant tool call]: #{name} #{JSON.encode!(args)}"

  defp block(label, %Message.Data{} = block) do
    {rendered, _used} = render_bounded_data(block, @max_result_bytes)
    "#{label}: #{rendered}"
  end

  defp block(label, other), do: "#{label}: #{Message.Content.render_block(other)}"

  defp render_bounded_data(
         %Message.Data{data: data, content_type: ct, id: id, revision: rev} = d,
         limit
       ) do
    rendered = Message.Content.render_block(d)

    if byte_size(rendered) <= limit do
      {rendered, byte_size(rendered)}
    else
      json_bytes = byte_size(JSON.encode!(data))

      notice =
        Message.Content.omission_notice(
          "data",
          ct,
          [id: id, revision: rev],
          "#{json_bytes} bytes exceeds compaction summary limit"
        )

      {notice, 0}
    end
  end

  # With a summary present, stored message usages reflect pre-compaction context, so estimate from `sent`.
  defp estimate(context, sent, nil) do
    case Totals.of(context.messages) do
      {_totals, nil} ->
        size(sent)

      {_totals, %{tokens: tokens, bytes: bytes}} ->
        ephemeral_bytes = Enum.sum_by(sent.ephemeral, &byte_size/1)
        tokens + div(bytes + ephemeral_bytes, 4)
    end
  end

  defp estimate(_context, sent, _summary), do: size(sent)

  defp size(%Context{system: system, ephemeral: ephemeral, messages: messages}) do
    system_bytes = Enum.sum_by(system, &byte_size/1)
    ephemeral_bytes = Enum.sum_by(ephemeral, &byte_size/1)
    div(system_bytes + ephemeral_bytes + Enum.sum_by(messages, &Message.bytes/1), 4)
  end

  defp window(messages, %ModelRef{} = model, core) do
    ref = ModelRef.to_string(model)

    Enum.find_value(Enum.reverse(messages), fn
      %Message{model: ^ref, usage: %Helyx.Usage{context_window: window}} -> window
      _message -> nil
    end) || catalog_window(model, core)
  end

  defp catalog_window(model, core) do
    case Helyx.ModelInfo.lookup_for(core, model.provider, nil, model.model) do
      {:ok, info} -> info.context_window
      {:error, _reason} -> nil
    end
  end
end
