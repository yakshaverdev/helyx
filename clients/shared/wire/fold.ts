// Session event fold, usage/context estimation, ack cadence, and transcript
// row pairing (`test/fixtures/wire/folds.json`).

import { ACK_EVERY, MAX_MESSAGES, MAX_NOTICES, utf8ByteLength } from "./bounds";
import { broken } from "./check";
import type {
  ContextEstimate,
  Delta,
  JsonObject,
  SessionFoldState,
  Subscribed,
  ToolProgress,
  TranscriptRow,
  UsageTotals,
  WireEvent,
  WireMessage,
} from "./types";

const MAX_SATURATING_INT = Number.MAX_SAFE_INTEGER;

function saturatingAdd(a: number, b: number): number {
  const sum = a + b;
  return !Number.isFinite(sum) || sum > MAX_SATURATING_INT ? MAX_SATURATING_INT : sum;
}

export function emptyTotals(): UsageTotals {
  return {
    input: 0,
    output: 0,
    cache_read: 0,
    cache_write: 0,
    cost: null,
    unknown: false,
    list: false,
  };
}

export function createSessionState(): SessionFoldState {
  return {
    instance_id: null,
    from_snapshot: false,
    seq: 0,
    model: "",
    permission_mode: null,
    interaction_mode: null,
    queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
    asks: [],
    running: false,
    outcome: null,
    messages: [],
    more: false,
    partial: null,
    tool_progress: emptyToolProgress(),
    notices: [],
    usage: emptyTotals(),
    context: null,
  };
}

/**
 * Params for `subscribe`: always passes `answers: true`, and includes `after`
 * when the state already holds a snapshot so the server can replay.
 */
export function subscribeParams(state: SessionFoldState, session: string): JsonObject {
  if (state.instance_id === null) {
    return { session, answers: true };
  }
  return {
    session,
    after: { instance_id: state.instance_id, seq: state.seq },
    answers: true,
  };
}

/** Adds `message`'s usage into `totals` (saturating, mirroring `Helyx.Session.Totals.add/2`). */
export function addUsageTotals(totals: UsageTotals, message: WireMessage): UsageTotals {
  const u = message.usage;
  if (!u) return totals;
  return {
    input: saturatingAdd(totals.input, u.input),
    output: saturatingAdd(totals.output, u.output),
    cache_read: saturatingAdd(totals.cache_read, u.cache_read),
    cache_write: saturatingAdd(totals.cache_write, u.cache_write),
    cost: u.cost === null ? totals.cost : (totals.cost ?? 0) + u.cost,
    unknown: u.cost === null ? true : totals.unknown,
    list: u.cost !== null ? totals.list || u.list : totals.list,
  };
}

/** Exact byte size of a message matching `Helyx.Message.bytes/1`. */
export function messageBytes(message: WireMessage): number {
  let total = 0;
  for (const block of message.content) {
    if (block.type === "text") {
      total = saturatingAdd(total, utf8ByteLength(block.text));
    } else if (block.type === "thinking") {
      total = saturatingAdd(total, utf8ByteLength(block.thinking));
    } else if (block.type === "tool_call") {
      total = saturatingAdd(total, utf8ByteLength(block.name));
      total = saturatingAdd(total, utf8ByteLength(JSON.stringify(block.arguments)));
    } else if (block.type === "data") {
      total = saturatingAdd(total, utf8ByteLength(block.content_type));
      if (block.id) total = saturatingAdd(total, utf8ByteLength(block.id));
      if (block.revision) total = saturatingAdd(total, utf8ByteLength(block.revision));
      total = saturatingAdd(total, utf8ByteLength(JSON.stringify(block.data)));
    } else if (block.type === "image") {
      total = saturatingAdd(total, 4096);
    } else if (block.type === "file_ref") {
      total = saturatingAdd(total, utf8ByteLength(block.id));
      total = saturatingAdd(total, utf8ByteLength(block.content_type));
      if (block.revision) total = saturatingAdd(total, utf8ByteLength(block.revision));
      if (block.name) total = saturatingAdd(total, utf8ByteLength(block.name));
    }
  }
  return total;
}

