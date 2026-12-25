// Wire protocol 1 data shapes and tunnel contract (ADR 0019).
// Pure TypeScript with zero external package imports.

export type JsonValue =
  | null
  | boolean
  | number
  | string
  | JsonValue[]
  | { [key: string]: JsonValue };

export type JsonObject = { [key: string]: JsonValue };

/** Transport connection status emitted by the native Rust tunnel. */
export type TunnelStatus =
  | { kind: "starting" }
  | { kind: "connected"; extensions: string[]; remote: string | null }
  | { kind: "reconnecting" }
  | { kind: "refused"; server_protocol: number }
  | { kind: "closed"; code: number | null; will_reconnect: boolean }
  | { kind: "error"; reason: string; log_path?: string | null };

/**
 * Single ordered event stream from the native tunnel (ADR 0019 §2).
 * Every event carries a monotonic connection `epoch` so status transitions
 * and inbound frame batches can never reorder across async bridges.
 */
export type TunnelEvent =
  | { epoch: number; kind: "status"; status: TunnelStatus }
  | { epoch: number; kind: "frames"; frames: string[] };

/** Minimal transport tunnel owned by native Rust (or `FakeTunnel` in tests). */
export interface Tunnel {
  /**
   * Subscribe to the single ordered event stream. Returns an unsubscribe fn.
   * Implementations MUST replay the current connection status for the active
   * epoch on attach (before any frame of that epoch) so late subscribers never
   * see frames before `connected`. Each connection epoch belongs to at most
   * one `WireClient`; a replacement client requires a fresh epoch.
   */
  onEvent(listener: (event: TunnelEvent) => void): () => void;
  /**
   * Send outbound post-welcome JSON text frames for `epoch`.
   * Must not throw synchronously; report write failures via a status event.
   */
  send(epoch: number, frames: string[]): void;
  /** Terminate `epoch` due to a server protocol break and stop reconnecting. */
  breakConnection(epoch: number, reason: string): void;
}

// ---------------------------------------------------------------------------
// Messages, events, and session state
// ---------------------------------------------------------------------------

export type Role = "user" | "assistant" | "tool_result";

export type ContentBlock =
  | { type: "text"; text: string }
  | { type: "thinking"; thinking: string }
  | { type: "tool_call"; id: string; name: string; arguments: JsonObject }
  | { type: "unknown"; kind: string };

export interface Usage {
  input: number;
  output: number;
  cache_read: number;
  cache_write: number;
  cost: number | null;
  list: boolean;
  context_tokens: number | null;
  context_window: number | null;
}

export interface UsageTotals {
  input: number;
  output: number;
  cache_read: number;
  cache_write: number;
  cost: number | null;
  unknown: boolean;
  list: boolean;
}

export interface ContextEstimate {
  tokens: number | null;
  window: number | null;
  model: string | null;
  bytes: number;
}

export interface WireMessage {
  id: string;
  role: Role;
  content: ContentBlock[];
  model: string | null;
  stop_reason: string | null;
  tool_call_id: string | null;
  tool_name: string | null;
  is_error: boolean;
  usage: Usage | null;
  /** Raw checked UI block JSON objects (tool_result messages only, max 8). */
  ui_blocks: JsonObject[];
}

export interface WireQueue {
  steers: number;
  follow_ups: number;
  running: number;
  held: number;
  waiting: number;
}

export interface WireAsk {
  ask_id: string;
  call_id: string;
  tool: string;
  request: JsonObject;
}

export interface WireTurn {
  id: string;
  partial: WireMessage | null;
  elapsed_ms: number;
}

export interface WireSnapshot {
  instance_id: string;
  seq: number;
  messages: WireMessage[];
  older: number;
  turn: WireTurn | null;
  model: string;
  permission_mode: string | null;
  interaction_mode: string | null;
  queue: WireQueue;
  persisting: boolean;
  asks: WireAsk[];
  activated: string[];
  usage: UsageTotals;
  context: ContextEstimate | null;
}

export type Subscribed =
  | { kind: "snapshot"; snapshot: WireSnapshot }
  | { kind: "replay"; events: WireEvent[] };

export type MessageError =
  | { kind: "aborted" }
  | { kind: "failed"; text: string };

