// The transcript as a person reads it: each prompt opens a turn, the tool
// calls of a stretch fold into one work group (`Worked 42s · 7 tools`), and
// each finished turn ends with one footer line (`Turn 1 · 42s`) that a product
// can add facts to.

import type { Block, BlockView, Message, Row, SessionState } from "./types";

export interface ToolRow {
  id: string;
  name: string;
  /** The main argument of the call, for one line: a command, a path, or a pattern. */
  argument: string;
  /** The call has no result yet while the turn runs. */
  running: boolean;
  error: boolean;
  /** Ephemeral live output tail while running; omitted once finished. */
  progressText?: string | null;
}

export type TranscriptItem =
  | { kind: "prompt"; id: string; text: string }
  | { kind: "prose"; id: string; text: string; streaming: boolean }
  | { kind: "work"; id: string; tools: ToolRow[]; running: boolean }
  | { kind: "block"; id: string; block: BlockView }
  | { kind: "footer"; id: string; turn: TurnSummary }
  | { kind: "notice"; id: string; text: string };

export interface TurnSummary {
  /** 1 for the first turn. */
  index: number;
  /** The id of the prompt that opened the turn. */
  key: string;
  /** The turn runs now. */
  open: boolean;
  tools: number;
  /** The files that the edit and write calls of the turn touched. */
  paths: string[];
  /** The time of the turn, when the client saw it start and end. */
  ms: number | null;
}

function blockSummary(b: Block): string | null {
  switch (b.type) {
    case "text":
      return b.text;
    case "data": {
      const meta = [b.id ? `id=${b.id}` : "", b.revision ? `revision=${b.revision}` : ""].filter(Boolean).join(", ");
      return `[data ${b.contentType}${meta ? ` (${meta})` : ""}]\n${JSON.stringify(b.data)}`;
    }
    case "image": {
      const size = b.size !== null ? `, ${b.size} bytes` : "";
      const alt = b.alt ? ` — ${b.alt}` : "";
      return `[image ${b.contentType}${size}${alt}]`;
    }
    case "fileRef": {
      const parts = [b.contentType, b.name ? `name=${b.name}` : "", b.revision ? `revision=${b.revision}` : ""].filter(Boolean).join(", ");
      return `[file ${b.id} (${parts})]`;
    }
    default:
      return null;
  }
}

const textOf = (blocks: Block[]) =>
  blocks
    .map(blockSummary)
    .filter((s): s is string => s !== null && s.length > 0)
    .join("\n\n")
    .trim();

function parseArgs(json: string): { [key: string]: unknown } {
  try {
    const value = JSON.parse(json) as unknown;
    return typeof value === "object" && value !== null && !Array.isArray(value) ? (value as { [key: string]: unknown }) : {};
  } catch {
    return {};
  }
}

const PATH_KEYS = ["path", "file_path", "filePath", "file", "notebook_path"];
const ARG_KEYS = ["command", "cmd", ...PATH_KEYS, "pattern", "query", "url", "description"];
const EDIT_TOOLS = /^(edit|write|multi_?edit|apply_?patch|create|str_replace.*|notebook_?edit)$/i;
const MAX_LIVE_PROGRESS_LINES = 6;

/** Keeps the newest `maxLines` lines of live tool progress so long outputs scroll forward. */
export function tailProgressLines(text: string, maxLines = MAX_LIVE_PROGRESS_LINES): string {
  const trimmed = text.trimEnd();
  if (!trimmed) return "";
  const lines = trimmed.split("\n");
  return lines.length <= maxLines ? trimmed : lines.slice(-maxLines).join("\n");
}

/** The main argument of a call, cut to one line. */
export function argumentOf(json: string): string {
  const args = parseArgs(json);
  for (const key of ARG_KEYS) {
    const value = args[key];
    if (typeof value === "string" && value.trim()) {
      const line = value.trim().split("\n")[0];
      return line.length > 120 ? `${line.slice(0, 119)}…` : line;
    }
  }
  return "";
}

/** The file that a call changes, when it is an edit or a write. */
export function pathOfCall(name: string, json: string): string | null {
  if (!EDIT_TOOLS.test(name)) return null;
  const args = parseArgs(json);
  for (const key of PATH_KEYS) {
    const value = args[key];
    if (typeof value === "string" && value.trim()) return value.trim();
  }
  return null;
}

/** `Worked 42s · 7 tools`, or `Working 18s · 4 tools` while the turn runs. */
export function workLabel(running: boolean, tools: number, ms: number | null, formatMs: (ms: number) => string): string {
  const verb = running ? "Working" : "Worked";
  const time = ms === null ? "" : ` ${formatMs(ms)}`;
  return `${verb}${time} · ${tools} ${tools === 1 ? "tool" : "tools"}`;
}

