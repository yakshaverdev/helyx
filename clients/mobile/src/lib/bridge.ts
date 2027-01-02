// Mobile bridge over `clients/shared/wire/` (`WireClient` + thin native
// `MobileTunnelTransport`). Decodes raw wire UI blocks
// directly in TypeScript (with a 200-line display cap and WeakMap cache for
// diff blocks) and projects `WireClientSnapshot` into Mobile's `Snapshot`.

import { normalizeDiffBlock } from "../../../shared/diff";
import { invokeError } from "../../../shared/invoke";
import { resolveUiFallbackText } from "../../../shared/uiFallback";
import {
  HIDDEN_PROVIDER,
  MAX_UI_BLOCK_BYTES,
  STREAM_OPS,
  WireClient,
  WireError,
  deadlineMs,
  isPlainObject,
  progressForCall,
  transcriptRows,
  utf8ByteLength,
  type JsonObject,
  type KnownOp,
  type LiveSession as WireLiveSession,
  type SavedSession as WireSavedSession,
  type SessionFoldState,
  type Tunnel,
  type TunnelEvent,
  type TunnelStatus,
  type WireMessage,
  type WireProvider,
  type WireReply as ProtocolReply,
} from "../../../shared/wire";
import type {
  Ask,
  AskAnswer,
  Block,
  BlockView,
  DiffHunk,
  FormOption,
  FormQuestion,
  InteractionMode,
  Message,
  OrganizeAction,
  Outcome,
  PermissionMode,
  Provider,
  Record as MobileRecord,
  RequestLine,
  Route,
  Row,
  SavedSession,
  SessionState,
  Snapshot,
  StartRequest,
  WireReply,
} from "./types";
import { EMPTY_SNAPSHOT } from "./types";

const OP_TIMEOUT_MARGIN_MS = 15_000;
const MAX_DIFF_DISPLAY_LINES = 200;
const MAX_SECRET_LABEL_BYTES = 120;
const MAX_ANSWER_BYTES = 16_384;
const MAX_REQUEST_LABEL_BYTES = 40;
const MAX_FORM_QUESTIONS = 4;
const MAX_FORM_QUESTION_BYTES = 1_000;
const MAX_FORM_HEADER_CP = 12;
const MIN_FORM_OPTIONS = 2;
const MAX_FORM_OPTIONS = 4;
const MAX_FORM_LABEL_BYTES = 60;
const MAX_FORM_DESC_BYTES = 300;
const MAX_APPROVAL_NAME_BYTES = 256;
const DEFAULT_HTML_HEIGHT = 360;
const MAX_REQUEST_LINES = 12;
const CUSTOM_OP_RE = /^[A-Za-z0-9._-]{1,128}$/;

/** Thin native transport face implemented by `modules/helyx-ffi` (Swift/Kotlin) or a test fake. */
export interface MobileTunnelTransport {
  connectLocal(connId: number, address: string, port: number, token: string, fallbacks: Route[]): Promise<void>;
  connectPair(connId: number, link: string, fallbacks: Route[]): Promise<string>;
  connectPaired(connId: number, name: string, fallbacks: Route[]): Promise<void>;
  disconnect(connId: number | null): Promise<void>;
  forgetPairing(name: string): Promise<void>;
  pairingName(link: string): Promise<string>;
  send(connId: number, epoch: number, frames: string[]): Promise<void> | void;
  breakConnection(connId: number, epoch: number, reason: string): Promise<void> | void;
  becameActive(connId: number): Promise<void>;
  addEventListener(listener: (connId: number, event: TunnelEvent) => void): () => void;
}

/**
 * The operations of one connection. Each method that sends an operation gives
 * the number of its send; its outcome (and any reply) arrives in a subsequent
 * snapshot. Invalid inputs reject before anything goes on the wire.
 */
export interface Bridge {
  readonly kind: "native";
  connectLocal(address: string, port: number, token: string, fallbacks: Route[]): Promise<void>;
  /** Pairs with the server of a link; resolves to the pairing name that `connectPaired` takes. */
  connectPair(link: string, fallbacks: Route[]): Promise<string>;
  connectPaired(name: string, fallbacks: Route[]): Promise<void>;
  disconnect(): Promise<void>;
  /** Drops the saved state of a pairing from the keychain/keystore. */
  forgetPairing(name: string): Promise<void>;
  pairingName(link: string): Promise<string>;
  follow(session: string): Promise<void>;
  liveSessions(): Promise<void>;
  savedSessions(after: string | null): Promise<void>;
  startSession(cwd: string | null): Promise<number>;
  startSessionWith(
    cwd: string | null,
    model: string | null,
    permission: PermissionMode,
    effort: string | null,
    extra?: { [key: string]: unknown },
  ): Promise<number>;
  resumeSession(id: string): Promise<number>;
  resumeFolder(cwd: string): Promise<number>;
  prompt(session: string, text: string): Promise<number>;
  steer(session: string, text: string): Promise<number>;
  followUp(session: string, text: string): Promise<number>;
  abort(session: string): Promise<number>;
  stop(session: string): Promise<number>;
  setModel(session: string, model: string): Promise<number>;
  setModelWithEffort(session: string, model: string, effort: string | null): Promise<number>;
  setMode(session: string, permission: PermissionMode | null, interaction: InteractionMode | null): Promise<number>;
  compact(session: string, text: string): Promise<number>;
  answer(session: string, askId: string, answer: AskAnswer): Promise<number>;
  organizeSession(session: string, action: OrganizeAction): Promise<number>;
  listProviders(): Promise<number>;
  searchSessions(query: string, cwd: string | null, limit: number | null): Promise<number>;
  aside(session: string, text: string, model: string | null): Promise<number>;
  handoff(session: string, goal: string | null, model: string | null): Promise<number>;
  pushRegister(device: string, token: string, platform: string): Promise<number>;
  pushUnregister(device: string): Promise<number>;
  /**
   * Sends the op `op` with `params` and resolves to its result object (matching
   * Desktop's `Bridge.invoke`). Rejects with an `InvokeError` carrying the
   * server or extension error code.
   */
  invoke<T = Record<string, unknown>>(
    op: string,
    params?: Record<string, unknown>,
    opts?: { timeoutMs?: number },
  ): Promise<T>;
  /**
   * Sends the op `op` with `paramsJson`, the JSON text of an object, as it is:
   * an op with no method of its own, such as the op of a product extension.
   */
  invokeOp(op: string, paramsJson: string): Promise<number>;
  becameActive(): Promise<void>;
  /** Calls `listener` with each snapshot; gives the function that stops it. */
  addSnapshotListener(listener: (snapshot: Snapshot) => void): () => void;
}

