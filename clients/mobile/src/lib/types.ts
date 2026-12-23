// The types of the Helyx client kit, as they cross the Expo bridge from the
// UniFFI bindings of `clients/rust/ffi/src/types.rs`. The native module
// encodes each record with the camelCase field names of the generated Swift
// and Kotlin types. A plain enum is its lowerCamel case name ("autoAcceptEdits").
// An enum with fields is an object whose `type` is the lowerCamel case name.
// A u64 crosses as a JS number.

import type { Billing, ProviderReason } from "../../../shared/models";

export interface Snapshot {
  line: string;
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
  worktrees: Worktree[];
  replies: WireReply[];
}

export interface LiveSession {
  id: string;
  instanceId: string;
  cwd: string | null;
  model: string;
  running: boolean;
}

export type ParentKind = "child" | "thread";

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
  owner: string;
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
  /** Legacy field from older native binaries before `billing`. */
  subscription?: boolean;
  contextWindow: number | null;
  effortLevels: string[];
  defaultEffort: string | null;
  legacy?: boolean;
}

export interface Worktree {
  path: string;
  branch: string | null;
  head: string | null;
  dirty: number;
  ahead: number | null;
  behind: number | null;
}

export type WireReply =
  | { type: "gitDiff"; send: number; diff: string; truncated: boolean; files: GitFile[] }
  | { type: "gitCommit"; sha: string }
  | { type: "gitPush"; output: string }
  | { type: "aside"; text: string }
  | { type: "handoff"; prompt: string; sourceSession: string }
  | { type: "sessionsSearch"; hits: SearchHit[] }
  | { type: "mobileManifest"; send: number; json: string }
  | { type: "transcript"; text: string }
  | { type: "checkpointsList"; send: number; checkpoints: Checkpoint[] }
  | { type: "checkpointsDiff"; send: number; diff: string; truncated: boolean }
  | { type: "checkpointsRestore"; turnId: string }
  /** The result of `Bridge.invokeOp`: `json` is the JSON text of the result object. */
  | { type: "custom"; send: number; op: string; json: string };

export interface GitFile {
  path: string;
  status: "added" | "modified" | "deleted" | "untracked" | string;
  added: number | null;
  removed: number | null;
}

export interface SearchHit {
  id: string;
  cwd: string | null;
  model: string;
  mtime: number;
  snippet: string;
}

export interface Checkpoint {
  turnId: string;
  refName: string;
  sha: string;
  createdAt: number;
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

export type DiffScope = "uncommitted" | "branch";

export interface NewWorktree {
  branch: string;
  base: string | null;
  startFromOrigin: boolean;
}

export interface Transcribe {
  mime: string | null;
  language: string | null;
  draft: string | null;
  cleanupModel: string | null;
}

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
  uiBlocks: Shown[];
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

export interface Shown {
  callId: string | null;
  key: string;
  block: BlockView;
}

export type Row =
  | { type: "message"; message: Message }
  | { type: "call"; call: Block; result: Message | null }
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
  | { type: "unknown"; kind: string };

/** A snapshot before the first change of the network layer. */
export const EMPTY_SNAPSHOT: Snapshot = {
  line: "Not connected",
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
  worktrees: [],
  replies: [],
};

/** The request of a new thread. A product adds its own fields through its start contribution. */
export interface StartRequest {
  cwd: string | null;
  prompt: string;
  model: string | null;
  effort: string | null;
  worktree?: NewWorktree | null;
  permission?: PermissionMode | null;
}