/** `Turn 1 · 42s`: the shell part of a footer. A product adds its facts after it. */
export function footerLabel(turn: TurnSummary, formatMs: (ms: number) => string): string {
  return turn.ms === null ? `Turn ${turn.index}` : `Turn ${turn.index} · ${formatMs(turn.ms)}`;
}

interface Turn {
  summary: TurnSummary;
  items: TranscriptItem[];
}

export interface FoldInput {
  session: Pick<SessionState, "rows" | "partial" | "running" | "notices">;
  /** The times of the turns that the client saw, by the id of their prompt. */
  durations?: ReadonlyMap<string, number>;
}

/** Folds the rows of a session into the items of the transcript. */
export function foldTranscript({ session, durations }: FoldInput): { items: TranscriptItem[]; turns: TurnSummary[] } {
  const turns: Turn[] = [];
  const open = () => {
    if (turns.length === 0) turns.push(newTurn("start", 1));
    return turns[turns.length - 1];
  };
  const newTurn = (key: string, index: number): Turn => ({
    summary: { index, key, open: false, tools: 0, paths: [], ms: durations?.get(key) ?? null },
    items: [],
  });
  const work = (turn: Turn) => {
    const last = turn.items[turn.items.length - 1];
    if (last && last.kind === "work") return last;
    const group: Extract<TranscriptItem, { kind: "work" }> = { kind: "work", id: `work-${turn.summary.key}-${turn.items.length}`, tools: [], running: false };
    turn.items.push(group);
    return group;
  };
  const blocks = (turn: Turn, id: string, views: BlockView[]) =>
    views.forEach((block, i) => turn.items.push({ kind: "block", id: `${id}-b${i}`, block }));

  for (const row of session.rows as Row[]) {
    if (row.type === "message") {
      const m: Message = row.message;
      if (m.role === "user") {
        turns.push(newTurn(m.id, turns.length + 1));
        open().items.push({ kind: "prompt", id: m.id, text: textOf(m.content) });
      } else {
        const text = textOf(m.content);
        if (text) open().items.push({ kind: "prose", id: m.id, text, streaming: false });
      }
    } else if (row.type === "call") {
      if (row.call.type !== "toolCall") continue;
      const turn = open();
      const group = work(turn);
      const running = row.result === null;
      const tail = running && row.progress?.text ? tailProgressLines(row.progress.text) : "";
      const progressText = tail ? tail : undefined;
      group.tools.push({
        id: row.call.id,
        name: row.call.name,
        argument: argumentOf(row.call.arguments),
        running,
        error: row.result?.isError ?? false,
        ...(progressText !== undefined ? { progressText } : {}),
      });
      turn.summary.tools++;
      const path = pathOfCall(row.call.name, row.call.arguments);
      if (path && !turn.summary.paths.includes(path)) turn.summary.paths.push(path);
      if (row.result) blocks(turn, row.result.id, row.result.uiBlocks);
      else if (row.progress && row.progress.uiBlocks.length > 0) {
        blocks(turn, `progress-${row.call.id}`, row.progress.uiBlocks);
      }
    } else {
      blocks(open(), row.message.id, row.message.uiBlocks);
    }
  }

  if (session.partial) {
    const text = textOf(session.partial.content);
    open().items.push({ kind: "prose", id: `partial-${session.partial.id}`, text, streaming: true });
  }
  if (session.running && turns.length) {
    const last = turns[turns.length - 1];
    last.summary.open = true;
    for (const item of last.items) if (item.kind === "work") item.running = item.tools.some((t) => t.running) || item === lastWork(last);
  }
  for (const turn of turns) for (const item of turn.items) if (item.kind === "work" && !turn.summary.open) item.running = false;

  const summaries = turns.map((t) => t.summary);

  const items: TranscriptItem[] = [];
  for (const turn of turns) {
    items.push(...turn.items);
    if (!turn.summary.open && turn.summary.key !== "start") items.push({ kind: "footer", id: `footer-${turn.summary.key}`, turn: turn.summary });
  }
  session.notices.forEach((text, i) => items.push({ kind: "notice", id: `notice-${i}`, text }));
  return { items, turns: summaries };
}

function lastWork(turn: Turn) {
  for (let i = turn.items.length - 1; i >= 0; i--) {
    const item = turn.items[i];
    if (item.kind === "work") return item;
    if (item.kind === "prose") return null;
  }
  return null;
}