/** Updates context estimate with `message` (mirroring `Helyx.Session.Totals.context/2`). */
export function updateContext(prev: ContextEstimate | null, message: WireMessage): ContextEstimate | null {
  if (message.usage && message.usage.context_tokens !== null) {
    return {
      tokens: message.usage.context_tokens,
      window: message.usage.context_window,
      model: message.model,
      bytes: 0,
    };
  }
  if (!prev) return null;
  return {
    ...prev,
    bytes: saturatingAdd(prev.bytes, messageBytes(message)),
  };
}

/** Updates context estimate after a compaction event. */
export function compactContext(
  prev: ContextEstimate | null,
  tokensAfter: number | null,
): ContextEstimate | null {
  if (!prev) return null;
  return { ...prev, tokens: tokensAfter, bytes: 0 };
}

function trimMessages(messages: WireMessage[], more: boolean): { messages: WireMessage[]; more: boolean } {
  const over = messages.length - MAX_MESSAGES;
  if (over <= 0) return { messages, more };
  // Never start the retained window on an orphan tool_result if a non-tool_result exists after `over`.
  let cut = over;
  for (let i = over; i < messages.length; i++) {
    if (messages[i].role !== "tool_result") {
      cut = i;
      break;
    }
  }
  return { messages: messages.slice(cut), more: true };
}

function pushNotice(notices: string[], text: string): string[] {
  const next = [...notices, text];
  return next.length > MAX_NOTICES ? next.slice(next.length - MAX_NOTICES) : next;
}

const MAX_TOOL_PROGRESS_ENTRIES = 64;

function emptyToolProgress(): Record<string, ToolProgress> {
  return Object.create(null) as Record<string, ToolProgress>;
}

/** Prototype-safe own-property lookup for untrusted wire IDs (e.g. `call_id = "constructor"`). */
export function ownGet<T>(record: Record<string, T> | undefined | null, key: string): T | undefined {
  if (!record) return undefined;
  return Object.prototype.hasOwnProperty.call(record, key) ? record[key] : undefined;
}

export interface ToolProgressLike<B = JsonObject> {
  call_id: string;
  tool: string;
  parent_call_id?: string | null;
  text?: string | null;
  ui_blocks?: B[];
}

/**
 * Resolves live progress for a top-level call, merging direct progress with the
 * latest live nested child progress matched via `parent_call_id` (e.g. Codemode
 * `ui_blocks` combined with its running nested Bash `text`).
 */
export function progressForCall<B = JsonObject>(
  record: Record<string, ToolProgressLike<B>> | undefined | null,
  callId: string,
): { call_id: string; tool: string; parent_call_id: string | null; text: string | null; ui_blocks: B[] } | undefined {
  if (!record) return undefined;
  const direct = ownGet(record, callId);
  let nestedText: string | null = null;
  let nestedBlocks: B[] = [];
  let latestNested: ToolProgressLike<B> | undefined;
  for (const key of Object.keys(record)) {
    const entry = record[key];
    if (entry.parent_call_id !== callId) continue;
    latestNested = entry;
    if (entry.text) nestedText = entry.text;
    if (entry.ui_blocks && entry.ui_blocks.length > 0) nestedBlocks = entry.ui_blocks;
  }
  if (!direct && !latestNested) return undefined;
  const directText = direct?.text ?? null;
  const directBlocks = direct?.ui_blocks ?? [];
  const base = direct ?? latestNested!;
  return {
    call_id: base.call_id,
    tool: base.tool,
    parent_call_id: base.parent_call_id ?? null,
    text: directText ?? nestedText,
    ui_blocks: directBlocks.length > 0 ? directBlocks : nestedBlocks,
  };
}

