// Wire protocol 1 constants and bounds (`test/fixtures/wire/bounds.json`).
// Checked against `test/fixtures/wire/bounds.json` by the conformance tests.

export const PROTOCOL = 1;

/** Largest client request frame in UTF-8 bytes (25 MiB). */
export const REQUEST_BYTES = 26_214_400;

/** Largest server frame in UTF-8 bytes (`server_frame_bytes`). */
export const SERVER_FRAME_BYTES = 1_611_661_312;

export const HELLO_MS = 5_000;
export const PING_MS = 15_000;
export const IDLE_MS = 45_000;

/** Maximum concurrent in-flight requests per connection. */
export const MAX_IN_FLIGHT = 16;

/** Maximum concurrent session subscriptions per connection. */
export const MAX_SUBSCRIPTIONS = 16;

/** Client sends an `ack` each time `seq` crosses a multiple of this value. */
export const ACK_EVERY = 1_024;

/** Maximum messages kept in the folded client transcript window. */
export const MAX_MESSAGES = 400;

/** Maximum notices kept per session. */
export const MAX_NOTICES = 64;

/** Maximum rows kept in the client records feed (`record_rows`). */
export const MAX_RECORD_ROWS = 1_024;

/** Largest JSON size of one result UI block in UTF-8 bytes. */
export const MAX_UI_BLOCK_BYTES = 65_536;

/** Maximum UI blocks attached to a single tool result message. */
export const MAX_RESULT_BLOCKS = 8;

/** Largest UI block kind name or wire ID in UTF-8 bytes. */
export const MAX_ID_BYTES = 64;

/** Largest effort string in UTF-8 bytes (`effort_bytes`). */
export const MAX_EFFORT_BYTES = 32;

/** Largest custom error code in ASCII bytes. */
export const MAX_CODE_BYTES = 64;

/** Largest custom op name in UTF-8 bytes. */
export const MAX_OP_BYTES = 128;

/** Maximum JSON values (including object keys) in outbound request params (`65_536 - 8`). */
export const MAX_PARAMS_VALUES = 65_536 - 8;

/** Maximum container nesting depth in outbound request params (leaves room for the `req` envelope within 64). */
export const MAX_PARAMS_DEPTH = 63;

/** Largest server extension deadline (300 s). */
export const MAX_CUSTOM_DEADLINE_MS = 300_000;

/** Default local custom op timeout: server max extension deadline plus 15 s transport margin (`socket.rs`). */
export const DEFAULT_CUSTOM_TIMEOUT_MS = MAX_CUSTOM_DEADLINE_MS + 15_000;

/** Default retry pause after `records_end` or transient `records.subscribe` refusal (`net.rs`). */
export const RECORDS_RETRY_MS = 1_000;

/** Bounded cache of locally expired custom request IDs so late replies are ignored cleanly. */
export const MAX_EXPIRED_IDS = 256;

/** Test provider never offered to users by client apps. */
export const HIDDEN_PROVIDER = "fake";

/** Per-operation server deadlines in milliseconds (`bounds.json` `deadlines_ms`). */
export const DEADLINES_MS: Readonly<Record<string, number>> = {
  default: 6_000,
  "sessions.saved": 10_000,
  subscribe: 5_000,
  abort: 46_000,
  stop: 77_000,
  "worktrees.list": 30_000,
  "worktrees.remove": 95_000,
  "git.diff": 65_000,
  "git.commit": 95_000,
  "git.push": 80_000,
  "checkpoints.list": 70_000,
  "checkpoints.diff": 160_000,
  "checkpoints.restore": 220_000,
  "session.aside": 35_000,
  "session.handoff": 35_000,
};

/** Known typed operations of wire protocol 1. */
export const OPS = [
  "sessions.live",
  "providers.list",
  "sessions.saved",
  "start",
  "resume",
  "subscribe",
  "unsubscribe",
  "history",
  "prompt",
  "steer",
  "follow_up",
  "abort",
  "set_model",
  "set_mode",
  "compact",
  "stop",
  "answer",
  "session.organize",
  "records.subscribe",
  "records.unsubscribe",
  "worktrees.list",
  "worktrees.remove",
  "git.diff",
  "git.commit",
  "git.push",
  "checkpoints.list",
  "checkpoints.diff",
  "checkpoints.restore",
  "sessions.search",
  "session.aside",
  "session.handoff",
  "pair.create",
  "pair.list",
  "pair.revoke",
  "push.register",
  "push.unregister",
] as const;