/** Starts the session of a New thread request. A field that no product set takes its default. */
export function startSessionFrom(bridge: Bridge, request: StartRequest): Promise<number> {
  return bridge.startSessionWith(
    request.cwd,
    request.model,
    request.permission ?? "supervised",
    request.effort,
    request.extra,
  );
}

// ---------------------------------------------------------------------------
// Raw UI block decoding (200-line diff cap + WeakMap cache)
// ---------------------------------------------------------------------------

const blockCache = new WeakMap<JsonObject, BlockView>();
const messageCache = new WeakMap<WireMessage, Message>();
const toolArgsCache = new WeakMap<object, string>();

function cachedToolArgs(args: JsonObject): string {
  const hit = toolArgsCache.get(args);
  if (hit !== undefined) return hit;
  const encoded = JSON.stringify(args);
  toolArgsCache.set(args, encoded);
  return encoded;
}

function cutUtf8(text: string, maxBytes = MAX_UI_BLOCK_BYTES): string {
  if (utf8ByteLength(text) <= maxBytes) return text;
  let bytes = 0;
  let end = 0;
  for (const ch of text) {
    const len = utf8ByteLength(ch);
    if (bytes + len > maxBytes) break;
    bytes += len;
    end += ch.length;
  }
  return text.slice(0, end);
}

function parseFormQuestions(raw: unknown): FormQuestion[] | null {
  if (!Array.isArray(raw) || raw.length < 1 || raw.length > MAX_FORM_QUESTIONS) return null;
  const out: FormQuestion[] = [];
  for (const item of raw) {
    if (!isPlainObject(item)) return null;
    if (typeof item.question !== "string" || typeof item.header !== "string") return null;
    const qBytes = utf8ByteLength(item.question);
    const headerCp = [...item.header].length;
    if (qBytes < 1 || qBytes > MAX_FORM_QUESTION_BYTES) return null;
    if (headerCp < 1 || headerCp > MAX_FORM_HEADER_CP) return null;
    if (item.multi_select !== undefined && typeof item.multi_select !== "boolean") return null;
    if (!Array.isArray(item.options) || item.options.length < MIN_FORM_OPTIONS || item.options.length > MAX_FORM_OPTIONS) {
      return null;
    }
    const labels = new Set<string>();
    const options: FormOption[] = [];
    for (const opt of item.options) {
      if (!isPlainObject(opt) || typeof opt.label !== "string") return null;
      const labelBytes = utf8ByteLength(opt.label);
      if (labelBytes < 1 || labelBytes > MAX_FORM_LABEL_BYTES || labels.has(opt.label)) return null;
      labels.add(opt.label);
      const rawDesc = opt.description;
      if (rawDesc !== undefined && (typeof rawDesc !== "string" || utf8ByteLength(rawDesc) > MAX_FORM_DESC_BYTES)) {
        return null;
      }
      options.push({ label: opt.label, description: rawDesc ?? "" });
    }
    out.push({ question: item.question, header: item.header, options, multiSelect: item.multi_select ?? false });
  }
  return out;
}