function putToolProgress(
  prev: Record<string, ToolProgress>,
  progress: ToolProgress,
): Record<string, ToolProgress> {
  const next = Object.assign(emptyToolProgress(), prev);
  // Delete before re-inserting so key order reflects the most recently updated call.
  delete next[progress.call_id];
  next[progress.call_id] = progress;
  const keys = Object.keys(next);
  if (keys.length > MAX_TOOL_PROGRESS_ENTRIES) {
    // Prefer evicting an older nested entry before evicting a running top-level call.
    const victim = keys.find((k) => next[k].parent_call_id !== null) ?? keys[0];
    delete next[victim];
  }
  return next;
}

function clearToolProgress(
  prev: Record<string, ToolProgress>,
  callId: string | null,
): Record<string, ToolProgress> {
  if (!callId) return prev;
  let changed = false;
  const next = emptyToolProgress();
  for (const [key, entry] of Object.entries(prev)) {
    if (key === callId || entry.parent_call_id === callId) {
      changed = true;
    } else {
      next[key] = entry;
    }
  }
  return changed ? next : prev;
}

function appendDelta(partial: WireMessage | null, delta: Delta): WireMessage | null {
  if (!partial) return null;
  const content = partial.content.slice();
  const last = content[content.length - 1];
  if (delta.kind === "text") {
    if (last && last.type === "text") {
      content[content.length - 1] = { type: "text", text: last.text + delta.text };
    } else {
      content.push({ type: "text", text: delta.text });
    }
  } else if (delta.kind === "thinking") {
    if (last && last.type === "thinking") {
      content[content.length - 1] = { type: "thinking", thinking: last.thinking + delta.thinking };
    } else {
      content.push({ type: "thinking", thinking: delta.thinking });
    }
  } else {
    content.push(delta.block);
  }
  return { ...partial, content };
}

function recordMessage(state: SessionFoldState, message: WireMessage, partial: WireMessage | null): SessionFoldState {
  const trimmed = trimMessages([...state.messages, message], state.more);
  return {
    ...state,
    partial,
    usage: addUsageTotals(state.usage, message),
    context: updateContext(state.context, message),
    messages: trimmed.messages,
    more: trimmed.more,
  };
}

/** Applies a `subscribe` reply (`snapshot` or `replay`) to `state`. */
export function applySubscribed(state: SessionFoldState, subscribed: Subscribed): SessionFoldState {
  if (subscribed.kind === "snapshot") {
    const snap = subscribed.snapshot;
    const trimmed = trimMessages(snap.messages, snap.older > 0);
    return {
      instance_id: snap.instance_id,
      from_snapshot: true,
      seq: snap.seq,
      model: snap.model,
      permission_mode: snap.permission_mode,
      interaction_mode: snap.interaction_mode,
      queue: snap.queue,
      asks: snap.asks,
      running: snap.turn !== null,
      outcome: null,
      messages: trimmed.messages,
      more: trimmed.more,
      partial: snap.turn ? snap.turn.partial : null,
      tool_progress: emptyToolProgress(),
      notices: [],
      usage: snap.usage,
      context: snap.context,
    };
  }
  if (state.instance_id === null) broken("replay");
  // Mode changes are not events; a disconnected client can miss them.
  let next: SessionFoldState = {
    ...state,
    permission_mode: null,
    interaction_mode: null,
  };
  for (const event of subscribed.events) {
    next = applyEvent(next, event);
  }
  return { ...next, from_snapshot: true };
}

