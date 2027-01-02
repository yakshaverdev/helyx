// Post-welcome wire protocol 1 frame parsers.
// Any schema violation throws `ProtocolBreakError`.

import {
  ERROR_CODES_SET,
  EXTENSION_OPS,
  MAX_CODE_BYTES,
  MAX_ID_BYTES,
  MAX_RESULT_BLOCKS,
  SERVER_FRAME_BYTES,
  hasLoneSurrogate,
  utf8ByteLength,
} from "./bounds";
import {
  asNonNegNumber,
  asObject,
  broken,
  checkUiBlock,
  checkUiBlockEnvelope,
  hasKey,
  optBool,
  optInt,
  optOneOf,
  optString,
  optional,
  reqBool,
  reqField,
  reqId,
  reqInt,
  reqIntOrNull,
  reqListOf,
  reqOneOf,
  reqSeq,
  reqString,
  reqStringOrNull,
  reqStrings,
} from "./check";
import type {
  Billing,
  ContentBlock,
  ContextEstimate,
  Delta,
  EventData,
  InboxState,
  JsonObject,
  JsonValue,
  LiveSession,
  MessageError,
  ProviderReason,
  RecordFrame,
  RecordInbox,
  RecordParent,
  RecordStatus,
  Role,
  SavedSession,
  SearchHit,
  SentOp,
  ServerFrame,
  SessionRecord,
  Subscribed,
  ToolProgress,
  TurnOutcome,
  Usage,
  UsageTotals,
  WireAsk,
  WireEvent,
  WireMessage,
  WireModelInfo,
  WirePairedPeer,
  WireProvider,
  WireQueue,
  WireReply,
  WireSnapshot,
  WireTurn,
} from "./types";

const ROLES = ["user", "assistant", "tool_result"] as const;
const STOP_REASONS = ["end_turn", "tool_use", "max_tokens", "refused", "aborted", "error"] as const;
const ORIGIN_KINDS = ["user", "background", "product", "hook"] as const;
const COST_KINDS = ["list", "billed"] as const;
const PERMISSION_MODES = ["supervised", "auto_accept_edits", "auto", "full_access"] as const;
const INTERACTION_MODES = ["default", "plan"] as const;
const BILLINGS = ["subscription", "api", "unknown"] as const;
const PROVIDER_KINDS = ["api", "harness"] as const;
const PROVIDER_REASONS = ["not_found", "unauthenticated", "no_models", "unavailable"] as const;
const RECORD_STATUSES = ["idle", "running", "waiting", "stopped"] as const;
const INBOX_STATES = ["working", "waiting", "active", "settled", "archived"] as const;
const PARENT_KINDS = ["child", "thread", "fork"] as const;
const RECORD_CHANGE_KINDS = ["new", "changed", "removed"] as const;

/** Decodes a raw JSON text frame within `maxBytes` (`SERVER_FRAME_BYTES`). */
export function decodeFrameJson(text: string, maxBytes = SERVER_FRAME_BYTES): unknown {
  // Each UTF-16 code unit encodes to at most 3 UTF-8 bytes; skip scanning when worst-case fits.
  if (text.length * 3 > maxBytes && utf8ByteLength(text) > maxBytes) broken("frame size");
  try {
    return JSON.parse(text);
  } catch {
    broken("json");
  }
}

/** Parses a post-welcome server frame (`res`, `event`, `session_end`, `record`, `records`, `records_end`). */
export function parseServerFrame(
  value: unknown,
  opOf: (id: string) => SentOp | null | undefined,
): ServerFrame {
  const map = asObject(value, "frame");
  const type = reqString(map, "type", "frame type");

  switch (type) {
    case "res": {
      const id = reqId(map, "id", "res id");
      const sent = opOf(id);
      if (!sent) broken("res of no request");
      const ok = reqBool(map, "ok", "res ok");
      if (ok) {
        const result = asObject(reqField(map, "result", "res result"), "res result");
        const reply: WireReply =
          sent.kind === "custom"
            ? { kind: "custom", op: sent.op, result }
            : parseReply(sent.op, result);
        return { type: "res", id, ok: true, reply };
      }
      const error = asObject(reqField(map, "error", "res error"), "res error");
      const code =
        sent.kind === "custom" || EXTENSION_OPS.has(sent.op)
          ? parseCustomErrorCode(error)
          : parseCoreErrorCode(error);
      const text = reqString(error, "text", "res error text");
      return { type: "res", id, ok: false, code, text };
    }
    case "event":
      return {
        type: "event",
        sub: reqString(map, "sub", "event sub"),
        event: parseEvent(reqField(map, "event", "event")),
      };
    case "session_end": {
      const sub = reqString(map, "sub", "session_end sub");
      const reason = reqOneOf(map, "reason", ["stopped", "crashed"] as const, "session_end reason");
      return { type: "session_end", sub, crashed: reason === "crashed" };
    }
    case "record":
    case "records":
      return { type: "record", frame: parseRecordFrame(map) };
    case "records_end":
      return { type: "records_end" };
    default:
      broken("frame type");
  }
}

