// The view-model types that `src/lib/bridge.ts` projects from
// `clients/shared/wire/` (`WireClient`) for Mobile's `Store` and UI screens.

import type { Billing, ProviderReason } from "../../../shared/models";

export interface Snapshot {
  line: string;
  /** True when the underlying tunnel is connected and welcomed. */
  connected: boolean;
  /** Non-null when the tunnel reached a terminal error/refusal/close state. */
  terminalError?: string | null;
  /** Strictly monotonic connection epoch from the native tunnel (0 before connect). */
  epoch: number;
  /** Wire extensions advertised in `welcome.extensions` on the active connection. */
  extensions: string[];
  followLine: string | null;
  followed: string | null;
  live: LiveSession[];
  records: Record[];
  recordsMore: boolean;
  recordsFeed: boolean;
  saved: SavedSession[];
  savedNext: string | null;
  requests: RequestLine[];
  outcomes: Outcome[];
  session: SessionState | null;
  providers: Provider[];
  replies: WireReply[];
}

export interface LiveSession {
  id: string;
  instanceId: string;
  cwd: string | null;
  model: string;
  running: boolean;
}

export type ParentKind = "child" | "thread" | "fork";

export interface Record {
  session: string;
  title: string;
  prompt: string;
  cwd: string | null;
  model: string;
  status: Status;
  parent: string | null;
  parentKind: ParentKind | null;
  activeAt: number;
  project: string | null;
  labels: string[];
  archived: boolean;
  createdAt: number;
  updatedAt: number;
  inbox: Inbox;
}

export type InboxState = "working" | "waiting" | "active" | "settled" | "archived";

export interface Inbox {
  pinned: boolean;
  snoozedUntil: number | null;
  settledAt: number | null;
  archivedAt: number | null;
  lastReadSeq: number;
  state: InboxState;
  unread: boolean;
}

export interface Provider {
  id: string;
  harness: boolean;
  available: boolean;
  models: string[];
  modelInfo: ModelInfo[];
  reason?: ProviderReason | null;
}

export interface ModelInfo {
  id: string;
  displayName: string;
  billing?: Billing;
  contextWindow: number | null;
  effortLevels: string[];
  defaultEffort: string | null;
  legacy?: boolean;
}

export type WireReply =
  | { type: "started"; send: number; session: string }
  | { type: "aside"; text: string }
  | { type: "handoff"; prompt: string; sourceSession: string }
  | { type: "sessionsSearch"; hits: SearchHit[] }
  /** The result of `Bridge.invokeOp`: `json` is the JSON text of the result object. */
  | { type: "custom"; send: number; op: string; json: string };

export interface SearchHit {
  id: string;
  cwd: string | null;
  model: string;
  mtime: number;
  snippet: string;
}

export interface Route {
  host: string;
  port: number;
}

export type PermissionMode = "supervised" | "autoAcceptEdits" | "auto" | "fullAccess";
export type InteractionMode = "default" | "plan";

export type OrganizeAction =
  | { type: "pin" }
  | { type: "unpin" }
  | { type: "snooze"; until: number }
  | { type: "unsnooze" }
  | { type: "settle" }
  | { type: "reopen" }
  | { type: "archive" }
  | { type: "markRead"; seq: number | null };

export type Status = "idle" | "running" | "waiting" | "stopped";

export interface SavedSession {
  id: string;
  cwd: string | null;
  model: string;
  mtime: number;
  prompt: string;
}

export type RequestState =
  | { type: "pending" }
  | { type: "ok" }
  | { type: "error"; code: string; text: string }
  | { type: "unknown" };

export interface RequestLine {
  id: string;
  op: string;
  label: string;
  state: RequestState;
  send: number | null;
}

export type SendOutcome = { type: "pending" } | { type: "ok" } | { type: "failed"; reason: string };

export interface Outcome {
  send: number;
  outcome: SendOutcome;
}

export interface SessionState {
  instanceId: string | null;
  seq: number;
  model: string;
  running: boolean;
  more: boolean;
  queue: Queue;
  notices: string[];
  asks: Ask[];
  answering: string | null;
  rows: Row[];
  partial: Message | null;
  outcome: TurnOutcome | null;
  usage: Usage;
}