/** Applies one subscription event to `state`, enforcing instance & strict `seq + 1` order (O4). */
export function applyEvent(state: SessionFoldState, event: WireEvent): SessionFoldState {
  if (state.instance_id !== event.instance_id) broken("event instance");
  if (event.seq !== state.seq + 1) broken("event seq");

  const base: SessionFoldState = {
    ...state,
    seq: event.seq,
    from_snapshot: false,
  };
  const data = event.data;
  if (!data) return base;

  switch (data.type) {
    case "turn_start":
      return { ...base, running: true };
    case "turn_suspended":
      return { ...base, running: true, partial: null };
    case "message_start":
      return data.message.role === "assistant" ? { ...base, partial: data.message } : base;
    case "message_update":
      return { ...base, partial: appendDelta(base.partial, data.delta) };
    case "message_end":
      if (data.message.role === "tool_result") return base;
      if (data.message.role === "assistant") return recordMessage(base, data.message, null);
      return recordMessage(base, data.message, base.partial);
    case "tool_execution_update":
      return { ...base, tool_progress: putToolProgress(base.tool_progress, data.progress) };
    case "tool_execution_end":
      return {
        ...recordMessage(base, data.message, base.partial),
        tool_progress: clearToolProgress(base.tool_progress, data.message.tool_call_id),
      };
    case "turn_end":
      return {
        ...base,
        running: false,
        partial: null,
        tool_progress: emptyToolProgress(),
        notices: data.outcome.kind === "error" ? pushNotice(base.notices, data.outcome.text) : base.notices,
        outcome: data.outcome,
      };
    case "queue_update":
      return { ...base, queue: data.queue };
    case "model_change":
      return { ...base, model: data.model };
    case "notice":
      return { ...base, notices: pushNotice(base.notices, data.text) };
    case "ask":
      return { ...base, asks: [...base.asks, data.ask] };
    case "ask_end":
      return { ...base, asks: base.asks.filter((a) => a.ask_id !== data.ask_id) };
    case "compaction":
      return { ...base, context: compactContext(base.context, data.tokens_after) };
    case "queue_dropped":
    case "steer_unconfirmed":
    case "resume_id":
    case "tools_change":
      return base;
  }
}

/** Whether `toSeq` crossed an `ACK_EVERY` boundary that `fromSeq` had not. */
export function shouldAck(fromSeq: number, toSeq: number): boolean {
  return Math.floor(toSeq / ACK_EVERY) > Math.floor(fromSeq / ACK_EVERY);
}

/** Serialized `ack` frame if `toSeq` crossed an `ACK_EVERY` multiple, else `null`. */
export function buildAckFrame(sub: string, fromSeq: number, toSeq: number): string | null {
  if (!shouldAck(fromSeq, toSeq)) return null;
  return JSON.stringify({ type: "ack", sub, seq: toSeq });
}

/**
 * Pairs tool results with their oldest open tool calls (mirroring `transcript.rs`).
 * A result with no matching open call becomes an `"orphan"` row.
 */
export function transcriptRows(messages: readonly WireMessage[]): TranscriptRow[] {
  const rows: TranscriptRow[] = [];
  const open = new Map<string, number[]>();

  for (const message of messages) {
    if (message.role === "user") {
      rows.push({ kind: "message", message });
    } else if (message.role === "assistant") {
      rows.push({ kind: "message", message });
      for (const block of message.content) {
        if (block.type === "tool_call") {
          const idx = rows.length;
          rows.push({ kind: "call", call: block, result: null });
          const queue = open.get(block.id);
          if (queue) queue.push(idx);
          else open.set(block.id, [idx]);
        }
      }
    } else {
      const queue = message.tool_call_id !== null ? open.get(message.tool_call_id) : undefined;
      const idx = queue?.shift();
      if (idx !== undefined) {
        const row = rows[idx];
        if (row.kind === "call") {
          rows[idx] = { kind: "call", call: row.call, result: message };
          continue;
        }
      }
      rows.push({ kind: "orphan", message });
    }
  }
  return rows;
}

/** Map from `call_id` to the row index of its oldest open (unresolved) call. */
export function openCallRows(rows: readonly TranscriptRow[]): Map<string, number> {
  const open = new Map<string, number>();
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i];
    if (row.kind === "call" && row.result === null && !open.has(row.call.id)) {
      open.set(row.call.id, i);
    }
  }
  return open;
}