export type KnownOp = (typeof OPS)[number];

export const KNOWN_OPS_SET: ReadonlySet<string> = new Set(OPS);

/**
 * Optional extension ops whose typed replies the client knows, while still
 * accepting extension-specific error codes without breaking the connection.
 */
export const EXTENSION_OPS: ReadonlySet<string> = new Set([
  "worktrees.list",
  "worktrees.remove",
  "git.diff",
  "git.commit",
  "git.push",
  "checkpoints.list",
  "checkpoints.diff",
  "checkpoints.restore",
  "push.register",
  "push.unregister",
]);

/** Stream-control ops managed internally by `WireClient`; forbidden as custom ops. */
export const STREAM_OPS: ReadonlySet<string> = new Set([
  "subscribe",
  "unsubscribe",
  "records.subscribe",
  "records.unsubscribe",
]);

/** Core wire error codes in the exact order of `test/fixtures/wire/bounds.json`. */
export const ERROR_CODES = [
  "unknown_op",
  "bad_params",
  "busy",
  "timeout",
  "failed",
  "session_not_found",
  "too_many_sessions",
  "too_many_subscriptions",
  "unknown_sub",
  "instance_changed",
  "unknown_message",
  "invalid_cwd",
  "invalid_model_ref",
  "unknown_provider",
  "not_found",
  "start_failed",
  "invalid_utf8",
  "invalid_origin",
  "queue_full",
  "turn_running",
  "text_too_large",
  "invalid_answer",
  "not_waiting",
  "forbidden",
  "too_many_projects",
  "unknown_project",
  "too_many_schedules",
  "unknown_schedule",
  "too_many_event_subscriptions",
  "unknown_subscription",
  "too_many_links",
  "no_public_listener",
  "dirty_worktree",
  "unavailable",
] as const;

export const ERROR_CODES_SET: ReadonlySet<string> = new Set(ERROR_CODES);

/**
 * Server deadline in milliseconds for `op` (`null` for `start` / `resume`, which
 * wait for session open with no fixed deadline; `MAX_CUSTOM_DEADLINE_MS` for
 * custom extension ops).
 */
export function deadlineMs(op: string, isCustom = false): number | null {
  if (isCustom) return MAX_CUSTOM_DEADLINE_MS;
  if (op === "start" || op === "resume") return null;
  return DEADLINES_MS[op] ?? DEADLINES_MS.default;
}

/**
 * Returns true if `str` contains an unpaired UTF-16 surrogate (which would
 * fail strict UTF-8 / JSON decoding on the Elixir server with close code 4400).
 * Pure JS (does not require ES2024 `String.prototype.isWellFormed`).
 */
export function hasLoneSurrogate(str: string): boolean {
  for (let i = 0; i < str.length; i++) {
    const code = str.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      if (i + 1 >= str.length) return true;
      const next = str.charCodeAt(i + 1);
      if (next < 0xdc00 || next > 0xdfff) return true;
      i++;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      return true;
    }
  }
  return false;
}

/**
 * Exact UTF-8 byte length of a JS string without relying on `TextEncoder`
 * (works identically in Node, WKWebView, WebKitGTK, and Hermes).
 */
export function utf8ByteLength(str: string): number {
  let bytes = 0;
  for (let i = 0; i < str.length; i++) {
    const code = str.charCodeAt(i);
    if (code < 0x80) {
      bytes += 1;
    } else if (code < 0x800) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff) {
      // Surrogate pair encodes a 4-byte UTF-8 scalar if followed by low surrogate,
      // else lone surrogate encodes as U+FFFD (3 bytes) in UTF-8.
      if (i + 1 < str.length) {
        const next = str.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          bytes += 4;
          i++;
          continue;
        }
      }
      bytes += 3;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}