function parseCoreErrorCode(error: JsonObject): string {
  const code = reqString(error, "code", "res error code");
  if (!ERROR_CODES_SET.has(code)) broken("res error code");
  return code;
}

/**
 * Extension / custom error code: 1..64 printable non-space ASCII bytes without `:`.
 * Non-conforming extension codes degrade to `"failed"` rather than dropping the connection.
 */
function parseCustomErrorCode(error: JsonObject): string {
  const code = reqString(error, "code", "res error code");
  if (code.length === 0 || code.length > MAX_CODE_BYTES) return "failed";
  for (let i = 0; i < code.length; i++) {
    const c = code.charCodeAt(i);
    if (c < 0x21 || c > 0x7e || c === 0x3a) return "failed";
  }
  return code;
}

// ---------------------------------------------------------------------------
// Usage & messages
// ---------------------------------------------------------------------------

export function parseUsage(value: unknown): Usage {
  const map = asObject(value, "usage");
  const rawCost = optional(map, "cost");
  return {
    input: reqInt(map, "input", "usage"),
    output: reqInt(map, "output", "usage"),
    cache_read: reqInt(map, "cache_read", "usage"),
    cache_write: reqInt(map, "cache_write", "usage"),
    cost: rawCost === undefined ? null : asNonNegNumber(rawCost, "usage cost"),
    list: optOneOf(map, "cost_kind", COST_KINDS, "usage cost_kind") === "list",
    context_tokens: optInt(map, "context_tokens", "usage context"),
    context_window: optInt(map, "context_window", "usage context"),
  };
}

export function parseUsageTotals(value: unknown): UsageTotals {
  const map = asObject(value, "usage totals");
  const rawCost = reqField(map, "cost", "usage totals");
  return {
    input: reqInt(map, "input", "usage totals"),
    output: reqInt(map, "output", "usage totals"),
    cache_read: reqInt(map, "cache_read", "usage totals"),
    cache_write: reqInt(map, "cache_write", "usage totals"),
    cost: rawCost === null ? null : asNonNegNumber(rawCost, "usage totals"),
    unknown: reqBool(map, "unknown", "usage totals"),
    list: reqBool(map, "list", "usage totals"),
  };
}

export function parseContext(value: unknown): ContextEstimate {
  const map = asObject(value, "snapshot context");
  return {
    tokens: reqIntOrNull(map, "tokens", "snapshot context"),
    window: reqIntOrNull(map, "window", "snapshot context"),
    model: reqStringOrNull(map, "model", "snapshot context"),
    bytes: reqInt(map, "bytes", "snapshot context"),
  };
}

export function parseToolCall(map: JsonObject): Extract<ContentBlock, { type: "tool_call" }> {
  reqOneOf(map, "type", ["tool_call"] as const, "tool_call");
  return {
    type: "tool_call",
    id: reqString(map, "id", "tool_call"),
    name: reqString(map, "name", "tool_call"),
    arguments: asObject(reqField(map, "arguments", "tool_call"), "tool_call"),
  };
}

const MAX_DATA_DEPTH = 64;
const MAX_IMAGE_B64_BYTES = Math.ceil(1_048_576 / 3) * 4;
const MAX_META_BYTES = 256;
const MAX_ALT_BYTES = 512;
const ALLOWED_IMAGE_TYPES = new Set(["image/png", "image/jpeg", "image/webp", "image/gif"]);

