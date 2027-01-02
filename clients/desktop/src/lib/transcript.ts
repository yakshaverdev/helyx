import { progressForCall } from "../../../shared/wire";
import type { ContentBlock, Message, ToolProgress, UiBlock } from "./types";

export interface ToolCall {
  id: string;
  name: string;
  arguments: Record<string, unknown>;
  state: "running" | "waiting" | "ok" | "error";
  output: string;
  ui_blocks: UiBlock[];
}

export type TranscriptRow =
  | { kind: "user"; id: string; text: string }
  | { kind: "text"; id: string; text: string }
  | { kind: "thinking"; id: string; text: string }
  | { kind: "tools"; id: string; calls: ToolCall[] }
  | { kind: "blocks"; id: string; blocks: UiBlock[] };

function blockText(b: ContentBlock): string | null {
  switch (b.type) {
    case "text":
      return b.text;
    case "data": {
      const meta = [b.id ? `id=${b.id}` : "", b.revision ? `revision=${b.revision}` : ""].filter(Boolean).join(", ");
      return `[data ${b.content_type}${meta ? ` (${meta})` : ""}]\n${JSON.stringify(b.data)}`;
    }
    case "image": {
      const size = b.size !== undefined ? `, ${b.size} bytes` : "";
      const alt = b.alt ? ` — ${b.alt}` : "";
      return `[image ${b.content_type}${size}${alt}]`;
    }
    case "file_ref": {
      const parts = [b.content_type, b.name ? `name=${b.name}` : "", b.revision ? `revision=${b.revision}` : ""].filter(Boolean).join(", ");
      return `[file ${b.id} (${parts})]`;
    }
    default:
      return null;
  }
}

const textOf = (blocks: ContentBlock[]) =>
  blocks
    .map(blockText)
    .filter((s): s is string => s !== null && s.length > 0)
    .join("\n");

/**
 * Folds messages into the rows of the transcript: consecutive tool calls,
 * with their results, join one group; the UI blocks of a result (other than
 * its diff, shown in the group) follow the group.
 */
export function transcriptRows(
  messages: Message[],
  waitingCalls: ReadonlySet<string> = new Set(),
  toolProgress: Record<string, ToolProgress> = {},
): TranscriptRow[] {
  const rows: TranscriptRow[] = [];
  const calls = new Map<string, ToolCall>();
  let group: Extract<TranscriptRow, { kind: "tools" }> | null = null;
  for (const message of messages) {
    if (message.role === "user") {
      group = null;
      rows.push({ kind: "user", id: message.id, text: textOf(message.content) });
      continue;
    }
    if (message.role === "tool_result") {
      const call = message.tool_call_id ? calls.get(message.tool_call_id) : undefined;
      if (call) {
        call.state = message.is_error ? "error" : "ok";
        call.output = textOf(message.content);
        call.ui_blocks = message.ui_blocks ?? [];
      }
      const shown = (message.ui_blocks ?? []).filter((b) => b.kind !== "diff");
      if (shown.length) rows.push({ kind: "blocks", id: message.id + ":blocks", blocks: shown });
      continue;
    }
    message.content.forEach((block, index) => {
      const id = `${message.id}:${index}`;
      if (block.type === "tool_call") {
        const live = progressForCall(toolProgress, block.id);
        const call: ToolCall = {
          id: block.id,
          name: block.name,
          arguments: block.arguments,
          state: waitingCalls.has(block.id) ? "waiting" : "running",
          output: live?.text ?? "",
          ui_blocks: live?.ui_blocks ?? [],
        };
        calls.set(block.id, call);
        if (!group || rows[rows.length - 1] !== group) {
          group = { kind: "tools", id, calls: [] };
          rows.push(group);
        }
        group.calls.push(call);
      } else if (block.type === "thinking") {
        if (block.thinking.trim()) rows.push({ kind: "thinking", id, text: block.thinking });
      } else {
        const rendered = blockText(block);
        if (rendered && rendered.trim()) {
          group = null;
          rows.push({ kind: "text", id, text: rendered });
        }
      }
    });
  }
  // Surface non-diff live UI blocks (e.g. running Codemode `code_trace`) right after their tool group.
  const out: TranscriptRow[] = [];
  for (const row of rows) {
    out.push(row);
    if (row.kind === "tools") {
      for (const c of row.calls) {
        if (c.state === "running" || c.state === "waiting") {
          const liveShown = c.ui_blocks.filter((b) => b.kind !== "diff");
          if (liveShown.length) {
            out.push({ kind: "blocks", id: c.id + ":live-blocks", blocks: liveShown });
          }
        }
      }
    }
  }
  return out;
}

/** A one-line summary of a call's arguments: its path, command, or pattern. */
export function callSummary(call: Pick<ToolCall, "arguments">): string {
  const args = call.arguments;
  for (const key of ["path", "file_path", "command", "pattern", "query", "url", "label"]) {
    const v = args[key];
    if (typeof v === "string" && v) return v.length > 80 ? v.slice(0, 79) + "…" : v;
  }
  return "";
}