function decodeUiBlockUncached(raw: JsonObject): BlockView {
  const kind = typeof raw.kind === "string" ? raw.kind : "";
  const text = typeof raw.text === "string" ? cutUtf8(raw.text) : cutUtf8(JSON.stringify(raw));
  const cut = raw.cut === true;

  if (kind === "approval" && typeof raw.tool === "string" && typeof raw.arguments === "string") {
    const toolBytes = utf8ByteLength(raw.tool);
    const validProvider =
      raw.provider === undefined ||
      raw.provider === null ||
      (typeof raw.provider === "string" && utf8ByteLength(raw.provider) <= MAX_APPROVAL_NAME_BYTES);
    if (toolBytes >= 1 && toolBytes <= MAX_APPROVAL_NAME_BYTES && validProvider) {
      const provider = typeof raw.provider === "string" ? raw.provider : null;
      return { type: "approval", text, tool: raw.tool, provider, arguments: raw.arguments };
    }
  }

  if (kind === "form") {
    const questions = parseFormQuestions(raw.questions);
    if (questions) return { type: "form", text, questions };
  }

  if (kind === "secret" && typeof raw.label === "string") {
    const labelBytes = utf8ByteLength(raw.label);
    if (labelBytes >= 1 && labelBytes <= MAX_SECRET_LABEL_BYTES) {
      const hint = typeof raw.hint === "string" ? cutUtf8(raw.hint) : raw.hint == null ? null : undefined;
      const delivery = typeof raw.delivery === "string" ? raw.delivery : raw.delivery == null ? "file" : undefined;
      if (hint !== undefined && delivery !== undefined) {
        return { type: "secret", text, label: raw.label, hint, delivery };
      }
    }
  }

  if (kind === "html" && typeof raw.html === "string") {
    const title = typeof raw.title === "string" ? raw.title : raw.title == null ? text : undefined;
    const height =
      typeof raw.height === "number" && Number.isInteger(raw.height) && raw.height > 0
        ? raw.height
        : raw.height == null
          ? DEFAULT_HTML_HEIGHT
          : undefined;
    if (title !== undefined && height !== undefined) {
      return { type: "html", text, title, html: raw.html, height, cut };
    }
  }

  if (kind === "code_trace" && Array.isArray(raw.calls) && !cut) {
    const calls = raw.calls
      .filter((c): c is JsonObject => isPlainObject(c) && typeof c.name === "string")
      .map((c) => ({
        name: String(c.name),
        count: typeof c.count === "number" ? c.count : 1,
        ok: typeof c.ok === "number" ? c.ok : 0,
        error: typeof c.error === "number" ? c.error : 0,
        ms: typeof c.ms === "number" ? c.ms : 0,
      }));
    return {
      type: "code_trace",
      text,
      durationMs: typeof raw.duration_ms === "number" ? raw.duration_ms : 0,
      total: typeof raw.total === "number" ? raw.total : calls.length,
      failed: typeof raw.failed === "number" ? raw.failed : 0,
      calls,
      cut,
    };
  }

  if (kind === "diff") {
    const normalized = normalizeDiffBlock(raw);
    if (normalized.path && normalized.added != null && normalized.removed != null) {
      let remaining = MAX_DIFF_DISPLAY_LINES;
      let omitted = 0;
      const hunks: DiffHunk[] = [];
      for (const h of normalized.hunks) {
        if (remaining > 0) {
          const shown = h.lines.slice(0, remaining);
          omitted += h.lines.length - shown.length;
          remaining -= shown.length;
          const oldLines = h.lines.filter((l) => l.kind !== "added").length;
          const newLines = h.lines.filter((l) => l.kind !== "removed").length;
          hunks.push({
            oldStart: h.old_start,
            oldLines,
            newStart: h.new_start,
            newLines,
            lines: shown,
          });
        } else {
          omitted += h.lines.length;
        }
      }
      return {
        type: "diff",
        text: cutUtf8(normalized.text),
        path: normalized.path,
        added: normalized.added,
        removed: normalized.removed,
        hunks,
        omittedLines: omitted,
        cut: normalized.cut === true,
      };
    }
  }

  if (kind === "ui") {
    const version = raw.version;
    const block = raw.block;
    if (
      !cut &&
      typeof version === "number" &&
      Number.isInteger(version) &&
      version >= 1 &&
      isPlainObject(block) &&
      typeof block.type === "string" &&
      block.type.trim().length > 0
    ) {
      return { type: "ui", text, version, block };
    }
    return { type: "text", kind, text: resolveUiFallbackText(block, text) };
  }

  return { type: "text", kind, text };
}

/** Decodes a raw wire UI block into Mobile's `BlockView`, cached by object identity. */
export function mapUiBlock(raw: JsonObject): BlockView {
  const cached = blockCache.get(raw);
  if (cached) return cached;
  const decoded = decodeUiBlockUncached(raw);
  blockCache.set(raw, decoded);
  return decoded;
}

/** Encodes Mobile's typed `AskAnswer` into the wire JSON object of `answer`. */
export function encodeAskAnswer(answer: AskAnswer): JsonObject {
  switch (answer.type) {
    case "approval":
      return { decision: answer.allow ? "allow" : "deny" };
    case "form":
      return {
        answers: answer.items.map((item) => {
          const obj: JsonObject = {};
          if (item.selected.length > 0) obj.selected = item.selected;
          if (item.other !== null && item.other.length > 0) obj.other = item.other;
          return obj;
        }),
      };
    case "secret":
      return { value: answer.value };
    case "cancel":
      return { cancelled: true };
  }
}

// ---------------------------------------------------------------------------
// Wire projection helpers
// ---------------------------------------------------------------------------

function mapPermissionWire(mode: PermissionMode): string {
  switch (mode) {
    case "supervised":
      return "supervised";
    case "autoAcceptEdits":
      return "auto_accept_edits";
    case "auto":
      return "auto";
    case "fullAccess":
      return "full_access";
  }
}

function statusLine(status: TunnelStatus): string {
  switch (status.kind) {
    case "starting":
      return "connecting";
    case "connected":
      return "connected";
    case "reconnecting":
      return "reconnecting";
    case "refused":
      return `the server speaks protocol ${status.server_protocol}: update the app`;
    case "closed":
      return status.code ? `connection closed (${status.code})` : "the connection ended";
    case "error":
      return status.reason;
  }
}

