defmodule Helyx.Store.Fold do
  @moduledoc false

  require Logger

  import Helyx.Usage, only: [wire_tokens?: 1]

  alias Helyx.Message
  alias Helyx.Session.{HookEntry, Id, Limits, ToolRegistry, Transcript}
  alias Helyx.Store
  alias Helyx.Store.{Codec, Resumed}

  @export_version 1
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
           limits: meta.limits,
           summary: acc.summary,
           compacted: acc.compacted,
           resume_ids: acc.resume_ids,
           activated: acc.activated
         }}

      {:error, _reason} = error ->
        error
    end
  rescue
    error -> {:error, {:invalid_entry, Exception.message(error)}}
  end

  def export_jsonl(meta, entries) do
    header =
      %{
        "type" => "session",
        "version" => @export_version,
        "id" => meta.id,
        "cwd" => meta.cwd,
        "model" => meta.model,
        "ts" => DateTime.from_unix!(meta.created_at) |> DateTime.to_iso8601()
      }
      |> maybe_put_parent(meta.parent)
      |> maybe_put_limits(meta.limits)

    [JSON.encode!(header) | Enum.map(entries, &encode_jsonl_entry/1)]
    |> Enum.map(&[&1, "\n"])
    |> IO.iodata_to_binary()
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
       do: {:ok, %{acc | activated: names}},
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

  defp fold_entry("hook", entry, acc) do
    if not HookEntry.valid?(entry),
      do: Logger.warning("a hook entry of the session store is not valid; it is skipped")

    {:ok, acc}
  end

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

  defp maybe_put_parent(header, nil), do: header

  defp maybe_put_parent(header, %{session_id: sid, call_id: cid}),
    do: Map.put(header, "parent", %{"session_id" => sid, "call_id" => cid})

  defp maybe_put_limits(header, limits) do
    case Limits.to_json_map(limits) do
      nil -> header
      map -> Map.put(header, "limits", map)
    end
  end

  defp encode_jsonl_entry(%{payload: payload, timestamp: ts}) do
    payload |> Map.put("ts", ts) |> JSON.encode!()
  end

  defp format_markdown_message(%Message{role: :user} = m),
    do: ["\n## User\n\n", Message.text(m), "\n"]

  defp format_markdown_message(%Message{role: :assistant, content: content}) do
    parts =
      Enum.map(content, fn
        %Message.Text{text: text} ->
          text

        %Message.Thinking{thinking: thinking} ->
          "<details><summary>Thinking</summary>\n\n#{thinking}\n\n</details>"

        %Message.ToolCall{name: name, arguments: args} ->
          "**Tool call:** `#{name}`\n```json\n#{JSON.encode!(args)}\n```"
      end)

    ["\n## Assistant\n\n", Enum.intersperse(parts, "\n\n"), "\n"]
  end

  defp format_markdown_message(%Message{role: :tool_result} = m),
    do: ["\n## Tool Result (", m.tool_name || "tool", ")\n\n", Message.text(m), "\n"]
end
