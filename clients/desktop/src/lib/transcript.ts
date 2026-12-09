import type { ContentBlock, Message, UiBlock } from "./types";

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

const textOf = (blocks: ContentBlock[]) =>
  blocks
    .filter((b): b is Extract<ContentBlock, { type: "text" }> => b.type === "text")
    .map((b) => b.text)
    .join("\n");

/**
 * Folds messages into the rows of the transcript: consecutive tool calls,
 * with their results, join one group; the UI blocks of a result (other than
 * its diff, shown in the group) follow the group.
 */
export function transcriptRows(messages: Message[], waitingCalls: ReadonlySet<string> = new Set()): TranscriptRow[] {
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
        const call: ToolCall = { id: block.id, name: block.name, arguments: block.arguments, state: waitingCalls.has(block.id) ? "waiting" : "running", output: "", ui_blocks: [] };
        calls.set(block.id, call);
        if (!group || rows[rows.length - 1] !== group) {
          group = { kind: "tools", id, calls: [] };
          rows.push(group);
        }
        group.calls.push(call);
      } else if (block.type === "thinking") {
        if (block.thinking.trim()) rows.push({ kind: "thinking", id, text: block.thinking });
      } else if (block.text.trim()) {
        group = null;
        rows.push({ kind: "text", id, text: block.text });
      }
    });
  }
  return rows;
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