/** Iterative depth check so deeply nested JSON cannot overflow the JS stack. */
function checkJsonDepth(root: unknown, maxDepth: number, where: string): void {
  const stack: Array<[unknown, number]> = [[root, 0]];
  while (stack.length > 0) {
    const [val, depth] = stack.pop()!;
    if (depth > maxDepth) broken(where);
    if (Array.isArray(val)) {
      if (depth + 1 > maxDepth && val.length > 0) broken(where);
      for (let i = 0; i < val.length; i++) {
        const item = val[i];
        if (item !== null && typeof item === "object") stack.push([item, depth + 1]);
      }
    } else if (val !== null && typeof val === "object") {
      const entries = Object.values(val as Record<string, unknown>);
      if (depth + 1 > maxDepth && entries.length > 0) broken(where);
      for (let i = 0; i < entries.length; i++) {
        const item = entries[i];
        if (item !== null && typeof item === "object") stack.push([item, depth + 1]);
      }
    }
  }
}

function checkBoundedString(val: string, maxBytes: number, where: string): string {
  if (utf8ByteLength(val) > maxBytes) broken(where);
  return val;
}

export function parseBlock(value: unknown): ContentBlock {
  const map = asObject(value, "block");
  const kind = reqString(map, "type", "block type");
  switch (kind) {
    case "text":
      return { type: "text", text: reqString(map, "text", "text block") };
    case "thinking":
      return { type: "thinking", thinking: reqString(map, "thinking", "thinking block") };
    case "tool_call":
      return parseToolCall(map);
    case "data": {
      const data = reqField(map, "data", "data block");
      checkJsonDepth(data, MAX_DATA_DEPTH, "data block");
      const content_type = optional(map, "content_type") !== undefined
        ? checkBoundedString(reqString(map, "content_type", "data block"), MAX_META_BYTES, "data block")
        : "application/json";
      const id = optional(map, "id") !== undefined
        ? checkBoundedString(reqString(map, "id", "data block"), MAX_META_BYTES, "data block")
        : undefined;
      const revision = optional(map, "revision") !== undefined
        ? checkBoundedString(reqString(map, "revision", "data block"), MAX_META_BYTES, "data block")
        : undefined;
      return {
        type: "data",
        content_type,
        data: data as JsonValue,
        ...(id !== undefined ? { id } : {}),
        ...(revision !== undefined ? { revision } : {}),
      };
    }
    case "image": {
      const content_type = reqString(map, "content_type", "image block").toLowerCase();
      if (!ALLOWED_IMAGE_TYPES.has(content_type)) broken("image block");
      const data = reqString(map, "data", "image block");
      if (data.length === 0 || utf8ByteLength(data) > MAX_IMAGE_B64_BYTES) broken("image block");
      const size = optional(map, "size") !== undefined ? reqInt(map, "size", "image block") : undefined;
      if (size !== undefined && (size < 1 || size > 1_048_576)) broken("image block");
      const id = optional(map, "id") !== undefined
        ? checkBoundedString(reqString(map, "id", "image block"), MAX_META_BYTES, "image block")
        : undefined;
      const revision = optional(map, "revision") !== undefined
        ? checkBoundedString(reqString(map, "revision", "image block"), MAX_META_BYTES, "image block")
        : undefined;
      const alt = optional(map, "alt") !== undefined
        ? checkBoundedString(reqString(map, "alt", "image block"), MAX_ALT_BYTES, "image block")
        : undefined;
      return {
        type: "image",
        content_type,
        data,
        ...(size !== undefined ? { size } : {}),
        ...(id !== undefined ? { id } : {}),
        ...(revision !== undefined ? { revision } : {}),
        ...(alt !== undefined ? { alt } : {}),
      };
    }
    case "file_ref": {
      const id = checkBoundedString(reqString(map, "id", "file_ref block"), MAX_META_BYTES, "file_ref block");
      const content_type = checkBoundedString(reqString(map, "content_type", "file_ref block"), MAX_META_BYTES, "file_ref block");
      const size = optional(map, "size") !== undefined ? reqInt(map, "size", "file_ref block") : undefined;
      if (size !== undefined && size < 0) broken("file_ref block");
      const revision = optional(map, "revision") !== undefined
        ? checkBoundedString(reqString(map, "revision", "file_ref block"), MAX_META_BYTES, "file_ref block")
        : undefined;
      const name = optional(map, "name") !== undefined
        ? checkBoundedString(reqString(map, "name", "file_ref block"), MAX_META_BYTES, "file_ref block")
        : undefined;
      return {
        type: "file_ref",
        id,
        content_type,
        ...(size !== undefined ? { size } : {}),
        ...(revision !== undefined ? { revision } : {}),
        ...(name !== undefined ? { name } : {}),
      };
    }
    default:
      return { type: "unknown", kind };
  }
}