function mapMessage(m: WireMessage): Message {
  const cached = messageCache.get(m);
  if (cached) return cached;
  const content: Block[] = m.content.map((b) => {
    switch (b.type) {
      case "text":
        return { type: "text", text: b.text };
      case "thinking":
        return { type: "thinking", text: b.thinking };
      case "tool_call":
        return { type: "toolCall", id: b.id, name: b.name, arguments: cachedToolArgs(b.arguments) };
      case "data":
        return {
          type: "data",
          contentType: b.content_type,
          data: b.data,
          id: b.id ?? null,
          revision: b.revision ?? null,
        };
      case "image":
        return {
          type: "image",
          contentType: b.content_type,
          data: b.data,
          size: b.size ?? null,
          id: b.id ?? null,
          revision: b.revision ?? null,
          alt: b.alt ?? null,
        };
      case "file_ref":
        return {
          type: "fileRef",
          id: b.id,
          contentType: b.content_type,
          size: b.size ?? null,
          revision: b.revision ?? null,
          name: b.name ?? null,
        };
      case "unknown":
        return { type: "unknown", kind: b.kind };
    }
  });
  const mapped: Message = {
    id: m.id,
    role: m.role === "tool_result" ? "toolResult" : m.role,
    content,
    model: m.model,
    stopReason: m.stop_reason,
    toolCallId: m.tool_call_id,
    toolName: m.tool_name,
    isError: m.is_error,
    uiBlocks: m.ui_blocks.map(mapUiBlock),
  };
  messageCache.set(m, mapped);
  return mapped;
}

function mapSessionState(fold: SessionFoldState): SessionState {
  const rows: Row[] = transcriptRows(fold.messages).map((r) => {
    if (r.kind === "message") return { type: "message", message: mapMessage(r.message) };
    if (r.kind === "orphan") return { type: "orphan", message: mapMessage(r.message) };
    const rawProgress = r.result === null ? progressForCall(fold.tool_progress, r.call.id) : undefined;
    const progress = rawProgress
      ? {
          callId: rawProgress.call_id,
          tool: rawProgress.tool,
          parentCallId: rawProgress.parent_call_id,
          text: rawProgress.text,
          uiBlocks: rawProgress.ui_blocks.map(mapUiBlock),
        }
      : undefined;
    return {
      type: "call",
      call: {
        type: "toolCall",
        id: r.call.id,
        name: r.call.name,
        arguments: cachedToolArgs(r.call.arguments),
      },
      result: r.result ? mapMessage(r.result) : null,
      ...(progress ? { progress } : {}),
    };
  });
  const asks: Ask[] = fold.asks.map((a) => ({
    askId: a.ask_id,
    callId: a.call_id,
    tool: a.tool,
    request: mapUiBlock(a.request),
  }));
  const answering =
    asks.find((a) => a.request.type === "approval" || a.request.type === "form" || a.request.type === "secret")?.askId ??
    null;
  const ctx = fold.context;
  const contextTokens = ctx && ctx.tokens !== null ? ctx.tokens + Math.floor(ctx.bytes / 4) : null;
  return {
    instanceId: fold.instance_id,
    seq: fold.seq,
    model: fold.model,
    running: fold.running,
    more: fold.more,
    queue: {
      steers: fold.queue.steers,
      followUps: fold.queue.follow_ups,
      running: fold.queue.running,
      held: fold.queue.held,
      waiting: fold.queue.waiting,
    },
    notices: fold.notices,
    asks,
    answering,
    rows,
    partial: fold.partial ? mapMessage(fold.partial) : null,
    outcome:
      fold.outcome === null
        ? null
        : fold.outcome.kind === "error"
          ? { type: "error", text: fold.outcome.text }
          : { type: fold.outcome.kind },
    usage: {
      input: fold.usage.input,
      output: fold.usage.output,
      cacheRead: fold.usage.cache_read,
      cacheWrite: fold.usage.cache_write,
      cost: fold.usage.cost,
      contextTokens,
      contextWindow: ctx?.window ?? null,
    },
  };
}

function mapProvider(p: WireProvider): Provider {
  return {
    id: p.id,
    harness: p.harness,
    available: p.available,
    models: p.models,
    modelInfo: p.model_info.map((mi) => ({
      id: mi.id,
      displayName: mi.display_name,
      billing: mi.billing,
      contextWindow: mi.context_window,
      effortLevels: mi.effort_levels,
      defaultEffort: mi.default_effort,
      legacy: mi.legacy,
    })),
    reason: p.reason,
  };
}

function mapProtocolReply(send: number, op: string, reply: ProtocolReply): WireReply | null {
  switch (reply.kind) {
    case "aside":
      return { type: "aside", text: reply.text };
    case "handoff":
      return { type: "handoff", prompt: reply.prompt, sourceSession: reply.source_session };
    case "sessions_search":
      return { type: "sessionsSearch", hits: reply.items };
    case "custom":
      return { type: "custom", send, op, json: JSON.stringify(reply.result) };
    default:
      return null;
  }
}

function formatError(err: unknown): string {
  if (err instanceof WireError) return `${err.code}: ${err.message}`;
  return err instanceof Error ? err.message : String(err);
}