export type Delta =
  | { kind: "text"; text: string }
  | { kind: "thinking"; thinking: string }
  | { kind: "tool_call"; block: Extract<ContentBlock, { type: "tool_call" }> };

export type TurnOutcome =
  | { kind: "done" }
  | { kind: "aborted" }
  | { kind: "error"; text: string };

export type EventData =
  | { type: "turn_start" }
  | { type: "message_start"; message: WireMessage }
  | { type: "message_update"; delta: Delta }
  | { type: "message_end"; message: WireMessage; error: MessageError | null }
  | { type: "tool_execution_end"; message: WireMessage }
  | { type: "turn_end"; outcome: TurnOutcome }
  | { type: "queue_update"; queue: WireQueue }
  | { type: "queue_dropped"; messages: WireMessage[] }
  | { type: "model_change"; model: string }
  | { type: "resume_id" }
  | { type: "steer_unconfirmed"; message: WireMessage }
  | { type: "compaction"; tokens_after: number | null }
  | { type: "notice"; text: string }
  | { type: "ask"; ask: WireAsk }
  | { type: "ask_end"; ask_id: string; answered: boolean }
  | { type: "tools_change"; activated: string[] };

export interface WireEvent {
  session_id: string;
  instance_id: string;
  turn_id: string | null;
  seq: number;
  /** `null` for an unknown event type (moves `seq` only). */
  data: EventData | null;
}

/** Folded state of one followed session. Outlives connections. */
export interface SessionFoldState {
  instance_id: string | null;
  from_snapshot: boolean;
  seq: number;
  model: string;
  permission_mode: string | null;
  interaction_mode: string | null;
  queue: WireQueue;
  asks: WireAsk[];
  running: boolean;
  outcome: TurnOutcome | null;
  messages: WireMessage[];
  more: boolean;
  partial: WireMessage | null;
  notices: string[];
  usage: UsageTotals;
  context: ContextEstimate | null;
}

export type TranscriptRow =
  | { kind: "message"; message: WireMessage }
  | { kind: "call"; call: Extract<ContentBlock, { type: "tool_call" }>; result: WireMessage | null }
  | { kind: "orphan"; message: WireMessage };

// ---------------------------------------------------------------------------
// Live records feed
// ---------------------------------------------------------------------------

export type ParentKind = "child" | "thread";

export interface RecordParent {
  session: string;
  kind: ParentKind;
}

export type RecordStatus = "idle" | "running" | "waiting" | "stopped";
export type InboxState = "working" | "waiting" | "active" | "settled" | "archived";

export interface RecordInbox {
  pinned: boolean;
  snoozed_until: number | null;
  settled_at: number | null;
  archived_at: number | null;
  last_read_seq: number;
  state: InboxState;
  unread: boolean;
}

export interface SessionRecord {
  session: string;
  project: string | null;
  title: string;
  labels: string[];
  archived: boolean;
  created_at: number;
  updated_at: number;
  cwd: string | null;
  model: string;
  prompt: string;
  active_at: number;
  parent: RecordParent | null;
  status: RecordStatus;
  inbox: RecordInbox;
}

export type RecordChange =
  | { kind: "changed"; record: SessionRecord }
  | { kind: "removed"; session: string };

export type RecordFrame =
  | { kind: "change"; change: RecordChange }
  | { kind: "full"; records: SessionRecord[]; more: boolean };

export interface RecordsFeedState {
  rows: SessionRecord[];
  more: boolean;
  ended: boolean;
}

// ---------------------------------------------------------------------------
// Typed operation replies & server frames
// ---------------------------------------------------------------------------

export interface SavedSession {
  id: string;
  cwd: string | null;
  model: string;
  mtime: number;
  prompt: string;
}

export interface LiveSession {
  id: string;
  instance_id: string;
  cwd: string | null;
  model: string;
  running: boolean;
}

export type ProviderReason = "not_found" | "unauthenticated" | "no_models" | "unavailable";
export type Billing = "subscription" | "api" | "unknown";

export interface WireModelInfo {
  id: string;
  display_name: string;
  billing: Billing;
  context_window: number | null;
  effort_levels: string[];
  default_effort: string | null;
  legacy: boolean;
}

