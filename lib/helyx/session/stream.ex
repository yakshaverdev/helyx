defmodule Helyx.Session.Stream do
  @moduledoc false

  require Helyx.Usage

  alias Helyx.Message

  @stop_reasons Message.stop_reasons() -- [:aborted, :error]

  # Cap mailbox length to prevent unbounded growth from fast unacked provider streams.
  @max_session_queue 10_000

  defguardp is_token_count(n) when is_nil(n) or (is_integer(n) and n >= 0 and n <= 1_000_000_000)

  @integer_reason "an integer in the arguments has more than " <>
                    "#{Message.max_integer_digits()} digits"

  @doc """
  Builds the context of one provider call with the ModelContext and the
  Compaction plugin; nil means none. Each plugin's return is checked here
  (`{:error, {:bad_context, :model_context | :compaction}}`). The Compaction
  plugin can also return `{:error, text}`, or a `Helyx.Summary.Plan` when
  `opts[:trigger]` is not nil (`docs/features/summary-compaction.md`).
  """
  @spec prepare(module() | nil, module() | nil, Helyx.Context.t(), keyword()) ::
          {:ok, Helyx.Context.t()}
          | {:summarize, Helyx.Summary.Plan.t()}
          | {:error, {:bad_context, :model_context | :compaction} | String.t()}
  def prepare(model_context, compaction, context, opts) do
    built = if model_context, do: model_context.build(context, opts), else: context

    with {:ok, built} <- checked_context(built, :model_context) do
      if compaction,
        do: compacted(compaction.compact(built, opts), context.messages, opts[:trigger]),
        else: {:ok, built}
    end
  end

  defp compacted({:error, text} = error, _messages, _trigger) when is_binary(text), do: error

  defp compacted(
         {:summarize, %Helyx.Summary.Plan{first_kept_id: id, tokens_before: tokens} = plan},
         messages,
         trigger
       )
       when trigger != nil and map_size(plan) == 4 and is_binary(id) and
              Helyx.Usage.wire_tokens?(tokens) do
    kept? = &match?(%Message{id: ^id, role: role} when role in [:user, :assistant], &1)

    with {:ok, _context} <- checked_context(plan.context, :compaction),
         true <- Enum.any?(messages, kept?) do
      {:summarize, plan}
    else
      _ -> {:error, {:bad_context, :compaction}}
    end
  end

  defp compacted(context, _messages, _trigger), do: checked_context(context, :compaction)

  # map_size rejects forged structs; Store JSON-encodes system so it must be valid UTF-8.
  defp checked_context(
         %Helyx.Context{system: system, messages: messages, tools: tools} = context,
         plugin
       )
       when map_size(context) == 4 and (is_nil(system) or is_binary(system)) and
              is_list(messages) and is_list(tools) do
    if List.improper?(messages) or List.improper?(tools) or
         not (is_nil(system) or String.valid?(system)),
       do: {:error, {:bad_context, plugin}},
       else: {:ok, context}
  end

  defp checked_context(_other, plugin), do: {:error, {:bad_context, plugin}}

  @doc """
  Checks one event from a provider. Returns `{:send, event, rejection}` for an
  event that passes, with the checked event and, for a call with an integer over
  the digit limit, the reason that it must not run, or nil. A checked tool call
  is `{:tool_call, call, bytes}`, with the bytes of the JSON encode of its id,
  name, and arguments; `{:terminal, terminal}` for a `done` or an `error` event;
  and `{:bad, error}` for a malformed event. A delta or a tool call that is not
  valid UTF-8 is malformed, and so is a call with an empty id. The usage of a
  `done` or a `message_end` is nil or a `Helyx.Usage` within its struct bound;
  anything else is malformed.
  """
  @spec check(term()) ::
          {:send, term(), String.t() | nil}
          | {:terminal, {:done, map()} | {:error, term()}}
          | {:bad, {:error, term()}}
  def check({kind, payload} = event)
      when kind in [:text_delta, :thinking_delta] and is_binary(payload) do
    if String.valid?(payload), do: {:send, event, nil}, else: {:bad, malformed(event)}
  end

  def check({:tool_call, call}), do: tool_call(call)

  # Rebuild a plain map to strip extra keys or forged structs from the provider.
  def check({:done, %{stop_reason: reason, usage: usage}} = terminal)
      when reason in @stop_reasons do
    if valid_usage?(usage),
      do: {:terminal, {:done, %{stop_reason: reason, usage: usage}}},
      else: {:bad, malformed(terminal)}
  end

  def check({:error, reason}), do: {:terminal, {:error, reason}}

  def check({tag, _, _} = event) when tag in [:message_end, :tool_result, :resume_id] do
    case provider_event(event) do
      {:ok, event} -> {:send, event, nil}
      {:error, _} = error -> {:bad, error}
    end
  end

  def check({:user_message, steer_id} = event) when is_binary(steer_id), do: {:send, event, nil}

  def check({:tool_request, id, name, args}) do
    case tool_call(%Message.ToolCall{id: id, name: name, arguments: args}) do
      {:send, {:tool_call, call, bytes}, rejection} ->
        {:send, {:tool_request, call, bytes}, rejection}

      {:bad, {:error, {:bad_stream_event, {:tool_call, call}}}} ->
        {:bad, malformed({:tool_request, call.id, call.name, call.arguments})}
    end
  end

  def check({:approval, approval_id, call_id} = event)
      when is_binary(approval_id) and is_binary(call_id) do
    if Message.approval_id?(approval_id), do: {:send, event, nil}, else: {:bad, malformed(event)}
  end

  def check({:ui_block, call_id, key, block} = event)
      when is_nil(call_id) or (is_binary(call_id) and call_id != "") do
    with true <- Helyx.UIBlock.key?(key),
         {:ok, block} <- Helyx.UIBlock.check(block) do
      {:send, {:ui_block, call_id, key, block}, nil}
    else
      _ -> {:bad, malformed(event)}
    end
  end

  def check({:compaction, before, after_} = event)
      when is_token_count(before) and is_token_count(after_),
      do: {:send, event, nil}

  def check(other), do: {:bad, malformed(other)}

  # Reject big integers before encoded_size/1 (quadratic in digit count); pass size to Turn.
  defp tool_call(%Message.ToolCall{id: id, name: name, arguments: args} = call)
       when is_binary(id) and id != "" and is_binary(name) and is_non_struct_map(args) do
    if Message.big_integer?(args) do
      rejected(call, @integer_reason)
    else
      checked = %Message.ToolCall{id: id, name: name, arguments: args}

      case Message.encoded_size([id, name, args]) do
        {:ok, bytes} -> {:send, {:tool_call, checked, bytes}, nil}
        :error -> {:bad, malformed({:tool_call, checked})}
      end
    end
  end

  # Redact raw argument text so logs and clients never receive malformed payloads.
  defp tool_call(%Message.ToolCall{arguments: args} = call) when is_binary(args),
    do: {:bad, malformed({:tool_call, %{call | arguments: %{}}})}

  defp tool_call(call), do: {:bad, malformed({:tool_call, call})}

  defp rejected(call, reason) do
    with {:send, event, nil} <- tool_call(%{call | arguments: %{}}),
         do: {:send, event, reason}
  end

  defp provider_event({:message_end, reason, usage} = event) when reason in @stop_reasons do
    if valid_usage?(usage), do: {:ok, {:message_end, reason, usage}}, else: malformed(event)
  end

  defp provider_event({:tool_result, id, {status, text}})
       when is_binary(id) and status in [:ok, :error] and is_binary(text),
       do: {:ok, {:tool_result, id, {status, Message.cut_result(text)}}}

  defp provider_event({:resume_id, id, cut} = event) when is_integer(cut) and cut >= 0 do
    if Message.resume_id?(id) and not Message.big_integer?(cut),
      do: {:ok, event},
      else: malformed(event)
  end

  defp provider_event(event), do: malformed(event)

  defp malformed(event), do: {:error, {:bad_stream_event, event}}

  defp valid_usage?(usage), do: usage == nil or Helyx.Usage.valid?(usage)

  @doc "The error text of a tool call that does not run, from its rejection reason."
  @spec not_run(String.t()) :: String.t()
  def not_run(reason), do: "tool call not run: " <> reason

  @doc """
  Sends a message to the session, or to a provider process. Every send of a
  provider event to the session goes through here. The check before it bounds
  the receiver's mailbox: the sends have no ack, so a provider that is faster
  than the session would grow it with no limit. Over
  #{@max_session_queue} waiting messages nothing is sent, and the result is
  `{:error, {behind, length, #{@max_session_queue}}}`.
  """
  @spec send_checked(pid(), term(), :session_behind | :provider_behind) ::
          :ok | {:error, {:session_behind | :provider_behind, non_neg_integer(), pos_integer()}}
  def send_checked(pid, message, behind \\ :session_behind) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len > @max_session_queue ->
        {:error, {behind, len, @max_session_queue}}

      _ ->
        send(pid, message)
        :ok
    end
  end
end
