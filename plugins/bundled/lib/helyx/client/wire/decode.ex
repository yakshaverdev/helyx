defmodule Helyx.Client.Wire.Decode do
  @moduledoc false

  alias Helyx.Client.Wire.UIBlocks
  alias Helyx.{Event, Message, Usage}
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.Sessions.Summary

  @event_types ~w(turn_start message_start message_update message_end tool_execution_end
                  turn_end queue_update queue_dropped model_change resume_id
                  steer_unconfirmed compaction notice ask ask_end ui_block tools_change)a
  @types Map.new(@event_types, &{Atom.to_string(&1), &1})

  @codes Map.new(Helyx.Transport.WebSocket.Bounds.error_codes(), &{Atom.to_string(&1), &1})
  @texts ~w(invalid_model_ref unknown_provider start_failed)a

  @stop_reasons Map.new(Message.stop_reasons(), &{Atom.to_string(&1), &1})
  @permissions Map.new(Helyx.Session.Input.permission_modes(), &{Atom.to_string(&1), &1})
  @interactions Map.new(Helyx.Session.Input.interaction_modes(), &{Atom.to_string(&1), &1})
  @usage_keys Map.keys(%Usage{}) -- [:__struct__]

  defguardp count?(value) when is_integer(value) and value >= 0
  defguardp count_or_nil?(value) when is_nil(value) or count?(value)
  defguardp cost_or_nil?(value) when is_nil(value) or (is_number(value) and value >= 0)
  # Clamp total cost so adding a message cost stays within IEEE-754 float range.
  @max_total_cost 1.0e300

  @spec event(term()) :: {:ok, Event.t() | nil} | :error
  def event(value), do: decoded(fn -> event!(value) end)

  @spec result(String.t(), term()) :: {:ok, term()} | :error
  def result(op, value), do: decoded(fn -> result!(op, value) end)

  defp decoded(fun) do
    {:ok, fun.()}
  rescue
    _broken -> :error
  end

  defp result!(_op, %{"ok" => false, "error" => %{"code" => code, "text" => text}})
       when is_binary(text) do
    code = Map.fetch!(@codes, code)
    {:error, if(code in @texts, do: {code, text}, else: code)}
  end

  defp result!(op, %{"ok" => true, "result" => %{} = result}), do: ok(op, result)

  defp ok("subscribe", %{"sub" => sub, "snapshot" => snapshot}) when is_binary(sub),
    do: {:ok, snapshot!(snapshot), sub}

  defp ok("subscribe", %{"sub" => sub, "replay" => events})
       when is_binary(sub) and is_list(events),
       do: {:ok, {:replay, events |> Enum.map(&event!/1) |> Enum.reject(&is_nil/1)}, sub}

  defp ok("start", %{"session" => id, "worktree" => %{"path" => path, "branch" => branch}})
       when is_binary(id) and is_binary(path) and is_binary(branch),
       do: {:ok, id}

  defp ok(op, %{"session" => id} = result)
       when op in ["start", "resume"] and is_binary(id) and not is_map_key(result, "worktree"),
       do: {:ok, id}

  defp ok("sessions.saved", %{"items" => items, "next" => next})
       when is_list(items) and (is_binary(next) or is_nil(next)),
       do: {:ok, Enum.map(items, &saved/1), next}

  defp ok("sessions.live", %{"sessions" => sessions}) when is_list(sessions),
    do: {:ok, Enum.map(sessions, &live/1)}

  defp ok("pair.create", %{"link" => link, "expires_ms" => expires_ms})
       when is_binary(link) and count?(expires_ms),
       do: {:ok, %{"link" => link, "expires_ms" => expires_ms}}

  defp ok("pair.list", %{"peers" => peers}) when is_list(peers),
    do: {:ok, %{"peers" => Enum.map(peers, &peer/1)}}

  defp ok(op, _empty)
       when op not in ["subscribe", "start", "resume", "sessions.saved", "sessions.live"],
       do: :ok

  defp peer(%{"kind" => "client", "name" => name, "created_at" => at, "connected" => connected})
       when is_binary(name) and count?(at) and is_boolean(connected),
       do: %{"kind" => "client", "name" => name, "created_at" => at, "connected" => connected}

  defp saved(%{"id" => id, "cwd" => cwd, "model" => model, "mtime" => mtime, "prompt" => prompt})
       when is_binary(id) and (is_nil(cwd) or is_binary(cwd)) and is_binary(model) and
              count?(mtime) and
              is_binary(prompt),
       do: %Summary{id: id, cwd: cwd, model: model, mtime: mtime, prompt: prompt}

  defp live(%{
         "id" => id,
         "instance_id" => instance_id,
         "cwd" => cwd,
         "model" => model,
         "status" => status
       })
       when is_binary(id) and is_binary(instance_id) and (is_nil(cwd) or is_binary(cwd)) and
              is_binary(model),
       do: %{
         id: id,
         instance_id: instance_id,
         cwd: cwd,
         model: model,
         status: live_status!(status)
       }

  defp live_status!("idle"), do: :idle
  defp live_status!("running"), do: :running

  defp event!(%{
         "type" => type,
         "session_id" => session_id,
         "instance_id" => instance_id,
         "turn_id" => turn_id,
         "seq" => seq,
         "data" => %{} = data
       })
       when is_binary(session_id) and is_binary(instance_id) and
              (is_binary(turn_id) or is_nil(turn_id)) and count?(seq) do
    case Map.fetch(@types, type) do
      {:ok, type} ->
        %Event{
          type: type,
          session_id: session_id,
          instance_id: instance_id,
          turn_id: turn_id,
          seq: seq,
          data: data(type, data)
        }

      :error ->
        nil
    end
  end

  defp data(:turn_start, data), do: turn_origin(data["origin"])

  defp data(:message_start, %{"message" => message}), do: %{message: message!(message)}

  defp data(:tool_execution_end, %{"message" => message}),
    do: %{message: message!(message, :tool_result)}

  defp data(:message_update, data) do
    case Map.take(data, ["text_delta", "thinking_delta", "tool_call"]) do
      %{"text_delta" => delta} = one when map_size(one) == 1 and is_binary(delta) ->
        %{text_delta: delta}

      %{"thinking_delta" => delta} = one when map_size(one) == 1 and is_binary(delta) ->
        %{thinking_delta: delta}

      %{"tool_call" => call} = one when map_size(one) == 1 ->
        %{tool_call: tool_call(call)}
    end
  end

  defp data(:message_end, %{"message" => message} = data),
    do: Map.merge(%{message: message!(message)}, message_error(data["error"]))

  defp data(:turn_end, %{"outcome" => "done"}), do: %{outcome: :done}
  defp data(:turn_end, %{"outcome" => "aborted"}), do: %{outcome: :aborted}

  defp data(:turn_end, %{"outcome" => "error", "error" => error}) when is_binary(error),
    do: %{outcome: :error, error: Helyx.Reason.text(error)}

  defp data(:queue_update, data), do: queue(data)

  defp data(:queue_dropped, %{"messages" => messages}) when is_list(messages),
    do: %{messages: Enum.map(messages, &message!(&1, :user))}

  defp data(:steer_unconfirmed, %{"message" => message}), do: %{message: message!(message, :user)}

  defp data(:model_change, %{"model" => model}), do: %{model: model!(model)}
  defp data(:tools_change, %{"activated" => names}), do: %{activated: activated!(names)}

  defp data(:resume_id, %{"provider" => provider, "resume_id" => id, "lost" => lost, "cut" => cut})
       when is_binary(provider) and is_binary(id) and is_boolean(lost) and count?(cut),
       do: %{provider: Helyx.Reason.text(provider), resume_id: id, lost: lost, cut: cut}

  defp data(:compaction, %{
         "trigger" => trigger,
         "tokens_before" => before,
         "tokens_after" => after_
       })
       when trigger in ["manual", "auto"] and count_or_nil?(before) and count_or_nil?(after_),
       do: %{trigger: trigger(trigger), tokens_before: before, tokens_after: after_}

  defp data(:notice, %{"text" => text}) when is_binary(text), do: %{text: Helyx.Reason.text(text)}
  defp data(:ask, data), do: ask(data)

  defp data(:ask_end, %{"ask_id" => id, "outcome" => outcome}) when is_binary(id),
    do: %{ask_id: id, outcome: ask_outcome(outcome)}

  defp data(:ui_block, data), do: UIBlocks.shown!(data)

  defp turn_origin(nil), do: %{}
  defp turn_origin("provider"), do: %{origin: :provider}
  defp turn_origin("compaction"), do: %{origin: :compaction}

  defp message_error(nil), do: %{}
  defp message_error(%{"kind" => "aborted"}), do: %{error: :aborted}

  defp message_error(%{"kind" => "failed", "text" => text}) when is_binary(text),
    do: %{error: Helyx.Reason.text(text)}

  defp trigger("manual"), do: :manual
  defp trigger("auto"), do: :auto

  defp ask_outcome("answered"), do: :answered
  defp ask_outcome("ended"), do: :ended

  defp ask(%{
         "ask_id" => ask_id,
         "call_id" => call_id,
         "tool" => tool,
         "request" => %{} = request
       })
       when is_binary(ask_id) and is_binary(call_id) and is_binary(tool),
       do: %{ask_id: ask_id, call_id: call_id, tool: tool, request: UIBlocks.request!(request)}

  defp queue(%{
         "steers" => steers,
         "follow_ups" => follow_ups,
         "running" => running,
         "held" => held,
         "waiting" => waiting
       })
       when count?(steers) and count?(follow_ups) and count?(running) and count?(held) and
              count?(waiting),
       do: %{
         steers: steers,
         follow_ups: follow_ups,
         running: running,
         held: held,
         waiting: waiting
       }

  defp tool_call(%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => %{} = args})
       when is_binary(id) and is_binary(name),
       do: %Message.ToolCall{id: id, name: name, arguments: args}

  defp message!(%{"id" => id, "role" => role, "content" => content} = message)
       when is_binary(id) and is_list(content) do
    role = role!(role)

    %Message{
      role: role,
      id: id,
      origin: origin!(role, message["origin"]),
      content: Enum.map(content, &block!(&1, role)),
      model: optional!(message["model"]),
      stop_reason: stop_reason!(message["stop_reason"]),
      tool_call_id: optional!(message["tool_call_id"]),
      tool_name: optional!(message["tool_name"]),
      is_error: flag!(message["is_error"]),
      usage: usage!(message["usage"]),
      ui_blocks: UIBlocks.message!(role, message["ui_blocks"])
    }
  end

  defp message!(value, role) do
    %Message{role: ^role} = message = message!(value)
    message
  end

  defp role!(role) when role in ~w(user assistant tool_result), do: String.to_existing_atom(role)

  defp origin!(_role, nil), do: nil

  defp origin!(role, %{"kind" => kind, "id" => id}) when is_binary(id) or is_nil(id) do
    origin = %{kind: origin_kind!(kind), id: id}
    if role == :user and Message.origin?(origin), do: origin
  end

  defp origin_kind!(kind) when kind in ~w(user background product hook),
    do: String.to_existing_atom(kind)

  defp block!(%{"type" => "text", "text" => text}, :tool_result) when is_binary(text),
    do: %Message.Text{text: Message.cut_result(text)}

  defp block!(%{"type" => "text", "text" => text}, _role) when is_binary(text),
    do: %Message.Text{text: text}

  defp block!(%{"type" => "thinking", "thinking" => thinking}, _role) when is_binary(thinking),
    do: %Message.Thinking{thinking: thinking}

  defp block!(call, _role), do: tool_call(call)

  defp optional!(nil), do: nil
  defp optional!(value) when is_binary(value), do: value

  defp stop_reason!(nil), do: nil
  defp stop_reason!(reason), do: Map.fetch!(@stop_reasons, reason)

  defp flag!(nil), do: false
  defp flag!(value) when is_boolean(value), do: value

  defp usage!(nil), do: nil

  defp usage!(%{} = object) do
    fields = for key <- @usage_keys, do: {key, object[Atom.to_string(key)]}
    usage = struct!(Usage, Keyword.put(fields, :cost_kind, cost_kind!(object["cost_kind"])))
    counts = [usage.input, usage.output, usage.cache_read, usage.cache_write]

    true =
      Enum.all?(counts, &count?(&1)) and count_or_nil?(usage.context_tokens) and
        count_or_nil?(usage.context_window) and cost_or_nil?(usage.cost)

    if Usage.valid?(usage), do: usage, else: %Usage{}
  end

  defp cost_kind!(kind) when kind in [nil, "list", "billed"],
    do: kind && String.to_existing_atom(kind)

  defp activated!(names) when is_list(names), do: Enum.map(names, &(<<_::binary>> = &1))

  defp model!(model) when is_binary(model), do: model

  defp snapshot!(
         %{
           "instance_id" => instance_id,
           "seq" => seq,
           "messages" => messages,
           "turn" => turn,
           "model" => model,
           "queue" => queue,
           "persisting" => persisting,
           "usage" => usage,
           "context" => context,
           "asks" => asks,
           "ui_blocks" => ui_blocks,
           "activated" => activated
         } = wire
       )
       when is_binary(instance_id) and count?(seq) and is_list(messages) and
              is_boolean(persisting) and is_list(asks) and is_list(ui_blocks) do
    older = Map.fetch!(wire, "older")
    true = count?(older)

    %Snapshot{
      instance_id: instance_id,
      seq: seq,
      messages: Enum.map(messages, &message!/1),
      older: older,
      turn: turn(turn),
      model: model!(model),
      permission_mode: mode!(wire["permission_mode"], @permissions),
      interaction_mode: mode!(wire["interaction_mode"], @interactions),
      queue: queue(queue),
      persisting: persisting,
      usage: totals(usage),
      context: context(context),
      asks: Enum.map(asks, &ask/1),
      ui_blocks: Enum.map(ui_blocks, &UIBlocks.shown!/1),
      activated: activated!(activated)
    }
  end

  defp mode!(nil, _modes), do: nil
  defp mode!(value, modes), do: Map.fetch!(modes, value)

  defp turn(nil), do: nil

  defp turn(%{"id" => id, "partial" => partial, "elapsed_ms" => elapsed})
       when is_binary(id) and count?(elapsed),
       do: %{id: id, partial: partial(partial), elapsed_ms: elapsed}

  defp partial(nil), do: nil
  defp partial(message), do: message!(message, :assistant)

  defp totals(%{
         "input" => input,
         "output" => output,
         "cache_read" => cache_read,
         "cache_write" => cache_write,
         "cost" => cost,
         "unknown" => unknown,
         "list" => list
       })
       when count?(input) and count?(output) and count?(cache_read) and count?(cache_write) and
              cost_or_nil?(cost) and is_boolean(unknown) and is_boolean(list) do
    %Totals{
      input: input,
      output: output,
      cache_read: cache_read,
      cache_write: cache_write,
      cost: cost && min(cost, @max_total_cost),
      unknown: unknown,
      list: list
    }
  end

  defp context(nil), do: nil

  # Window of 0 means unknown; treat as nil so the footer omits context %.
  defp context(%{"tokens" => tokens, "window" => window, "model" => model, "bytes" => bytes})
       when count_or_nil?(tokens) and count_or_nil?(window) and
              (is_nil(model) or is_binary(model)) and count?(bytes),
       do: %{tokens: tokens, window: if(window != 0, do: window), model: model, bytes: bytes}
end