function parseOptExecutionId(map: JsonObject, key: string, what: string): string | undefined {
  const raw = optional(map, key);
  if (raw === undefined) return undefined;
  if (typeof raw !== "string") broken(what);
  const len = utf8ByteLength(raw);
  if (len < 1 || len > MAX_ID_BYTES || hasLoneSurrogate(raw) || raw.includes("\0")) {
    broken(what);
  }
  return raw;
}

export function parseMessage(value: unknown): WireMessage {
  const map = asObject(value, "message");
  const role: Role = reqOneOf(map, "role", ROLES, "message role");

  const rawOrigin = optional(map, "origin");
  if (rawOrigin !== undefined) {
    const origin = asObject(rawOrigin, "message origin");
    reqOneOf(origin, "kind", ORIGIN_KINDS, "message origin");
    reqStringOrNull(origin, "id", "message origin");
  }

  const rawUsage = optional(map, "usage");
  const usage = rawUsage === undefined ? null : parseUsage(rawUsage);

  const rawUiBlocks = optional(map, "ui_blocks");
  let uiBlocks: JsonObject[] = [];
  if (rawUiBlocks !== undefined) {
    if (role !== "tool_result" || !Array.isArray(rawUiBlocks) || rawUiBlocks.length > MAX_RESULT_BLOCKS) {
      broken("message ui_blocks");
    }
    uiBlocks = rawUiBlocks.map(checkUiBlock);
  }

  const execution_id = parseOptExecutionId(map, "execution_id", "message execution_id");

  return {
    id: reqString(map, "id", "message id"),
    role,
    content: reqListOf(map, "content", "message content", parseBlock),
    model: optString(map, "model", "message field"),
    stop_reason: optOneOf(map, "stop_reason", STOP_REASONS, "stop_reason"),
    tool_call_id: optString(map, "tool_call_id", "message field"),
    tool_name: optString(map, "tool_name", "message field"),
    ...(execution_id !== undefined ? { execution_id } : {}),
    is_error: optBool(map, "is_error", "is_error"),
    usage,
    ui_blocks: uiBlocks,
  };
}

function parseMessageWithRole(data: JsonObject, role: Role, what: string): WireMessage {
  const msg = parseMessage(reqField(data, "message", what));
  if (msg.role !== role) broken(what);
  return msg;
}

export function parseQueue(map: JsonObject): WireQueue {
  return {
    steers: reqInt(map, "steers", "queue"),
    follow_ups: reqInt(map, "follow_ups", "queue"),
    running: reqInt(map, "running", "queue"),
    held: reqInt(map, "held", "queue"),
    waiting: reqInt(map, "waiting", "queue"),
  };
}

export function parseAsk(map: JsonObject): WireAsk {
  const request = asObject(reqField(map, "request", "ask"), "ask request");
  if (hasKey(request, "kind")) {
    checkUiBlockEnvelope(request);
  }
  const execution_id = parseOptExecutionId(map, "execution_id", "ask execution_id");
  const parent_execution_id = parseOptExecutionId(map, "parent_execution_id", "ask parent_execution_id");
  return {
    ask_id: reqString(map, "ask_id", "ask"),
    call_id: reqString(map, "call_id", "ask"),
    ...(execution_id !== undefined ? { execution_id } : {}),
    ...(parent_execution_id !== undefined ? { parent_execution_id } : {}),
    tool: reqString(map, "tool", "ask"),
    request,
  };
}