/** Creates a Mobile `Bridge` backed by `WireClient` over `transport`. */
export function createWireMobileBridge(transport: MobileTunnelTransport): Bridge {
  const snapshotListeners = new Set<(snapshot: Snapshot) => void>();
  let unsubTransport: (() => void) | null = null;
  let activeConnId = 0;
  let nextConnId = 0;
  let activeTunnelListener: ((ev: TunnelEvent) => void) | null = null;
  let client: WireClient | null = null;

  let nextSend = 1;
  let followedId: string | null = null;
  let followSeq = 0;
  let followLine: string | null = null;
  const unwantedSessions = new Set<string>();
  let hasRecords = false;
  let lastConnectedEpoch = 0;
  let providers: Provider[] = [];
  let live: WireLiveSession[] = [];
  let saved: SavedSession[] = [];
  let savedNext: string | null = null;
  let requests: RequestLine[] = [];
  let pendingOutcomes: Outcome[] = [];
  let pendingReplies: WireReply[] = [];

  function ensureTransportListening(): void {
    if (unsubTransport) return;
    unsubTransport = transport.addEventListener((connId, event) => {
      if (connId !== activeConnId || !activeTunnelListener) return;
      activeTunnelListener(event);
    });
  }

  function clearConnectionData(): void {
    nextSend = 1;
    followedId = null;
    followSeq++;
    followLine = null;
    unwantedSessions.clear();
    hasRecords = false;
    lastConnectedEpoch = 0;
    providers = [];
    live = [];
    saved = [];
    savedNext = null;
    requests = [];
    pendingOutcomes = [];
    pendingReplies = [];
  }

  function pushRequestLine(line: RequestLine): void {
    const firstLine = line.label.split(/\r?\n/, 1)[0] ?? "";
    const bounded = { ...line, label: cutUtf8(firstLine, MAX_REQUEST_LABEL_BYTES) };
    requests = [...requests, bounded];
    if (requests.length > MAX_REQUEST_LINES) {
      const idx = requests.findIndex((r) => r.state.type !== "pending");
      if (idx !== -1) requests = [...requests.slice(0, idx), ...requests.slice(idx + 1)];
    }
  }

  function updateRequestLine(send: number, state: RequestLine["state"]): void {
    requests = requests.map((r) => (r.send === send ? { ...r, state } : r));
  }

  function buildSnapshot(): Snapshot {
    if (!client) {
      const outcomes = pendingOutcomes;
      const replies = pendingReplies;
      pendingOutcomes = [];
      pendingReplies = [];
      return { ...EMPTY_SNAPSHOT, outcomes, replies };
    }
    const snap = client.getSnapshot();
    const records: MobileRecord[] = hasRecords
      ? snap.records.rows.map((r) => ({
          session: r.session,
          title: r.title,
          prompt: r.prompt,
          cwd: r.cwd,
          model: r.model,
          status: r.status,
          parent: r.parent?.session ?? null,
          parentKind: r.parent?.kind ?? null,
          activeAt: r.active_at,
          project: r.project,
          labels: r.labels,
          archived: r.archived,
          createdAt: r.created_at,
          updatedAt: r.updated_at,
          inbox: {
            pinned: r.inbox.pinned,
            snoozedUntil: r.inbox.snoozed_until,
            settledAt: r.inbox.settled_at,
            archivedAt: r.inbox.archived_at,
            lastReadSeq: r.inbox.last_read_seq,
            state: r.inbox.state,
            unread: r.inbox.unread,
          },
        }))
      : [];

    const fold = followedId ? snap.sessions.get(followedId) ?? null : null;
    const outcomes = pendingOutcomes;
    const replies = pendingReplies;
    pendingOutcomes = [];
    pendingReplies = [];

    const terminalError =
      snap.status.kind === "error" || snap.status.kind === "refused" || snap.status.kind === "closed"
        ? statusLine(snap.status)
        : null;

    return {
      line: statusLine(snap.status),
      connected: snap.status.kind === "connected",
      terminalError,
      epoch: snap.epoch,
      extensions: snap.status.kind === "connected" ? snap.status.extensions : [],
      followLine,
      followed: followedId,
      live: live.map((l) => ({
        id: l.id,
        instanceId: l.instance_id,
        cwd: l.cwd,
        model: l.model,
        running: l.running,
      })),
      records,
      recordsMore: snap.records.more,
      recordsFeed: hasRecords,
      saved,
      savedNext,
      requests,
      outcomes,
      session: fold && fold.instance_id !== null ? mapSessionState(fold) : null,
      providers,
      replies,
    };
  }

  function emit(): void {
    if (snapshotListeners.size === 0) return;
    const snap = buildSnapshot();
    for (const listener of [...snapshotListeners]) listener(snap);
  }

  function typedRequest(op: KnownOp, params: JsonObject = {}): Promise<ProtocolReply> {
    if (!client) return Promise.reject(new WireError("not_ready", "the connection is not open", op));
    const dl = deadlineMs(op);
    return dl === null
      ? client.request(op, params)
      : client.request(op, params, { timeoutMs: dl + OP_TIMEOUT_MARGIN_MS });
  }

  async function fetchLiveFallback(connId: number, epoch: number): Promise<void> {
    try {
      const reply = await typedRequest("sessions.live");
      if (activeConnId !== connId || client?.getSnapshot().epoch !== epoch || reply.kind !== "sessions_live") return;
      live = reply.sessions;
      emit();
    } catch {
      // ignore transient fallback errors
    }
  }

  async function bootstrapEpoch(connId: number, epoch: number): Promise<void> {
    if (!client || activeConnId !== connId) return;
    const provP = typedRequest("providers.list");
    const savedP = typedRequest("sessions.saved", { limit: 256 });
    client.subscribeRecords();
    const [provRes, savedRes] = await Promise.allSettled([provP, savedP]);
    if (activeConnId !== connId || client?.getSnapshot().epoch !== epoch) return;
    let changed = false;
    if (provRes.status === "fulfilled" && provRes.value.kind === "providers") {
      providers = provRes.value.providers.filter((p) => p.id !== HIDDEN_PROVIDER).map(mapProvider);
      changed = true;
    }
    if (savedRes.status === "fulfilled" && savedRes.value.kind === "sessions_saved") {
      saved = savedRes.value.items.map((s: WireSavedSession) => ({ ...s }));
      savedNext = savedRes.value.next;
      changed = true;
    }
    if (changed) emit();
  }

  function isSessionStopped(session: string): boolean {
    if (!client) return false;
    const rec = client.getRecords().rows.find((r) => r.session === session);
    if (rec) return rec.status === "stopped";
    return saved.some((s) => s.id === session) && !live.some((l) => l.id === session);
  }

  function followInternal(session: string): void {
    if (!client) return;
    followSeq++;
    if (followedId && followedId !== session) {
      const prev = followedId;
      client.unsubscribe(prev);
      if (!client.forget(prev)) unwantedSessions.add(prev);
    }
    unwantedSessions.delete(session);
    followedId = session;
    followLine = null;
    client.subscribe(session);
    emit();
  }

  function openConnection(connId: number): void {
    ensureTransportListening();
    if (client) {
      client.dispose();
      client = null;
    }
    activeConnId = connId;
    clearConnectionData();

    const tunnel: Tunnel = {
      onEvent(listener) {
        activeTunnelListener = listener;
        return () => {
          if (activeTunnelListener === listener) activeTunnelListener = null;
        };
      },
      send(epoch, frames) {
        void Promise.resolve(transport.send(connId, epoch, frames)).catch((err: unknown) => {
          if (activeConnId !== connId || !activeTunnelListener) return;
          activeTunnelListener({
            kind: "status",
            epoch,
            status: { kind: "error", reason: err instanceof Error ? err.message : String(err) },
          });
        });
      },
      breakConnection(epoch, reason) {
        void Promise.resolve(transport.breakConnection(connId, epoch, reason)).catch(() => {});
      },
    };

    const nextClient = new WireClient(tunnel, {
      onSessionEnd: (session) => {
        if (activeConnId !== connId) return;
        if (session === followedId) {
          followLine = `${session} ended`;
          emit();
        }
      },
      onReconcileFailed: (session, op, code, text) => {
        if (activeConnId !== connId) return;
        if (op === "records.subscribe" && code === "unknown_op") {
          hasRecords = false;
          void fetchLiveFallback(connId, nextClient.getSnapshot().epoch);
          return;
        }
        if (op === "subscribe" && session === followedId) {
          followLine = `${code}: ${text}`;
          emit();
        }
      },
    });
    client = nextClient;

    nextClient.subscribeStore(() => {
      if (activeConnId !== connId) return;
      for (const sid of [...unwantedSessions]) {
        if (nextClient.forget(sid)) unwantedSessions.delete(sid);
      }
      const snap = nextClient.getSnapshot();
      if (snap.recordsLive && snap.status.kind === "connected") {
        hasRecords = true;
      }
      if (snap.status.kind === "connected" && snap.epoch !== lastConnectedEpoch) {
        lastConnectedEpoch = snap.epoch;
        void bootstrapEpoch(connId, snap.epoch);
      }
      emit();
    });

    // Publish the reset snapshot immediately so views never see stale rows
    // from a prior connection while waiting for `welcome`.
    emit();
  }

  async function startConnect<T>(run: (connId: number) => Promise<T>): Promise<T> {
    const prevConnId = activeConnId;
    const connId = ++nextConnId;
    openConnection(connId);
    try {
      return await run(connId);
    } catch (err) {
      if (activeConnId === connId) {
        client?.dispose();
        client = null;
        activeConnId = 0;
        clearConnectionData();
        if (prevConnId !== 0) {
          void Promise.resolve(transport.disconnect(prevConnId)).catch(() => {});
        }
        emit();
      }
      throw err;
    }
  }

  function requireOpen(): WireClient {
    if (!client) throw new Error("the connection is not open");
    return client;
  }

  function requireConnected(): WireClient {
    const c = requireOpen();
    if (c.getSnapshot().status.kind !== "connected") {
      throw new Error("not_ready: connection is not open");
    }
    return c;
  }

  function requireNonEmpty(value: string, label: string): string {
    if (!value.trim()) throw new Error(`${label} cannot be empty`);
    return value;
  }

  async function dispatchKnown(op: KnownOp, params: JsonObject, label: string): Promise<number> {
    requireConnected();
    const connId = activeConnId;
    const send = nextSend++;
    pushRequestLine({ id: String(send), op, label, state: { type: "pending" }, send });
    pendingOutcomes.push({ send, outcome: { type: "pending" } });
    emit();

    // Wait for the current macrotask turn (and all microtasks of the caller
    // awaiting the returned send ID) before delivering any immediate outcome.
    let callerSettled = false;
    setTimeout(() => {
      callerSettled = true;
    }, 0);
    const deliver = (fn: () => void) => {
      if (callerSettled) fn();
      else setTimeout(fn, 0);
    };

    void typedRequest(op, params).then(
      (reply) => {
        deliver(() => {
          if (activeConnId !== connId) return;
          updateRequestLine(send, { type: "ok" });
          if (reply.kind === "session") {
            pendingReplies.push({ type: "started", send, session: reply.session });
            followInternal(reply.session);
          } else if (reply.kind === "providers") {
            providers = reply.providers.filter((p) => p.id !== HIDDEN_PROVIDER).map(mapProvider);
          } else if (op === "stop" && !hasRecords && client) {
            void fetchLiveFallback(connId, client.getSnapshot().epoch);
          } else {
            const mapped = mapProtocolReply(send, op, reply);
            if (mapped) pendingReplies.push(mapped);
          }
          pendingOutcomes.push({ send, outcome: { type: "ok" } });
          emit();
        });
      },
      (err: unknown) => {
        deliver(() => {
          if (activeConnId !== connId) return;
          const msg = formatError(err);
          if (err instanceof WireError) {
            updateRequestLine(
              send,
              err.unknownOutcome ? { type: "unknown" } : { type: "error", code: err.code, text: err.message },
            );
          } else {
            updateRequestLine(send, { type: "error", code: "failed", text: msg });
          }
          pendingOutcomes.push({ send, outcome: { type: "failed", reason: msg } });
          emit();
        });
      },
    );
    return send;
  }

  return {
    kind: "native",

    connectLocal: (address, port, token, fallbacks) =>
      startConnect((connId) => transport.connectLocal(connId, address, port, token, fallbacks)),

    connectPair: (link, fallbacks) =>
      startConnect((connId) => transport.connectPair(connId, link, fallbacks)),

    connectPaired: (name, fallbacks) =>
      startConnect((connId) => transport.connectPaired(connId, name, fallbacks)),

    disconnect: async () => {
      const cid = activeConnId;
      activeConnId = 0;
      client?.dispose();
      client = null;
      clearConnectionData();
      await transport.disconnect(cid || null);
      emit();
    },

    forgetPairing: (name) => transport.forgetPairing(name),
    pairingName: (link) => transport.pairingName(link),

    follow: async (session) => {
      requireOpen();
      requireNonEmpty(session, "session");
      const connId = activeConnId;
      const seq = ++followSeq;
      if (isSessionStopped(session)) {
        await typedRequest("resume", { id: session });
        if (activeConnId !== connId || seq !== followSeq) return;
      }
      followInternal(session);
    },

    liveSessions: async () => {
      const c = requireOpen();
      if (hasRecords) return;
      await fetchLiveFallback(activeConnId, c.getSnapshot().epoch);
    },

    savedSessions: async (after) => {
      const c = requireOpen();
      const connId = activeConnId;
      const epoch = c.getSnapshot().epoch;
      const params: JsonObject = { limit: 256 };
      if (after) params.after = after;
      const reply = await typedRequest("sessions.saved", params);
      if (activeConnId !== connId || client?.getSnapshot().epoch !== epoch || reply.kind !== "sessions_saved") return;
      saved = after ? [...saved, ...reply.items] : reply.items;
      savedNext = reply.next;
      emit();
    },

    startSession: async (cwd) => {
      const params: JsonObject = {};
      if (cwd?.trim()) params.cwd = cwd;
      return dispatchKnown("start", params, cwd ?? "start");
    },

    startSessionWith: async (cwd, model, permission, effort, extra) => {
      const params: JsonObject = { permission_mode: mapPermissionWire(permission) };
      if (cwd?.trim()) params.cwd = cwd;
      if (model) params.model = model;
      if (effort) params.effort = effort;
      if (extra) {
        for (const [k, v] of Object.entries(extra)) {
          if (v !== undefined && !(k in params)) params[k] = v as JsonObject[string];
        }
      }
      return dispatchKnown("start", params, model ?? "start");
    },

    resumeSession: async (id) => dispatchKnown("resume", { id: requireNonEmpty(id, "id") }, id),
    resumeFolder: async (cwd) => dispatchKnown("resume", { cwd: requireNonEmpty(cwd, "cwd") }, cwd),
    prompt: async (session, text) => dispatchKnown("prompt", { session: requireNonEmpty(session, "session"), text }, text),
    steer: async (session, text) => dispatchKnown("steer", { session: requireNonEmpty(session, "session"), text }, text),
    followUp: async (session, text) =>
      dispatchKnown("follow_up", { session: requireNonEmpty(session, "session"), text }, text),
    abort: async (session) => dispatchKnown("abort", { session: requireNonEmpty(session, "session") }, "abort"),
    stop: async (session) => dispatchKnown("stop", { session: requireNonEmpty(session, "session") }, "stop"),
    setModel: async (session, model) =>
      dispatchKnown("set_model", { session: requireNonEmpty(session, "session"), model: requireNonEmpty(model, "model") }, model),
    setModelWithEffort: async (session, model, effort) => {
      const params: JsonObject = {
        session: requireNonEmpty(session, "session"),
        model: requireNonEmpty(model, "model"),
      };
      if (effort) params.effort = effort;
      return dispatchKnown("set_model", params, model);
    },
    setMode: async (session, permission, interaction) => {
      const params: JsonObject = { session: requireNonEmpty(session, "session") };
      if (permission) params.permission_mode = mapPermissionWire(permission);
      if (interaction) params.interaction_mode = interaction;
      if (!params.permission_mode && !params.interaction_mode) {
        throw new Error("set_mode needs a permission mode or an interaction mode");
      }
      return dispatchKnown("set_mode", params, "set_mode");
    },
    compact: async (session, text) => {
      const params: JsonObject = { session: requireNonEmpty(session, "session") };
      if (text) params.text = text;
      return dispatchKnown("compact", params, "compact");
    },
    answer: async (session, askId, answer) => {
      const encoded = encodeAskAnswer(answer);
      if (utf8ByteLength(JSON.stringify(encoded)) > MAX_ANSWER_BYTES) {
        throw new Error(`answer exceeds ${MAX_ANSWER_BYTES} byte limit`);
      }
      return dispatchKnown(
        "answer",
        {
          session: requireNonEmpty(session, "session"),
          ask_id: requireNonEmpty(askId, "ask_id"),
          answer: encoded,
        },
        "answer",
      );
    },
    organizeSession: async (session, action) => {
      const params: JsonObject = { session: requireNonEmpty(session, "session") };
      switch (action.type) {
        case "pin":
        case "unpin":
        case "unsnooze":
        case "settle":
        case "reopen":
        case "archive":
          params.action = action.type;
          break;
        case "snooze":
          params.action = "snooze";
          params.snoozed_until = action.until;
          break;
        case "markRead":
          params.action = "mark_read";
          if (action.seq !== null) params.seq = action.seq;
          break;
      }
      return dispatchKnown("session.organize", params, action.type);
    },
    listProviders: async () => dispatchKnown("providers.list", {}, "providers"),
    searchSessions: async (query, cwd, limit) => {
      const params: JsonObject = { query: requireNonEmpty(query, "query") };
      if (cwd?.trim()) params.cwd = cwd;
      if (limit !== null) params.limit = limit;
      return dispatchKnown("sessions.search", params, query);
    },
    aside: async (session, text, model) => {
      const params: JsonObject = { session: requireNonEmpty(session, "session"), text: requireNonEmpty(text, "text") };
      if (model) params.model = model;
      return dispatchKnown("session.aside", params, text);
    },
    handoff: async (session, goal, model) => {
      const params: JsonObject = { session: requireNonEmpty(session, "session") };
      if (goal?.trim()) params.goal = goal.trim();
      if (model) params.model = model;
      return dispatchKnown("session.handoff", params, "handoff");
    },
    pushRegister: async (device, token, platform) =>
      dispatchKnown(
        "push.register",
        {
          device_id: requireNonEmpty(device, "device"),
          token: requireNonEmpty(token, "token"),
          platform: requireNonEmpty(platform, "platform"),
        },
        "push.register",
      ),
    pushUnregister: async (device) =>
      dispatchKnown("push.unregister", { device_id: requireNonEmpty(device, "device") }, "push.unregister"),

    invoke: async <T = Record<string, unknown>>(
      op: string,
      params: Record<string, unknown> = {},
      opts?: { timeoutMs?: number },
    ) => {
      if (!CUSTOM_OP_RE.test(op)) {
        throw invokeError("bad_params: the op must be 1 to 128 bytes of letters, 0-9, '.', '_', and '-'");
      }
      if (STREAM_OPS.has(op)) {
        throw invokeError("bad_params: a subscription does not go as a custom op");
      }
      if (!isPlainObject(params)) {
        throw invokeError("bad_params: the params are not a JSON object");
      }
      if (!client || client.getSnapshot().status.kind !== "connected") {
        throw invokeError("not_connected: connection is not open");
      }
      try {
        return (await client.customRequest(op, params as JsonObject, opts)) as T;
      } catch (err) {
        if (err instanceof WireError) {
          throw invokeError(`${err.code}: ${err.message}`);
        }
        throw invokeError(err instanceof Error ? err.message : String(err));
      }
    },

    invokeOp: async (op, paramsJson) => {
      const c = requireConnected();
      if (!CUSTOM_OP_RE.test(op)) {
        throw new Error("the op must be 1 to 128 bytes of letters, 0-9, '.', '_', and '-'");
      }
      if (STREAM_OPS.has(op)) {
        throw new Error("a subscription does not go as a custom op");
      }
      let parsed: unknown;
      try {
        parsed = JSON.parse(paramsJson);
      } catch {
        throw new Error("the params are not valid JSON");
      }
      if (!isPlainObject(parsed)) {
        throw new Error("the params are not a JSON object");
      }
      const connId = activeConnId;
      const send = nextSend++;
      pushRequestLine({ id: String(send), op, label: op, state: { type: "pending" }, send });
      pendingOutcomes.push({ send, outcome: { type: "pending" } });
      emit();

      let callerSettled = false;
      setTimeout(() => {
        callerSettled = true;
      }, 0);
      const deliver = (fn: () => void) => {
        if (callerSettled) fn();
        else setTimeout(fn, 0);
      };

      void c.customRequest(op, parsed).then(
        (result) => {
          deliver(() => {
            if (activeConnId !== connId) return;
            updateRequestLine(send, { type: "ok" });
            pendingReplies.push({ type: "custom", send, op, json: JSON.stringify(result) });
            pendingOutcomes.push({ send, outcome: { type: "ok" } });
            emit();
          });
        },
        (err: unknown) => {
          deliver(() => {
            if (activeConnId !== connId) return;
            const msg = formatError(err);
            updateRequestLine(
              send,
              err instanceof WireError
                ? err.unknownOutcome
                  ? { type: "unknown" }
                  : { type: "error", code: err.code, text: err.message }
                : { type: "error", code: "failed", text: msg },
            );
            pendingOutcomes.push({ send, outcome: { type: "failed", reason: msg } });
            emit();
          });
        },
      );
      return send;
    },

    becameActive: async () => {
      if (activeConnId === 0) return;
      await transport.becameActive(activeConnId);
    },

    addSnapshotListener: (listener) => {
      snapshotListeners.add(listener);
      return () => {
        snapshotListeners.delete(listener);
      };
    },
  };
}
