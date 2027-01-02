defmodule Helyx.Store.Fold do
  @moduledoc false

  import Helyx.Usage, only: [wire_tokens?: 1]

  alias Helyx.Message
  alias Helyx.Session.{Id, Suspension, ToolRegistry, Transcript}
  alias Helyx.Store
  alias Helyx.Store.{Codec, Resumed}

  @max_summary_bytes Helyx.Summary.max_bytes()

  def rows(rows, meta, store, dir, cwd) do
    init = %{
      ids: %{},
      model: meta.model,
      messages: [],
      resume_ids: %{},
      summary: nil,
      compacted: nil,
      activated: [],
      activated_order: [],
      tool_executions: %{},
      tool_execution_order: [],
      suspension: nil,
      accepted_deliveries: %{},
      used_suspension_tokens: MapSet.new(),
      count: 0,
      system_hash: :unset
    }

    case Enum.reduce_while(rows, {:ok, init}, &fold_row/2) do
      {:ok, acc} ->
        messages = Enum.reverse(acc.messages)

        with {:ok, suspension} <-
               finalize_suspension(acc.suspension, acc.accepted_deliveries, messages) do
          tool_executions = collect_tool_executions(acc)

          {:ok,
           %Resumed{
             handle: %Store{
               store: store,
               dir: dir,
               session_id: meta.id,
               system_hash: acc.system_hash,
               suspension_tokens: acc.used_suspension_tokens
             },
             id: meta.id,
             cwd: cwd,
             model: acc.model,
             messages: messages,
             parent: meta.parent,
             tools: meta.tools,
             summary: acc.summary,
             compacted: acc.compacted,
             resume_ids: acc.resume_ids,
             activated: acc.activated,
             activated_order: acc.activated_order,
             tool_executions: tool_executions,
             suspension: suspension
           }}
        end

      {:error, _reason} = error ->
        error
    end
  rescue
    error -> {:error, {:invalid_entry, Exception.message(error)}}
  end

  def export_markdown(%Resumed{} = resumed) do
    dir_line = if resumed.cwd, do: ["- **Directory:** `", resumed.cwd, "`\n"], else: []

    header = [
      "# Session ",
      resumed.id,
      "\n\n",
      dir_line,
      "- **Model:** `",
      resumed.model,
      "`\n"
    ]

    body = Enum.map(resumed.messages, &format_markdown_message/1)
    IO.iodata_to_binary([header | body])
  end

  defp fold_row([type, %{} = entry], {:ok, acc}) do
    case fold_entry(type, entry, acc) do
      {:ok, acc} -> {:cont, {:ok, acc}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp fold_row([type, payload_json], {:ok, acc}) do
    with {:ok, %{} = entry} <- decode_entry_json(payload_json),
         {:ok, acc} <- fold_entry(type, entry, acc) do
      {:cont, {:ok, acc}}
    else
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp decode_entry_json(json) do
    case Helyx.JSON.decode(json) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, {:invalid_entry, "entry payload is not a JSON object"}}
    end
  end

  defp fold_entry("message", %{"id" => id} = entry, acc) do
    cond do
      is_map_key(acc.ids, id) ->
        {:error, {:invalid_entry, "a message repeats the id #{inspect(id)}"}}

      not Id.valid?(id) ->
        {:error, {:invalid_entry, "a message id is not valid: #{inspect(id)}"}}

      true ->
        message = Codec.decode(entry)
        count = if message.role == :assistant, do: acc.count + 1, else: acc.count
        ids = Map.put(acc.ids, id, message.role)
        tool_executions = mark_result_execution(acc.tool_executions, message)

        {:ok,
         %{
           acc
           | messages: [message | acc.messages],
             count: count,
             ids: ids,
             tool_executions: tool_executions
         }}
    end
  end

  defp fold_entry("message", _entry, _acc),
    do: {:error, {:invalid_entry, "a message entry has no valid id"}}

  defp fold_entry("model_change", %{"model" => model}, acc) when is_binary(model),
    do: {:ok, %{acc | model: model}}

  defp fold_entry("model_change", _entry, _acc),
    do: {:error, {:invalid_entry, "a model change entry is not valid"}}

  defp fold_entry("tools_change", %{"activated" => names}, acc) when is_list(names) do
    if length(names) <= ToolRegistry.max_activated() and Enum.all?(names, &Helyx.Tool.name?/1) and
         length(Enum.uniq(names)) == length(names),
       do:
         {:ok,
          %{
            acc
            | activated: names,
              activated_order: ToolRegistry.sync_order(acc.activated_order, names)
          }},
       else: {:error, {:invalid_entry, "a tools change entry is not valid"}}
  end

  defp fold_entry("tools_change", _entry, _acc),
    do: {:error, {:invalid_entry, "a tools change entry is not valid"}}

  defp fold_entry("resume_id", entry, acc),
    do: {:ok, %{acc | resume_ids: resume_id(entry, acc)}}

  defp fold_entry("compaction", %{"provider" => provider, "last_id" => _} = entry, acc)
       when is_binary(provider) do
    resume_ids = Transcript.compacted(acc.resume_ids, provider, acc.count)
    {:ok, %{acc | resume_ids: resume_ids, compacted: compacted(entry)}}
  end

  defp fold_entry("compaction", _entry, _acc),
    do: {:error, {:invalid_entry, "a compaction entry is not valid"}}

  defp fold_entry(
         "summary",
         %{
           "summary" => text,
           "first_kept_id" => id,
           "tokens_before" => n,
           "last_id" => _
         } = entry,
         acc
       )
       when is_binary(text) and text != "" and byte_size(text) <= @max_summary_bytes and
              is_binary(id) and
              :erlang.map_get(id, acc.ids) in [:user, :assistant] and wire_tokens?(n) do
    summary = %Helyx.Summary{text: text, first_kept_id: id, tokens_before: n}
    {:ok, %{acc | summary: summary, compacted: compacted(entry)}}
  end

  defp fold_entry("summary", _entry, _acc),
    do: {:error, {:invalid_entry, "a summary entry is not valid"}}

  defp fold_entry("system_prompt", %{"system" => nil}, acc),
    do: {:ok, %{acc | system_hash: nil}}

  defp fold_entry("system_prompt", %{"system" => text} = entry, acc) when is_binary(text) do
    hash =
      case entry["bytes"] do
        bytes when is_integer(bytes) and bytes > byte_size(text) -> :unset
        _ -> :crypto.hash(:sha256, text)
      end

    {:ok, %{acc | system_hash: hash}}
  end

  defp fold_entry("system_prompt", _entry, acc), do: {:ok, %{acc | system_hash: :unset}}

  defp fold_entry("hook", _entry, acc), do: {:ok, acc}

  defp fold_entry("suspension", entry, acc) do
    case Suspension.decode_entry(entry) do
      {:ok, {:suspended, susp}} ->
        tokens =
          Enum.reduce(
            Suspension.token_hashes(susp),
            acc.used_suspension_tokens,
            &MapSet.put(&2, &1)
          )

        deliveries =
          for %Suspension.Item{stage: :accepted, call_id: cid, accepted: del} <- susp.items,
              del != nil,
              into: acc.accepted_deliveries,
              do: {cid, del}

        {:ok,
         %{
           acc
           | suspension: susp,
             accepted_deliveries: deliveries,
             used_suspension_tokens: tokens
         }}

      {:ok, {:accepted, turn_id, call_id, delivery}} ->
        {:ok, apply_accepted_fold(acc, turn_id, call_id, delivery)}

      {:ok, :cleared} ->
        {:ok, %{acc | suspension: nil, accepted_deliveries: %{}}}

      {:error, _reason} = error ->
        error
    end
  end

  defp fold_entry(
         "tool_execution",
         %{
           "execution_id" => nil,
           "turn_id" => turn_id,
           "call_id" => call_id,
           "tool" => tool,
           "message_id" => msg_id,
           "position" => pos,
           "status" => "unjoined"
         },
         acc
       )
       when is_binary(turn_id) and is_binary(call_id) and is_binary(tool) and
              is_binary(msg_id) and is_integer(pos) and pos >= 0 do
    key = {:unjoined, msg_id, pos}

    item = %{
      execution_id: nil,
      turn_id: turn_id,
      call_id: call_id,
      tool: tool,
      message_id: msg_id,
      position: pos,
      parent_execution_id: nil,
      parent_call_id: nil,
      status: :unjoined
    }

    if is_map_key(acc.tool_executions, key) do
      {:ok, %{acc | tool_executions: Map.put(acc.tool_executions, key, item)}}
    else
      {:ok,
       %{
         acc
         | tool_executions: Map.put(acc.tool_executions, key, item),
           tool_execution_order: [key | acc.tool_execution_order]
       }}
    end
  end

  defp fold_entry(
         "tool_execution",
         %{
           "execution_id" => exec_id,
           "turn_id" => turn_id,
           "call_id" => call_id,
           "tool" => tool
         } = entry,
         acc
       )
       when is_binary(turn_id) and is_binary(call_id) and is_binary(tool) do
    with true <- Message.execution_id?(exec_id),
         {:ok, message_id} <- checked_optional_binary(entry["message_id"]),
         {:ok, position} <- checked_optional_non_neg_int(entry["position"]),
         {:ok, parent_exec_id} <- checked_optional_execution_id(entry["parent_execution_id"]),
         {:ok, parent_call_id} <- checked_optional_binary(entry["parent_call_id"]),
         {:ok, status} <- checked_execution_status(entry["status"]) do
      item = %{
        execution_id: exec_id,
        turn_id: turn_id,
        call_id: call_id,
        tool: tool,
        message_id: message_id,
        position: position,
        parent_execution_id: parent_exec_id,
        parent_call_id: parent_call_id,
        status: status
      }

      {:ok, put_tool_execution(acc, item)}
    else
      _error ->
        {:error, {:invalid_entry, "a tool execution entry is not valid"}}
    end
  end

  defp fold_entry("tool_execution", _entry, _acc),
    do: {:error, {:invalid_entry, "a tool execution entry is not valid"}}

  defp fold_entry(type, _entry, _acc),
    do: {:error, {:invalid_entry, "entry the writer never produces: #{inspect(type)}"}}

  defp finalize_suspension(nil, _deliveries, _messages), do: {:ok, nil}

  defp finalize_suspension(%Suspension{} = susp, deliveries, messages) do
    susp = Suspension.drop_answered(susp, messages)

    with {:ok, attached} <- Suspension.attach_accepted(susp, deliveries) do
      Suspension.hydrate_arguments(attached, messages)
    end
  end

  defp apply_accepted_fold(acc, turn_id, call_id, delivery) do
    deliveries = Map.put(acc.accepted_deliveries, call_id, delivery)

    susp =
      case acc.suspension do
        %Suspension{turn_id: ^turn_id} = s -> Suspension.apply_accepted(s, call_id, delivery)
        other -> other
      end

    %{acc | suspension: susp, accepted_deliveries: deliveries}
  end

  defp collect_tool_executions(acc) do
    acc.tool_execution_order
    |> Enum.reverse()
    |> Enum.flat_map(&fetch_execution_item(acc.tool_executions, &1))
  end

  defp fetch_execution_item(execs, key) do
    case Map.fetch(execs, key) do
      {:ok, item} -> [item]
      :error -> []
    end
  end

  defp put_tool_execution(acc, %{execution_id: id} = item) do
    acc = clear_joined_unjoined(acc, item)

    case Map.fetch(acc.tool_executions, id) do
      {:ok, existing} ->
        merged = merge_tool_execution(existing, item)
        %{acc | tool_executions: Map.put(acc.tool_executions, id, merged)}

      :error ->
        %{
          acc
          | tool_executions:
              Map.put(acc.tool_executions, id, %{item | status: initial_status(item.status)}),
            tool_execution_order: [id | acc.tool_execution_order]
        }
    end
  end

  defp clear_joined_unjoined(acc, %{status: :joined, message_id: msg_id, position: pos})
       when is_binary(msg_id) and is_integer(pos),
       do: %{acc | tool_executions: Map.delete(acc.tool_executions, {:unjoined, msg_id, pos})}

  defp clear_joined_unjoined(acc, _item), do: acc

  defp merge_tool_execution(existing, item) do
    %{
      existing
      | tool: if(existing.tool == "", do: item.tool, else: existing.tool),
        message_id: item.message_id || existing.message_id,
        position: if(is_nil(item.position), do: existing.position, else: item.position),
        parent_execution_id: item.parent_execution_id || existing.parent_execution_id,
        parent_call_id: item.parent_call_id || existing.parent_call_id,
        status: merge_status(existing.status, item.status)
    }
  end

  defp mark_result_execution(execs, %Message{role: :tool_result, execution_id: id, is_error: err?})
       when is_binary(id) and is_map_key(execs, id) do
    status = if err?, do: :error, else: :completed
    Map.update!(execs, id, &%{&1 | status: merge_status(&1.status, status)})
  end

  defp mark_result_execution(execs, _message), do: execs

  defp initial_status(:bound), do: :started
  defp initial_status(:joined), do: :started
  defp initial_status(status), do: status

  defp merge_status(prev, :bound), do: prev
  defp merge_status(prev, :joined), do: prev
  defp merge_status(:completed, _next), do: :completed
  defp merge_status(prev, :started) when prev in [:completed, :error, :aborted], do: prev
  defp merge_status(_prev, next), do: next

  defp checked_optional_binary(nil), do: {:ok, nil}
  defp checked_optional_binary(v) when is_binary(v), do: {:ok, v}
  defp checked_optional_binary(_v), do: :error

  defp checked_optional_non_neg_int(nil), do: {:ok, nil}
  defp checked_optional_non_neg_int(v) when is_integer(v) and v >= 0, do: {:ok, v}
  defp checked_optional_non_neg_int(_v), do: :error

  defp checked_optional_execution_id(nil), do: {:ok, nil}

  defp checked_optional_execution_id(v),
    do: if(Message.execution_id?(v), do: {:ok, v}, else: :error)

  defp checked_execution_status(nil), do: {:ok, :started}
  defp checked_execution_status("started"), do: {:ok, :started}
  defp checked_execution_status("bound"), do: {:ok, :bound}
  defp checked_execution_status("joined"), do: {:ok, :joined}
  defp checked_execution_status("completed"), do: {:ok, :completed}
  defp checked_execution_status("error"), do: {:ok, :error}
  defp checked_execution_status("aborted"), do: {:ok, :aborted}
  defp checked_execution_status(_other), do: :error

  defp resume_id(%{"provider" => provider} = entry, acc) when is_binary(provider) do
    if Message.resume_id?(entry["resume_id"]),
      do: Map.put(acc.resume_ids, provider, {entry["resume_id"], acc.count, nil}),
      else: Map.delete(acc.resume_ids, provider)
  end

  defp resume_id(_entry, _acc), do: %{}

  defp compacted(%{"last_id" => id} = entry) when is_binary(id),
    do: {id, if(wire_tokens?(entry["tokens_after"]), do: entry["tokens_after"])}

  defp compacted(_entry), do: nil

  defp format_markdown_message(%Message{role: :user} = m),
    do: ["\n## User\n\n", Message.render_text(m), "\n"]

  defp format_markdown_message(%Message{role: :assistant, content: content}) do
    parts =
      Enum.map(content, fn
        %Message.Text{text: text} ->
          text

        %Message.Thinking{thinking: thinking} ->
          "<details><summary>Thinking</summary>\n\n#{thinking}\n\n</details>"

        %Message.ToolCall{name: name, arguments: args} ->
          "**Tool call:** `#{name}`\n```json\n#{JSON.encode!(args)}\n```"

        other ->
          Message.Content.render_block(other)
      end)

    ["\n## Assistant\n\n", Enum.intersperse(parts, "\n\n"), "\n"]
  end

  defp format_markdown_message(%Message{role: :tool_result} = m),
    do: ["\n## Tool Result (", m.tool_name || "tool", ")\n\n", Message.render_text(m), "\n"]
end