export interface WireProvider {
  id: string;
  harness: boolean;
  available: boolean;
  models: string[];
  model_info: WireModelInfo[];
  reason: ProviderReason | null;
}

export interface StartedWorktree {
  path: string;
  branch: string;
}

export interface SearchHit {
  id: string;
  cwd: string | null;
  model: string;
  mtime: number;
  snippet: string;
}

export interface WireWorktree {
  path: string;
  branch: string | null;
  head: string | null;
  dirty: number;
  ahead: number | null;
  behind: number | null;
}

export interface WireGitFile {
  path: string;
  status: "added" | "modified" | "deleted" | "untracked";
  added: number | null;
  removed: number | null;
}

export interface WireCheckpoint {
  turn_id: string;
  ref_name: string;
  sha: string;
  created_at: number;
}

export interface WirePairedPeer {
  kind: "client";
  name: string;
  created_at: number;
  connected: boolean;
}

export type WireReply =
  | { kind: "subscribe"; sub: string; subscribed: Subscribed }
  | { kind: "session"; session: string }
  | { kind: "worktree_session"; session: string; worktree: StartedWorktree }
  | { kind: "worktrees"; worktrees: WireWorktree[] }
  | { kind: "git_diff"; diff: string; truncated: boolean; files: WireGitFile[] }
  | { kind: "git_commit"; sha: string }
  | { kind: "git_push"; output: string }
  | { kind: "checkpoints_list"; checkpoints: WireCheckpoint[] }
  | { kind: "checkpoints_diff"; diff: string; truncated: boolean }
  | { kind: "checkpoints_restore"; turn_id: string }
  | { kind: "sessions_search"; items: SearchHit[] }
  | { kind: "aside"; text: string }
  | { kind: "handoff"; prompt: string; source_session: string }
  | { kind: "sessions_live"; sessions: LiveSession[] }
  | { kind: "providers"; providers: WireProvider[] }
  | { kind: "sessions_saved"; items: SavedSession[]; next: string | null }
  | { kind: "history"; messages: WireMessage[]; next: string | null }
  | { kind: "records"; records: SessionRecord[]; more: boolean }
  | { kind: "record"; record: SessionRecord }
  | { kind: "pair_created"; link: string; expires_ms: number }
  | { kind: "pair_list"; peers: WirePairedPeer[] }
  | { kind: "pair_revoked" }
  | { kind: "custom"; op: string; result: JsonObject }
  | { kind: "empty" };

export type SentOp =
  | { kind: "known"; op: string }
  | { kind: "custom"; op: string };

export type ServerFrame =
  | {
      type: "res";
      id: string;
      ok: true;
      reply: WireReply;
    }
  | {
      type: "res";
      id: string;
      ok: false;
      code: string;
      text: string;
    }
  | {
      type: "event";
      sub: string;
      event: WireEvent;
    }
  | {
      type: "session_end";
      sub: string;
      crashed: boolean;
    }
  | {
      type: "record";
      frame: RecordFrame;
    }
  | {
      type: "records_end";
    };

// ---------------------------------------------------------------------------
// Follow / reconciliation & client error types
// ---------------------------------------------------------------------------

export type FollowWait =
  | { kind: "connection" }
  | { kind: "ending" }
  | { kind: "places"; unwanted: string[] }
  | { kind: "requests" };

export type FollowHold = "ended" | "refused";

export type FollowState =
  | { kind: "unwanted" }
  | { kind: "live" }
  | { kind: "subscribing" }
  | { kind: "waiting"; wait: FollowWait }
  | { kind: "held"; hold: FollowHold };

/** Structured error thrown/rejected by `WireClient` requests. */
export class WireError extends Error {
  readonly code: string;
  readonly op: string;
  readonly unknownOutcome: boolean;

  constructor(code: string, message: string, op = "", unknownOutcome = false) {
    super(message);
    this.name = "WireError";
    this.code = code;
    this.op = op;
    this.unknownOutcome = unknownOutcome;
  }
}

/** Raised when an inbound server frame violates wire protocol 1. */
export class ProtocolBreakError extends Error {
  readonly reason: string;

  constructor(reason: string) {
    super(`wire protocol break: ${reason}`);
    this.name = "ProtocolBreakError";
    this.reason = reason;
  }
}