export function parseSnapshot(value: unknown): WireSnapshot {
  const map = asObject(value, "snapshot");

  const rawTurn = reqField(map, "turn", "snapshot turn");
  let turn: WireTurn | null = null;
  if (rawTurn !== null) {
    const t = asObject(rawTurn, "snapshot turn");
    const rawPartial = reqField(t, "partial", "snapshot turn");
    let partial: WireMessage | null = null;
    if (rawPartial !== null) {
      const msg = parseMessage(rawPartial);
      if (msg.role !== "assistant") broken("snapshot partial");
      partial = msg;
    }
    const suspended = optional(t, "suspended");
    if (suspended !== undefined && typeof suspended !== "boolean") broken("snapshot turn suspended");
    turn = {
      id: reqString(t, "id", "snapshot turn"),
      partial,
      elapsed_ms: reqInt(t, "elapsed_ms", "snapshot turn"),
      ...(suspended !== undefined ? { suspended } : {}),
    };
  }

  const rawContext = reqField(map, "context", "snapshot context");
  const context = rawContext === null ? null : parseContext(rawContext);

  return {
    instance_id: reqString(map, "instance_id", "snapshot"),
    seq: reqSeq(map, "seq", "snapshot seq"),
    messages: reqListOf(map, "messages", "snapshot messages", parseMessage),
    older: reqInt(map, "older", "snapshot older"),
    turn,
    model: reqString(map, "model", "snapshot model"),
    permission_mode: optOneOf(map, "permission_mode", PERMISSION_MODES, "snapshot permission mode"),
    interaction_mode: optOneOf(map, "interaction_mode", INTERACTION_MODES, "snapshot interaction mode"),
    queue: parseQueue(asObject(reqField(map, "queue", "snapshot queue"), "queue")),
    persisting: reqBool(map, "persisting", "snapshot persisting"),
    asks: reqListOf(map, "asks", "snapshot asks", (v) => parseAsk(asObject(v, "ask"))),
    activated: reqStrings(map, "activated", "snapshot activated"),
    usage: parseUsageTotals(reqField(map, "usage", "snapshot usage")),
    context,
  };
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

function parseMessageError(value: unknown): MessageError {
  const err = asObject(value, "message_end error");
  const kind = reqOneOf(err, "kind", ["aborted", "failed"] as const, "message_end error");
  if (kind === "aborted") return { kind: "aborted" };
  return { kind: "failed", text: reqString(err, "text", "message_end error") };
}

function parseDelta(data: JsonObject): Delta {
  const present: string[] = [];
  if (hasKey(data, "text_delta")) present.push("text_delta");
  if (hasKey(data, "thinking_delta")) present.push("thinking_delta");
  if (hasKey(data, "tool_call")) present.push("tool_call");
  if (present.length !== 1) broken("message_update");
  const key = present[0];
  if (key === "text_delta") return { kind: "text", text: reqString(data, "text_delta", "text_delta") };
  if (key === "thinking_delta") return { kind: "thinking", thinking: reqString(data, "thinking_delta", "thinking_delta") };
  return { kind: "tool_call", block: parseToolCall(asObject(reqField(data, "tool_call", "tool_call"), "tool_call")) };
}

const MAX_PROGRESS_TEXT_BYTES = 16_384;

function parseToolProgress(data: JsonObject): ToolProgress {
  const call_id = reqString(data, "call_id", "tool_execution_update");
  const tool = reqString(data, "tool", "tool_execution_update");
  if (call_id.length === 0 || tool.length === 0 || hasLoneSurrogate(call_id) || hasLoneSurrogate(tool)) {
    broken("tool_execution_update");
  }

  const execution_id = parseOptExecutionId(data, "execution_id", "tool_execution_update");
  const parent_execution_id = parseOptExecutionId(
    data,
    "parent_execution_id",
    "tool_execution_update",
  );

  const rawParent = optional(data, "parent_call_id");
  let parent_call_id: string | null = null;
  if (rawParent !== undefined) {
    parent_call_id = reqString(data, "parent_call_id", "tool_execution_update");
    if (parent_call_id.length === 0 || hasLoneSurrogate(parent_call_id)) broken("tool_execution_update");
  }

  const rawText = optional(data, "text");
  let text: string | null = null;
  if (rawText !== undefined) {
    text = reqString(data, "text", "tool_execution_update");
    if (text.length === 0 || hasLoneSurrogate(text) || utf8ByteLength(text) > MAX_PROGRESS_TEXT_BYTES) {
      broken("tool_execution_update");
    }
  }

  const rawUiBlocks = optional(data, "ui_blocks");
  let ui_blocks: JsonObject[] = [];
  if (rawUiBlocks !== undefined) {
    if (!Array.isArray(rawUiBlocks) || rawUiBlocks.length === 0 || rawUiBlocks.length > MAX_RESULT_BLOCKS) {
      broken("tool_execution_update");
    }
    ui_blocks = rawUiBlocks.map(checkUiBlock);
  }

  if (text === null && ui_blocks.length === 0) broken("tool_execution_update");
  return {
    call_id,
    tool,
    ...(execution_id !== undefined ? { execution_id } : {}),
    ...(parent_execution_id !== undefined ? { parent_execution_id } : {}),
    parent_call_id,
    text,
    ui_blocks,
  };
}

function parseEventData(kind: string, data: JsonObject): EventData | null {
  switch (kind) {
    case "turn_start":
      optOneOf(data, "origin", ["provider", "compaction"] as const, "turn_start origin");
      return { type: "turn_start" };
    case "turn_suspended": {
      const reason = reqOneOf(data, "reason", ["tool", "ask"] as const, "turn_suspended reason");
      const count = reqInt(data, "count", "turn_suspended count");
      if (count < 1) broken("turn_suspended count");
      return { type: "turn_suspended", reason, count };
    }
    case "message_start":
      return { type: "message_start", message: parseMessage(reqField(data, "message", "message_start")) };
    case "message_update":
      return { type: "message_update", delta: parseDelta(data) };
    case "message_end": {
      const rawErr = optional(data, "error");
      return {
        type: "message_end",
        message: parseMessage(reqField(data, "message", "message_end")),
        error: rawErr === undefined ? null : parseMessageError(rawErr),
      };
    }
    case "tool_execution_update":
      return { type: "tool_execution_update", progress: parseToolProgress(data) };
    case "tool_execution_end":
      return { type: "tool_execution_end", message: parseMessageWithRole(data, "tool_result", "tool_execution_end") };
    case "turn_end": {
      const outcomeKind = reqOneOf(data, "outcome", ["done", "aborted", "error"] as const, "turn_end");
      const outcome: TurnOutcome =
        outcomeKind === "done"
          ? { kind: "done" }
          : outcomeKind === "aborted"
            ? { kind: "aborted" }
            : { kind: "error", text: reqString(data, "error", "turn_end error") };
      return { type: "turn_end", outcome };
    }
    case "queue_update":
      return { type: "queue_update", queue: parseQueue(data) };
    case "queue_dropped":
      return {
        type: "queue_dropped",
        messages: reqListOf(data, "messages", "queue_dropped", (v) => {
          const msg = parseMessage(v);
          if (msg.role !== "user") broken("queue_dropped");
          return msg;
        }),
      };
    case "model_change":
      return { type: "model_change", model: reqString(data, "model", "model_change") };
    case "resume_id":
      reqString(data, "provider", "resume_id");
      reqString(data, "resume_id", "resume_id");
      reqBool(data, "lost", "resume_id");
      reqInt(data, "cut", "resume_id");
      return { type: "resume_id" };
    case "steer_unconfirmed":
      return { type: "steer_unconfirmed", message: parseMessageWithRole(data, "user", "steer_unconfirmed") };
    case "compaction": {
      reqOneOf(data, "trigger", ["manual", "auto"] as const, "compaction");
      reqIntOrNull(data, "tokens_before", "compaction");
      const tokens_after = reqIntOrNull(data, "tokens_after", "compaction");
      return { type: "compaction", tokens_after };
    }
    case "notice":
      return { type: "notice", text: reqString(data, "text", "notice") };
    case "ask":
      return { type: "ask", ask: parseAsk(data) };
    case "ask_end":
      return {
        type: "ask_end",
        ask_id: reqString(data, "ask_id", "ask_end"),
        answered: reqOneOf(data, "outcome", ["answered", "ended"] as const, "ask_end") === "answered",
      };
    case "tools_change":
      return { type: "tools_change", activated: reqStrings(data, "activated", "tools_change") };
    default:
      return null;
  }
}

export function parseEvent(value: unknown): WireEvent {
  const map = asObject(value, "event");
  const kind = reqString(map, "type", "event type");
  const data = asObject(reqField(map, "data", "event data"), "event data");
  return {
    session_id: reqString(map, "session_id", "event session_id"),
    instance_id: reqString(map, "instance_id", "event instance_id"),
    turn_id: reqStringOrNull(map, "turn_id", "event turn_id"),
    seq: reqSeq(map, "seq", "event seq"),
    data: parseEventData(kind, data),
  };
}

// ---------------------------------------------------------------------------
// Live records feed
// ---------------------------------------------------------------------------

function parseRecordParent(value: unknown): RecordParent | null {
  if (value === null) return null;
  const map = asObject(value, "record parent");
  return {
    session: reqId(map, "session", "record parent"),
    kind: reqOneOf(map, "kind", PARENT_KINDS, "record parent"),
  };
}

function parseRecordInbox(map: JsonObject): RecordInbox {
  const state: InboxState = reqOneOf(map, "inbox", INBOX_STATES, "record");
  return {
    pinned: reqBool(map, "pinned", "record"),
    snoozed_until: reqIntOrNull(map, "snoozed_until", "record"),
    settled_at: reqIntOrNull(map, "settled_at", "record"),
    archived_at: reqIntOrNull(map, "archived_at", "record"),
    last_read_seq: reqInt(map, "last_read_seq", "record"),
    state,
    unread: reqBool(map, "unread", "record"),
  };
}

export function parseRecord(value: unknown): SessionRecord {
  const map = asObject(value, "record");
  const status: RecordStatus = reqOneOf(map, "status", RECORD_STATUSES, "record");
  return {
    session: reqId(map, "session", "record"),
    project: reqStringOrNull(map, "project", "record"),
    title: reqString(map, "title", "record"),
    labels: reqStrings(map, "labels", "record"),
    archived: reqBool(map, "archived", "record"),
    created_at: reqInt(map, "created_at", "record"),
    updated_at: reqInt(map, "updated_at", "record"),
    cwd: reqStringOrNull(map, "cwd", "record"),
    model: reqString(map, "model", "record"),
    prompt: reqString(map, "prompt", "record"),
    active_at: reqInt(map, "active_at", "record"),
    parent: parseRecordParent(reqField(map, "parent", "record")),
    status,
    inbox: parseRecordInbox(map),
  };
}

export function parseRecordFrame(value: unknown): RecordFrame {
  const map = asObject(value, "record frame");
  const type = reqString(map, "type", "record frame");
  if (type === "record") {
    const change = asObject(reqField(map, "change", "record change"), "record change");
    const kind = reqOneOf(change, "kind", RECORD_CHANGE_KINDS, "record change");
    if (kind === "removed") {
      return { kind: "change", change: { kind: "removed", session: reqId(change, "session", "record change") } };
    }
    return {
      kind: "change",
      change: { kind: "changed", record: parseRecord(reqField(change, "record", "record change")) },
    };
  }
  if (type === "records") {
    return {
      kind: "full",
      records: reqListOf(map, "records", "records frame", parseRecord),
      more: reqBool(map, "more", "records frame"),
    };
  }
  broken("record frame");
}

// ---------------------------------------------------------------------------
// Operation replies
// ---------------------------------------------------------------------------

function parseModelInfo(value: unknown): WireModelInfo {
  const item = asObject(value, "model info");
  const billing: Billing = reqOneOf(item, "billing", BILLINGS, "model info");
  return {
    id: reqString(item, "id", "model info"),
    display_name: reqString(item, "display_name", "model info"),
    billing,
    context_window: reqIntOrNull(item, "context_window", "model info"),
    effort_levels: reqStrings(item, "effort_levels", "model info"),
    default_effort: reqStringOrNull(item, "default_effort", "model info"),
    legacy: optBool(item, "legacy", "model info"),
  };
}

function parseReply(op: string, map: JsonObject): WireReply {
  switch (op) {
    case "subscribe": {
      const sub = reqString(map, "sub", "subscribe sub");
      const hasSnap = hasKey(map, "snapshot");
      const hasReplay = hasKey(map, "replay");
      if (hasSnap === hasReplay) broken("subscribe result");
      const subscribed: Subscribed = hasSnap
        ? { kind: "snapshot", snapshot: parseSnapshot(map.snapshot) }
        : { kind: "replay", events: reqListOf(map, "replay", "replay", parseEvent) };
      return { kind: "subscribe", sub, subscribed };
    }
    case "start": {
      const session = reqString(map, "session", "session");
      const extra: JsonObject = {};
      let hasExtra = false;
      for (const [k, v] of Object.entries(map)) {
        if (k === "session") continue;
        extra[k] = v;
        hasExtra = true;
      }
      return hasExtra ? { kind: "session", session, extra } : { kind: "session", session };
    }
    case "resume":
    case "fork":
      return { kind: "session", session: reqString(map, "session", "session") };
    case "sessions.search":
      return {
        kind: "sessions_search",
        items: reqListOf(map, "items", "sessions.search", (v): SearchHit => {
          const item = asObject(v, "search hit");
          return {
            id: reqString(item, "id", "search hit"),
            cwd: reqStringOrNull(item, "cwd", "search hit"),
            model: reqString(item, "model", "search hit"),
            mtime: reqInt(item, "mtime", "search hit"),
            snippet: reqString(item, "snippet", "search hit"),
          };
        }),
      };
    case "session.aside":
      return { kind: "aside", text: reqString(map, "text", "session.aside") };
    case "session.handoff":
      return {
        kind: "handoff",
        prompt: reqString(map, "prompt", "session.handoff"),
        source_session: reqString(map, "source_session", "session.handoff"),
      };
    case "sessions.live":
      return {
        kind: "sessions_live",
        sessions: reqListOf(map, "sessions", "sessions.live", (v): LiveSession => {
          const item = asObject(v, "live session");
          return {
            id: reqString(item, "id", "live session"),
            instance_id: reqString(item, "instance_id", "live session"),
            cwd: reqStringOrNull(item, "cwd", "live session"),
            model: reqString(item, "model", "live session"),
            running: reqOneOf(item, "status", ["idle", "running"] as const, "live session") === "running",
          };
        }),
      };
    case "providers.list":
      return {
        kind: "providers",
        providers: reqListOf(map, "providers", "providers.list", (v): WireProvider => {
          const item = asObject(v, "provider");
          const rawInfo = optional(item, "model_info");
          const reason: ProviderReason | null = optOneOf(item, "reason", PROVIDER_REASONS, "provider");
          return {
            id: reqString(item, "id", "provider"),
            harness: reqOneOf(item, "kind", PROVIDER_KINDS, "provider") === "harness",
            available: reqBool(item, "available", "provider"),
            models: reqStrings(item, "models", "provider"),
            model_info: rawInfo === undefined ? [] : reqListOf(item, "model_info", "provider", parseModelInfo),
            reason,
          };
        }),
      };
    case "sessions.saved":
      return {
        kind: "sessions_saved",
        items: reqListOf(map, "items", "sessions.saved", (v): SavedSession => {
          const item = asObject(v, "saved session");
          return {
            id: reqString(item, "id", "saved session"),
            cwd: reqStringOrNull(item, "cwd", "saved session"),
            model: reqString(item, "model", "saved session"),
            mtime: reqInt(item, "mtime", "saved session"),
            prompt: reqString(item, "prompt", "saved session"),
          };
        }),
        next: reqStringOrNull(map, "next", "sessions.saved next"),
      };
    case "history":
      return {
        kind: "history",
        messages: reqListOf(map, "messages", "history", parseMessage),
        next: reqStringOrNull(map, "next", "history next"),
      };
    case "records.subscribe":
      return {
        kind: "records",
        records: reqListOf(map, "records", "records.subscribe", parseRecord),
        more: reqBool(map, "more", "records.subscribe more"),
      };
    case "session.organize":
      return {
        kind: "record",
        record: parseRecord(reqField(map, "record", "session.organize")),
      };
    case "pair.create":
      return {
        kind: "pair_created",
        link: reqString(map, "link", "pair.create"),
        expires_ms: reqInt(map, "expires_ms", "pair.create"),
      };
    case "pair.list":
      return {
        kind: "pair_list",
        peers: reqListOf(map, "peers", "pair.list", (v): WirePairedPeer => {
          const item = asObject(v, "peer");
          return {
            kind: reqOneOf(item, "kind", ["client"] as const, "peer"),
            name: reqString(item, "name", "peer"),
            created_at: reqInt(item, "created_at", "peer"),
            connected: reqBool(item, "connected", "peer"),
          };
        }),
      };
    case "pair.revoke":
      return { kind: "pair_revoked" };
    default:
      return { kind: "empty" };
  }
}
