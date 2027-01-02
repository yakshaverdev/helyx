defmodule Helyx.Store.Fold do
  @moduledoc false

  import Helyx.Usage, only: [wire_tokens?: 1]

  alias Helyx.Message
  alias Helyx.Session.{Id, ToolRegistry, Transcript}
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
      tool_executions: [],
      count: 0,
      system_hash: :unset
    }

    case Enum.reduce_while(rows, {:ok, init}, &fold_row/2) do
      {:ok, acc} ->
        {:ok,
         %Resumed{
           handle: %Store{
             store: store,
             dir: dir,
             session_id: meta.id,
             system_hash: acc.system_hash
           },
           id: meta.id,
           cwd: cwd,
           model: acc.model,
           messages: Enum.reverse(acc.messages),
           parent: meta.parent,
           tools: meta.tools,
           summary: acc.summary,
           compacted: acc.compacted,
           resume_ids: acc.resume_ids,
           activated: acc.activated,
           activated_order: acc.activated_order,
           tool_executions: Enum.reverse(acc.tool_executions)
         }}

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
        {:ok, %{acc | messages: [message | acc.messages], count: count, ids: ids}}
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
    if Message.execution_id?(exec_id) do
      item = %{
        execution_id: exec_id,
        turn_id: turn_id,
        call_id: call_id,
        tool: tool,
        message_id: optional_binary(entry["message_id"]),
        position: optional_non_neg_int(entry["position"]),
        parent_execution_id: optional_execution_id(entry["parent_execution_id"]),
        parent_call_id: optional_binary(entry["parent_call_id"])
      }

      {:ok, %{acc | tool_executions: [item | acc.tool_executions]}}
    else
      {:error, {:invalid_entry, "a tool execution entry has an invalid execution_id"}}
    end
  end

  defp fold_entry("tool_execution", _entry, _acc),
    do: {:error, {:invalid_entry, "a tool execution entry is not valid"}}

  defp fold_entry(type, _entry, _acc),
    do: {:error, {:invalid_entry, "entry the writer never produces: #{inspect(type)}"}}

  defp resume_id(%{"provider" => provider} = entry, acc) when is_binary(provider) do
    if Message.resume_id?(entry["resume_id"]),
      do: Map.put(acc.resume_ids, provider, {entry["resume_id"], acc.count, nil}),
      else: Map.delete(acc.resume_ids, provider)
  end

  defp resume_id(_entry, _acc), do: %{}

  defp compacted(%{"last_id" => id} = entry) when is_binary(id),
    do: {id, if(wire_tokens?(entry["tokens_after"]), do: entry["tokens_after"])}

  defp compacted(_entry), do: nil

  defp optional_binary(v) when is_binary(v), do: v
  defp optional_binary(_v), do: nil

  defp optional_non_neg_int(v) when is_integer(v) and v >= 0, do: v
  defp optional_non_neg_int(_v), do: nil

  defp optional_execution_id(v), do: if(Message.execution_id?(v), do: v, else: nil)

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