export type TurnOutcome = { type: "done" } | { type: "aborted" } | { type: "error"; text: string };

export interface Usage {
  input: number;
  output: number;
  cacheRead: number;
  cacheWrite: number;
  cost: number | null;
  contextTokens: number | null;
  contextWindow: number | null;
}

export interface Queue {
  steers: number;
  followUps: number;
  running: number;
  held: number;
  waiting: number;
}

export interface Ask {
  askId: string;
  callId: string;
  tool: string;
  request: BlockView;
}

export type BlockView =
  | { type: "form"; text: string; questions: FormQuestion[] }
  | { type: "approval"; text: string; tool: string; provider: string | null; arguments: string }
  | {
      type: "diff";
      text: string;
      path: string;
      added: number;
      removed: number;
      hunks: DiffHunk[];
      omittedLines: number;
      cut: boolean;
    }
  | { type: "secret"; text: string; label: string; hint: string | null; delivery: string }
  | { type: "html"; text: string; title: string; html: string; height: number; cut?: boolean }
  | {
      type: "code_trace";
      text: string;
      durationMs: number;
      total: number;
      failed: number;
      calls: { name: string; count: number; ok: number; error: number; ms: number }[];
      cut?: boolean;
    }
  | { type: "ui"; text: string; version: number; block: { [key: string]: unknown } }
  | { type: "text"; kind: string; text: string };

export interface DiffHunk {
  oldStart: number;
  oldLines: number;
  newStart: number;
  newLines: number;
  lines: DiffLine[];
}

export type DiffLineKind = "context" | "removed" | "added";

export interface DiffLine {
  kind: DiffLineKind;
  text: string;
  old: number | null;
  new: number | null;
}

export interface FormQuestion {
  question: string;
  header: string;
  options: FormOption[];
  multiSelect: boolean;
}

export interface FormOption {
  label: string;
  description: string;
}

export interface FormAnswerItem {
  selected: string[];
  other: string | null;
}

export type AskAnswer =
  | { type: "approval"; allow: boolean }
  | { type: "form"; items: FormAnswerItem[] }
  | { type: "secret"; value: string }
  | { type: "cancel" };

export interface ToolProgress {
  callId: string;
  tool: string;
  parentCallId: string | null;
  text: string | null;
  uiBlocks: BlockView[];
}

export type Row =
  | { type: "message"; message: Message }
  | { type: "call"; call: Block; result: Message | null; progress?: ToolProgress | null }
  | { type: "orphan"; message: Message };

export type Role = "user" | "assistant" | "toolResult";

export interface Message {
  id: string;
  role: Role;
  content: Block[];
  model: string | null;
  stopReason: string | null;
  toolCallId: string | null;
  toolName: string | null;
  isError: boolean;
  uiBlocks: BlockView[];
}

export type Block =
  | { type: "text"; text: string }
  | { type: "thinking"; text: string }
  | { type: "toolCall"; id: string; name: string; arguments: string }
  | { type: "data"; contentType: string; data: unknown; id: string | null; revision: string | null }
  | {
      type: "image";
      contentType: string;
      data: string;
      size: number | null;
      id: string | null;
      revision: string | null;
      alt: string | null;
    }
  | {
      type: "fileRef";
      id: string;
      contentType: string;
      size: number | null;
      revision: string | null;
      name: string | null;
    }
  | { type: "unknown"; kind: string };

/** A snapshot before the first change of the network layer. */
export const EMPTY_SNAPSHOT: Snapshot = {
  line: "Not connected",
  connected: false,
  epoch: 0,
  extensions: [],
  followLine: null,
  followed: null,
  live: [],
  records: [],
  recordsMore: false,
  recordsFeed: false,
  saved: [],
  savedNext: null,
  requests: [],
  outcomes: [],
  session: null,
  providers: [],
  replies: [],
};

/** The request of a new thread. A product adds its own fields through its start contribution. */
export interface StartRequest {
  cwd: string | null;
  prompt: string;
  model: string | null;
  effort: string | null;
  permission?: PermissionMode | null;
  /** Additional start parameters contributed by a product extension (e.g. `worktree`). */
  extra?: { [key: string]: unknown };
}
