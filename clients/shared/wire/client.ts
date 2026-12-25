// Reactive protocol 1 wire client over a thin native `Tunnel` (ADR 0019).
// Owns request tracking, deadlines, subscription reconciliation, session fold
// state, and live records feed state. Pure TypeScript, zero external imports.

import {
  DEFAULT_CUSTOM_TIMEOUT_MS,
  KNOWN_OPS_SET,
  MAX_EXPIRED_IDS,
  MAX_IN_FLIGHT,
  MAX_PARAMS_DEPTH,
  MAX_PARAMS_VALUES,
  MAX_SUBSCRIPTIONS,
  RECORDS_RETRY_MS,
  REQUEST_BYTES,
  SERVER_FRAME_BYTES,
  STREAM_OPS,
  deadlineMs,
  hasLoneSurrogate,
  utf8ByteLength,
  type KnownOp,
} from "./bounds";
import { isPlainObject } from "./check";
import { applyEvent, applySubscribed, buildAckFrame, createSessionState, subscribeParams } from "./fold";
import { decodeFrameJson, parseServerFrame } from "./frame";
import { applyRecordChange, applyRecordsEnd, applyRecordsSubscribed, createRecordsFeed } from "./records";
import {
  ProtocolBreakError,
  WireError,
  type FollowHold,
  type FollowState,
  type JsonObject,
  type RecordsFeedState,
  type SentOp,
  type ServerFrame,
  type SessionFoldState,
  type Tunnel,
  type TunnelEvent,
  type TunnelStatus,
  type WireReply,
} from "./types";

interface SessionEntry {
  state: SessionFoldState;
  wanted: boolean;
  stated: number;
}

type StopReason = { kind: "ended"; instance_id: string } | { kind: "refused" };

interface ServerAnswer {
  stop: StopReason;
  stated: number;
}

interface PendingRequest {
  id: string;
  epoch: number;
  sent: SentOp;
  session: string | null;
  sub: string | null;
  /** Statement number for internal reconciliation requests; `null` for host requests. */
  stated: number | null;
  instance_id: string | null;
  deadline_ms: number | null;
  timer: ReturnType<typeof setTimeout> | null;
  resolve?: (reply: WireReply) => void;
  reject?: (err: WireError) => void;
}

export interface OutstandingRequest {
  id: string;
  op: string;
  deadline_ms: number | null;
}

export interface WireClientSnapshot {
  epoch: number;
  status: TunnelStatus;
  extensions: readonly string[];
  sessions: ReadonlyMap<string, SessionFoldState>;
  records: RecordsFeedState;
  recordsLive: boolean;
  outstanding: readonly OutstandingRequest[];
}

export interface WireClientOptions {
  /** Override max inbound server frame size in bytes (for tests). */
  frameByteLimit?: number;
  /** Override default local timeout for custom ops (default 315 s, matching `socket.rs`). */
  customTimeoutMs?: number;
  /** Override delayed retry pause after `records_end` or transient `records.subscribe` refusal (default 1 s). */
  recordsRetryMs?: number;
  /** Called when a session subscription ends (`session_end`). */
  onSessionEnd?: (session: string, crashed: boolean) => void;
  /** Called when a reconciliation op (`subscribe`, `unsubscribe`, `records.subscribe`, `records.unsubscribe`) is refused. */
  onReconcileFailed?: (
    session: string,
    op: "subscribe" | "unsubscribe" | "records.subscribe" | "records.unsubscribe",
    code: string,
    text: string,
  ) => void;
  /** Called when the records subscription ends (`records_end`). */
  onRecordsEnded?: () => void;
  /** Called when a protocol break occurs on the active epoch. */
  onProtocolBreak?: (reason: string) => void;
}

const CUSTOM_OP_RE = /^[A-Za-z0-9._-]{1,128}$/;

/** Highest connection epoch already claimed by a `WireClient` on each `Tunnel`. */
const claimedTunnelEpoch = new WeakMap<Tunnel, number>();

function subscribeFits(session: string): boolean {
  const longest = JSON.stringify({
    type: "req",
    id: "18446744073709551615",
    op: "subscribe",
    params: { session, answers: true },
  });
  return utf8ByteLength(longest) <= REQUEST_BYTES;
}

function compareRequestIds(a: string, b: string): number {
  if (a.length !== b.length) return a.length - b.length;
  return a < b ? -1 : a > b ? 1 : 0;
}

/**
 * Validates outbound request params against the server's JSON decode bounds
 * (`MAX_PARAMS_VALUES = 65_528`, `MAX_PARAMS_DEPTH = 63`, mirroring `operation.rs`).
 */
function checkOutboundParams(params: unknown, op: string): asserts params is JsonObject {
  if (!isPlainObject(params)) {
    throw new WireError("bad_params", "params must be a JSON object", op);
  }
  const seen = new Set<object>();
  let values = 0;

  const visit = (value: unknown, depth: number): void => {
    values++;
    if (values > MAX_PARAMS_VALUES) {
      throw new WireError("too_large", `request params exceed ${MAX_PARAMS_VALUES} JSON values`, op);
    }
    if (value === null || typeof value === "boolean") return;
    if (typeof value === "string") {
      if (hasLoneSurrogate(value)) {
        throw new WireError("bad_params", "request params contain lone UTF-16 surrogate", op);
      }
      return;
    }
    if (typeof value === "number") {
      if (!Number.isFinite(value)) {
        throw new WireError("bad_params", "request params contain non-finite number", op);
      }
      return;
    }
    if (Array.isArray(value)) {
      if (depth > MAX_PARAMS_DEPTH) {
        throw new WireError("too_large", `request params exceed depth ${MAX_PARAMS_DEPTH}`, op);
      }
      if (seen.has(value)) {
        throw new WireError("bad_params", "request params contain circular reference", op);
      }
      seen.add(value);
      for (const item of value) {
        visit(item === undefined ? null : item, depth + 1);
      }
      seen.delete(value);
      return;
    }
    if (typeof value === "object") {
      if (depth > MAX_PARAMS_DEPTH) {
        throw new WireError("too_large", `request params exceed depth ${MAX_PARAMS_DEPTH}`, op);
      }
      if (seen.has(value)) {
        throw new WireError("bad_params", "request params contain circular reference", op);
      }
      seen.add(value);
      for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
        if (v === undefined) continue;
        if (hasLoneSurrogate(k)) {
          throw new WireError("bad_params", "request params key contains lone UTF-16 surrogate", op);
        }
        values++;
        if (values > MAX_PARAMS_VALUES) {
          throw new WireError("too_large", `request params exceed ${MAX_PARAMS_VALUES} JSON values`, op);
        }
        visit(v, depth + 1);
      }
      seen.delete(value);
      return;
    }
    throw new WireError("bad_params", `unsupported value type in params: ${typeof value}`, op);
  };

  visit(params, 1);
}

/**
 * Stateful wire protocol 1 client bound to one `Tunnel`.
 * Compatible with React's `useSyncExternalStore(client.subscribeStore, client.getSnapshot)`.
 */
export class WireClient {
  private readonly tunnel: Tunnel;
  private readonly frameByteLimit: number;
  private readonly customTimeoutMs: number;
  private readonly recordsRetryMs: number;
  private readonly opts: WireClientOptions;
  private readonly unsubTunnel: () => void;

  // Durable across connections / epochs:
  private readonly sessions = new Map<string, SessionEntry>();
  private statements = 0;
  private records: RecordsFeedState = createRecordsFeed();
  private recordsWanted = false;
  private recordsStated = 0;
  private disposed = false;

  // Per-epoch connection state:
  private readonly minEpoch: number;
  private activeEpoch = 0;
  private status: TunnelStatus = { kind: "starting" };
  private connectionOpen = false;
  private epochBroken = false;
  private extensions: string[] = [];
  private nextId = 0;
  private readonly requests = new Map<string, PendingRequest>();
  /** `subId -> sessionId` */
  private readonly subs = new Map<string, string>();
  /** Last stop answer per session for reconciliation holds. */
  private readonly answers = new Map<string, ServerAnswer>();
  /** `sessionId -> instanceId` replaced per `history` `instance_changed`. */
  private readonly replaced = new Map<string, string>();
  /** Subs that got `unknown_sub` on unsubscribe; late events for them are dropped. */
  private readonly gone = new Set<string>();
  /** Locally expired request IDs (insertion-ordered Set); late server replies are ignored cleanly. */
  private readonly expired = new Set<string>();
  private recordsLive = false;
  /** True after a clean `records.unsubscribe` on this epoch so a racing trailing `records_end` is ignored. */
  private recordsUnsubscribedOnEpoch = false;
  /** Statement number for which records reconciliation is held on this epoch (`null` when not held). */
  private recordsHeldStated: number | null = null;
  private recordsRetryTimer: ReturnType<typeof setTimeout> | null = null;

  // Reactive store subscribers:
  private readonly listeners = new Set<() => void>();
  private snapshot: WireClientSnapshot;
  private dirty = false;

  constructor(tunnel: Tunnel, opts: WireClientOptions = {}) {
    this.tunnel = tunnel;
    this.frameByteLimit = opts.frameByteLimit ?? SERVER_FRAME_BYTES;
    this.customTimeoutMs = opts.customTimeoutMs ?? DEFAULT_CUSTOM_TIMEOUT_MS;
    this.recordsRetryMs = opts.recordsRetryMs ?? RECORDS_RETRY_MS;
    this.opts = opts;
    // A replacement client attaching to a previously used tunnel must wait for a fresh epoch
    // so request IDs cannot collide with requests still in flight from the previous client.
    this.minEpoch = (claimedTunnelEpoch.get(tunnel) ?? 0) + 1;
    this.snapshot = this.buildSnapshot();
    this.unsubTunnel = this.tunnel.onEvent((event) => this.handleTunnelEvent(event));
  }

  /** Detaches from the tunnel, marks the client closed, and rejects all pending host requests. */
  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.connectionOpen = false;
    this.status = { kind: "closed", code: null, will_reconnect: false };
    this.unsubTunnel();
    this.resetConnectionState("client disposed");
    this.snapshot = this.buildSnapshot();
    this.listeners.clear();
  }

  // -------------------------------------------------------------------------
  // Store subscription (`useSyncExternalStore`-compatible)
  // -------------------------------------------------------------------------

  readonly subscribeStore = (listener: () => void): (() => void) => {
    if (this.disposed) return () => {};
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  readonly getSnapshot = (): WireClientSnapshot => this.snapshot;

  hasExtension(name: string): boolean {
    return this.extensions.includes(name);
  }

  getSession(session: string): SessionFoldState | null {
    return this.sessions.get(session)?.state ?? null;
  }

  getRecords(): RecordsFeedState {
    return this.records;
  }

  isSubscribed(session: string): boolean {
    return this.liveSub(session) !== null;
  }

  /** Derived follow status for `session` (mirrors `Client::follow` in Rust). */
  follow(session: string): FollowState | null {
    const entry = this.sessions.get(session);
    if (!entry) return null;
    if (!entry.wanted) return { kind: "unwanted" };
    if (!this.connectionOpen) return { kind: "waiting", wait: { kind: "connection" } };

    const hold = this.holdOf(session, entry.stated);
    if (hold !== null) return { kind: "held", hold };
    if (this.inFlight(session, "unsubscribe")) return { kind: "waiting", wait: { kind: "ending" } };
    if (this.liveSub(session) !== null) return { kind: "live" };
    if (this.inFlight(session, "subscribe")) return { kind: "subscribing" };
    if (this.activeSubscriptionCount() >= MAX_SUBSCRIPTIONS) {
      const unwanted: string[] = [];
      for (const s of this.subs.values()) {
        if (!this.sessions.get(s)?.wanted) unwanted.push(s);
      }
      for (const req of this.requests.values()) {
        if (req.sent.kind === "known" && req.sent.op === "subscribe" && req.session) {
          if (!this.sessions.get(req.session)?.wanted) unwanted.push(req.session);
        }
      }
      unwanted.sort();
      return { kind: "waiting", wait: { kind: "places", unwanted } };
    }
    return { kind: "waiting", wait: { kind: "requests" } };
  }

  /** Host requests currently waiting for replies, in send order. */
  outstanding(): OutstandingRequest[] {
    if (!this.connectionOpen) return [];
    return this.hostRequests().map((r) => ({
      id: r.id,
      op: r.sent.op,
      deadline_ms: r.deadline_ms,
    }));
  }

  // -------------------------------------------------------------------------
  // Host intent: session subscriptions & live records feed
  // -------------------------------------------------------------------------

  /** Expresses intent to follow `session` (reconciled immediately if ready, and on reconnect). */
  subscribe(session: string): void {
    if (this.disposed) {
      throw new WireError("not_ready", "client is disposed", "subscribe");
    }
    if (hasLoneSurrogate(session)) {
      throw new WireError("bad_params", "session id contains lone UTF-16 surrogate", "subscribe");
    }
    const existing = this.sessions.get(session);
    if (!existing?.wanted) {
      let wantedCount = 0;
      for (const s of this.sessions.values()) {
        if (s.wanted) wantedCount++;
      }
      if (wantedCount >= MAX_SUBSCRIPTIONS) {
        throw new WireError("too_many_subscriptions", `at most ${MAX_SUBSCRIPTIONS} followed sessions`, "subscribe");
      }
    }
    if (!subscribeFits(session)) {
      throw new WireError("too_large", "session id exceeds request frame bound", "subscribe");
    }
    this.statements++;
    if (existing) {
      existing.wanted = true;
      existing.stated = this.statements;
    } else {
      this.sessions.set(session, {
        state: createSessionState(),
        wanted: true,
        stated: this.statements,
      });
    }
    this.flushOutbound(this.activeEpoch, this.pump());
    this.markDirtyAndNotify();
  }

  /** Stops following `session` (reconciled immediately or once any in-flight subscribe finishes). */
  unsubscribe(session: string): void {
    if (this.disposed) return;
    const existing = this.sessions.get(session);
    if (!existing) return;
    this.statements++;
    existing.wanted = false;
    existing.stated = this.statements;
    this.flushOutbound(this.activeEpoch, this.pump());
    this.markDirtyAndNotify();
  }

  /** Drops folded state of an unwanted session that has no live or in-flight subscription. */
  forget(session: string): boolean {
    const existing = this.sessions.get(session);
    if (!existing || existing.wanted || this.attached(session)) return false;
    this.sessions.delete(session);
    this.answers.delete(session);
    this.replaced.delete(session);
    this.markDirtyAndNotify();
    return true;
  }

  /** Enables the live records feed (reconciled immediately if connected, on reconnect, and after Hub restarts). */
  subscribeRecords(): void {
    if (this.disposed) {
      throw new WireError("not_ready", "client is disposed", "records.subscribe");
    }
    this.statements++;
    this.recordsWanted = true;
    this.recordsStated = this.statements;
    this.recordsHeldStated = null;
    this.clearRecordsRetryTimer();
    this.flushOutbound(this.activeEpoch, this.pump());
    this.markDirtyAndNotify();
  }

  /** Disables the live records feed and unsubscribes on the active connection if live. */
  unsubscribeRecords(): void {
    if (this.disposed) return;
    this.statements++;
    this.recordsWanted = false;
    this.recordsStated = this.statements;
    this.recordsHeldStated = null;
    this.clearRecordsRetryTimer();
    this.flushOutbound(this.activeEpoch, this.pump());
    this.markDirtyAndNotify();
  }

  // -------------------------------------------------------------------------
  // Host requests (known & custom operations)
  // -------------------------------------------------------------------------

  /** Sends a typed wire operation and resolves with its parsed `WireReply`. */
  request<T extends WireReply = WireReply>(
    op: KnownOp,
    params: JsonObject = {},
    opts?: { timeoutMs?: number },
  ): Promise<T> {
    if (this.disposed) {
      return Promise.reject(new WireError("not_ready", "client is disposed", op));
    }
    if (STREAM_OPS.has(op)) {
      return Promise.reject(
        new WireError("subscription_op", "use subscribe()/unsubscribe()/subscribeRecords()/unsubscribeRecords()", op),
      );
    }
    if (!KNOWN_OPS_SET.has(op)) {
      return Promise.reject(new WireError("invalid_op", `unknown known op: ${op}`, op));
    }
    try {
      checkOutboundParams(params, op);
    } catch (err) {
      return Promise.reject(err);
    }
    const session = typeof params.session === "string" ? params.session : null;
    return this.sendHostRequest<T>({ kind: "known", op }, params, session, opts?.timeoutMs);
  }

  /** Sends an extension/custom operation and resolves with its raw JSON result object. */
  async customRequest(
    op: string,
    params: JsonObject = {},
    opts?: { timeoutMs?: number },
  ): Promise<JsonObject> {
    if (this.disposed) {
      throw new WireError("not_ready", "client is disposed", op);
    }
    if (typeof op !== "string" || !CUSTOM_OP_RE.test(op) || STREAM_OPS.has(op)) {
      throw new WireError("invalid_op", `invalid custom op: ${op}`, op);
    }
    checkOutboundParams(params, op);
    const timeout =
      opts?.timeoutMs !== undefined
        ? Math.min(Math.max(1, opts.timeoutMs), DEFAULT_CUSTOM_TIMEOUT_MS)
        : this.customTimeoutMs;
    const reply = await this.sendHostRequest<Extract<WireReply, { kind: "custom" }>>(
      { kind: "custom", op },
      params,
      typeof params.session === "string" ? params.session : null,
      timeout,
    );
    return reply.result;
  }

  // -------------------------------------------------------------------------
  // Single ordered tunnel event handler (ADR 0019 §2)
  // -------------------------------------------------------------------------

  private handleTunnelEvent(event: TunnelEvent): void {
    if (this.disposed || event.epoch < this.minEpoch || event.epoch < this.activeEpoch) return;

    if (event.epoch > this.activeEpoch) {
      this.resetConnectionState("connection epoch changed");
      this.activeEpoch = event.epoch;
      this.epochBroken = false;
      this.connectionOpen = false;
      this.dirty = true;
    }

    if (event.kind === "status") {
      this.handleStatus(event.status, event.epoch);
    } else {
      this.handleFrames(event.frames, event.epoch);
    }

    this.flushNotifyIfDirty();
  }

  private handleStatus(status: TunnelStatus, epoch: number): void {
    if (this.disposed || this.activeEpoch !== epoch || this.epochBroken) return;

    this.status = status;
    this.dirty = true;

    if (status.kind === "connected") {
      const prevClaimed = claimedTunnelEpoch.get(this.tunnel) ?? 0;
      if (epoch > prevClaimed) claimedTunnelEpoch.set(this.tunnel, epoch);
      this.connectionOpen = true;
      this.extensions = status.extensions.slice();
      this.flushOutbound(epoch, this.pump());
    } else if (
      status.kind === "reconnecting" ||
      status.kind === "closed" ||
      status.kind === "refused" ||
      status.kind === "error"
    ) {
      this.connectionOpen = false;
      this.resetConnectionState(`connection ${status.kind}`);
    }
  }

  private handleFrames(frames: string[], epoch: number): void {
    if (this.disposed || this.activeEpoch !== epoch || this.epochBroken || frames.length === 0) return;

    if (!this.connectionOpen) {
      this.triggerProtocolBreak("frames before connected");
      return;
    }

    for (const text of frames) {
      if (this.disposed || this.activeEpoch !== epoch || this.epochBroken || !this.connectionOpen) {
        return;
      }
      const outbound: string[] = [];
      try {
        const value = decodeFrameJson(text, this.frameByteLimit);
        const parsed = parseServerFrame(value, (id) => {
          const pending = this.requests.get(id);
          if (pending) return pending.sent;
          if (this.expired.has(id)) return { kind: "custom", op: "" };
          return null;
        });
        this.applyFrame(parsed, outbound);
        // Callbacks inside `applyFrame` may have disposed the client or moved to a newer epoch.
        if (this.disposed || this.activeEpoch !== epoch || this.epochBroken || !this.connectionOpen) {
          return;
        }
        outbound.push(...this.pump());
      } catch (err) {
        if (err instanceof ProtocolBreakError) {
          if (!this.disposed && this.activeEpoch === epoch) {
            this.triggerProtocolBreak(err.reason);
          }
          return;
        }
        throw err;
      }
      this.flushOutbound(epoch, outbound);
    }
  }

  private triggerProtocolBreak(reason: string): void {
    const epoch = this.activeEpoch;
    this.epochBroken = true;
    this.connectionOpen = false;
    this.status = { kind: "error", reason: `wire protocol break: ${reason}` };
    this.resetConnectionState(`wire protocol break: ${reason}`);
    this.dirty = true;
    this.tunnel.breakConnection(epoch, reason);
    this.opts.onProtocolBreak?.(reason);
  }

  private applyFrame(frame: ServerFrame, outbound: string[]): void {
    switch (frame.type) {
      case "res": {
        const req = this.requests.get(frame.id);
        if (!req) {
          this.expired.delete(frame.id);
          return;
        }
        this.requests.delete(frame.id);
        if (req.timer !== null) clearTimeout(req.timer);
        this.dirty = true;
        this.handleReply(req, frame, outbound);
        return;
      }
      case "event": {
        if (this.gone.has(frame.sub)) return;
        const session = this.subs.get(frame.sub);
        if (!session) throw new ProtocolBreakError("event of no subscription");
        const entry = this.sessions.get(session);
        if (!entry) throw new ProtocolBreakError("event of unknown session");
        const fromSeq = entry.state.seq;
        entry.state = applyEvent(entry.state, frame.event);
        const ack = buildAckFrame(frame.sub, fromSeq, entry.state.seq);
        if (ack) outbound.push(ack);
        this.dirty = true;
        return;
      }
      case "session_end": {
        if (this.gone.has(frame.sub)) return;
        const session = this.subs.get(frame.sub);
        if (!session) throw new ProtocolBreakError("end of no subscription");
        this.subs.delete(frame.sub);
        const entry = this.sessions.get(session);
        if (entry && entry.state.instance_id !== null) {
          this.answers.set(session, {
            stop: { kind: "ended", instance_id: entry.state.instance_id },
            stated: entry.stated,
          });
        }
        this.dirty = true;
        this.opts.onSessionEnd?.(session, frame.crashed);
        return;
      }
      case "record": {
        if (!this.recordsLive) throw new ProtocolBreakError("record frame");
        this.records =
          frame.frame.kind === "change"
            ? applyRecordChange(this.records, frame.frame.change)
            : applyRecordsSubscribed(frame.frame.records, frame.frame.more);
        this.dirty = true;
        return;
      }
      case "records_end": {
        if (!this.recordsLive) {
          // A Hub exit racing with `records.unsubscribe` can emit `records_end` right after
          // the unsubscribe reply; consume that single trailing frame without breaking.
          if (this.recordsUnsubscribedOnEpoch) {
            this.recordsUnsubscribedOnEpoch = false;
            return;
          }
          throw new ProtocolBreakError("records end");
        }
        this.recordsLive = false;
        this.recordsUnsubscribedOnEpoch = false;
        this.records = applyRecordsEnd(this.records);
        if (this.recordsWanted) {
          this.recordsHeldStated = this.recordsStated;
          this.scheduleRecordsRetry(this.activeEpoch, this.recordsStated);
        }
        this.dirty = true;
        this.opts.onRecordsEnded?.();
        return;
      }
    }
  }

  private handleReply(
    req: PendingRequest,
    frame: Extract<ServerFrame, { type: "res" }>,
    outbound: string[],
  ): void {
    const knownOp = req.sent.kind === "known" ? req.sent.op : null;

    // 1. Internal session reconciliation: subscribe
    if (knownOp === "subscribe" && req.session !== null && req.stated !== null) {
      if (frame.ok && frame.reply.kind === "subscribe") {
        const { sub, subscribed } = frame.reply;
        if (this.subs.has(sub) || this.gone.has(sub)) {
          throw new ProtocolBreakError("subscribe sub");
        }
        const entry = this.sessions.get(req.session);
        if (!entry) throw new ProtocolBreakError("subscribe session missing");
        this.answers.delete(req.session);
        const fromSeq = entry.state.seq;
        entry.state = applySubscribed(entry.state, subscribed);
        const creditBase = subscribed.kind === "snapshot" ? entry.state.seq : fromSeq;
        const ack = buildAckFrame(sub, creditBase, entry.state.seq);
        if (ack) outbound.push(ack);
        this.subs.set(sub, req.session);
      } else if (!frame.ok) {
        this.handleReconcileRefusal(req.session, "subscribe", frame.code, frame.text, req.stated);
      }
      return;
    }

    // 2. Internal session reconciliation: unsubscribe
    if (knownOp === "unsubscribe" && req.session !== null && req.sub !== null && req.stated !== null) {
      if (!frame.ok && frame.code !== "unknown_sub") {
        this.handleReconcileRefusal(req.session, "unsubscribe", frame.code, frame.text, req.stated);
      } else {
        const existed = this.subs.delete(req.sub);
        if (existed && !frame.ok) this.gone.add(req.sub);
      }
      return;
    }

    // 3. Internal records reconciliation: never overwrite host `recordsWanted` intent.
    if (knownOp === "records.subscribe" && req.stated !== null) {
      if (frame.ok && frame.reply.kind === "records") {
        this.recordsLive = true;
        this.recordsUnsubscribedOnEpoch = false;
        this.recordsHeldStated = null;
        this.clearRecordsRetryTimer();
        this.records = applyRecordsSubscribed(frame.reply.records, frame.reply.more);
      } else if (!frame.ok && req.stated === this.recordsStated) {
        this.recordsHeldStated = req.stated;
        if (frame.code === "busy" || frame.code === "timeout") {
          this.scheduleRecordsRetry(req.epoch, req.stated);
        }
        this.opts.onReconcileFailed?.("", "records.subscribe", frame.code, frame.text);
      }
      return;
    }

    if (knownOp === "records.unsubscribe" && req.stated !== null) {
      if (frame.ok || frame.code === "unknown_sub") {
        const wasLive = this.recordsLive;
        this.recordsLive = false;
        this.recordsUnsubscribedOnEpoch = wasLive;
        this.recordsHeldStated = null;
      } else if (req.stated === this.recordsStated) {
        this.recordsHeldStated = req.stated;
        this.opts.onReconcileFailed?.("", "records.unsubscribe", frame.code, frame.text);
      }
      return;
    }

    // 4. `history` `instance_changed` lifts `Hold::Ended` for the replaced instance
    if (
      knownOp === "history" &&
      !frame.ok &&
      frame.code === "instance_changed" &&
      req.session !== null &&
      req.instance_id !== null
    ) {
      const current = this.sessions.get(req.session)?.state.instance_id;
      if (current === req.instance_id) {
        this.replaced.set(req.session, req.instance_id);
      }
    }

    // Settle host promise. Server `timeout` replies have an unknown outcome (`wire-protocol.md`).
    if (frame.ok) {
      req.resolve?.(frame.reply);
    } else {
      req.reject?.(new WireError(frame.code, frame.text, req.sent.op, frame.code === "timeout"));
    }
  }

  private handleReconcileRefusal(
    session: string,
    op: "subscribe" | "unsubscribe",
    code: string,
    text: string,
    stated: number,
  ): void {
    const entry = this.sessions.get(session);
    if (!entry || entry.stated !== stated) return;
    this.answers.set(session, { stop: { kind: "refused" }, stated });
    this.opts.onReconcileFailed?.(session, op, code, text);
  }

  private scheduleRecordsRetry(epoch: number, stated: number): void {
    this.clearRecordsRetryTimer();
    this.recordsRetryTimer = setTimeout(() => {
      this.recordsRetryTimer = null;
      if (
        this.disposed ||
        this.activeEpoch !== epoch ||
        this.epochBroken ||
        !this.connectionOpen ||
        !this.recordsWanted ||
        this.recordsStated !== stated
      ) {
        return;
      }
      this.recordsHeldStated = null;
      this.flushOutbound(epoch, this.pump());
      this.markDirtyAndNotify();
    }, this.recordsRetryMs);
  }

  private clearRecordsRetryTimer(): void {
    if (this.recordsRetryTimer !== null) {
      clearTimeout(this.recordsRetryTimer);
      this.recordsRetryTimer = null;
    }
  }

  // -------------------------------------------------------------------------
  // Reconciliation pump (`reconcile.rs`)
  // -------------------------------------------------------------------------

  private pump(): string[] {
    if (!this.connectionOpen || this.disposed) return [];
    const outbound: string[] = [];

    // Reconcile records feed if not held for the current statement and no records op is in flight.
    const recordsHeld = this.recordsHeldStated === this.recordsStated;
    if (
      !recordsHeld &&
      !this.anyInFlight("records.subscribe") &&
      !this.anyInFlight("records.unsubscribe")
    ) {
      if (this.recordsWanted && !this.recordsLive) {
        const sent = this.trySendInternal(
          { kind: "known", op: "records.subscribe" },
          {},
          null,
          null,
          this.recordsStated,
        );
        if (sent && sent !== "too_large") outbound.push(sent);
      } else if (!this.recordsWanted && this.recordsLive) {
        const sent = this.trySendInternal(
          { kind: "known", op: "records.unsubscribe" },
          {},
          null,
          null,
          this.recordsStated,
        );
        if (sent && sent !== "too_large") outbound.push(sent);
      }
    }

    // Reconcile session subscriptions in lexicographical session order.
    const due: Array<{ session: string; sub: string | null; stated: number }> = [];
    for (const [session, entry] of this.sessions) {
      if (this.holdOf(session, entry.stated) !== null) continue;
      if (this.inFlight(session, "subscribe") || this.inFlight(session, "unsubscribe")) continue;
      const live = this.liveSub(session);
      if (entry.wanted && live === null) {
        due.push({ session, sub: null, stated: entry.stated });
      } else if (!entry.wanted && live !== null) {
        due.push({ session, sub: live, stated: entry.stated });
      }
    }
    due.sort((a, b) => (a.session < b.session ? -1 : a.session > b.session ? 1 : 0));

    for (const item of due) {
      if (this.requests.size >= MAX_IN_FLIGHT) break;
      if (item.sub !== null) {
        const frame = this.trySendInternal(
          { kind: "known", op: "unsubscribe" },
          { sub: item.sub },
          item.session,
          item.sub,
          item.stated,
        );
        if (frame === "too_large") {
          this.answers.set(item.session, { stop: { kind: "refused" }, stated: item.stated });
        } else if (frame !== null) {
          outbound.push(frame);
        } else {
          break;
        }
      } else {
        if (this.activeSubscriptionCount() >= MAX_SUBSCRIPTIONS) continue;
        const entry = this.sessions.get(item.session);
        if (!entry) continue;
        let frame = this.trySendInternal(
          { kind: "known", op: "subscribe" },
          subscribeParams(entry.state, item.session),
          item.session,
          null,
          item.stated,
        );
        // Fallback: if `after.instance_id` pushed the frame over REQUEST_BYTES, subscribe without `after`.
        if (frame === "too_large" && entry.state.instance_id !== null) {
          frame = this.trySendInternal(
            { kind: "known", op: "subscribe" },
            { session: item.session, answers: true },
            item.session,
            null,
            item.stated,
          );
        }
        if (frame === "too_large") {
          this.answers.set(item.session, { stop: { kind: "refused" }, stated: item.stated });
        } else if (frame !== null) {
          outbound.push(frame);
        } else {
          break;
        }
      }
    }

    return outbound;
  }

  private trySendInternal(
    sent: SentOp,
    params: JsonObject,
    session: string | null,
    sub: string | null,
    stated: number,
  ): string | "too_large" | null {
    if (!this.connectionOpen || this.disposed || this.requests.size >= MAX_IN_FLIGHT) return null;
    const id = String(this.nextId);
    const frame = JSON.stringify({ type: "req", id, op: sent.op, params });
    if (utf8ByteLength(frame) > REQUEST_BYTES) return "too_large";
    this.nextId++;
    this.requests.set(id, {
      id,
      epoch: this.activeEpoch,
      sent,
      session,
      sub,
      stated,
      instance_id: typeof params.instance_id === "string" ? params.instance_id : null,
      deadline_ms: deadlineMs(sent.op, sent.kind === "custom"),
      timer: null,
    });
    return frame;
  }

  private sendHostRequest<T extends WireReply>(
    sent: SentOp,
    params: JsonObject,
    session: string | null,
    timeoutMs?: number,
  ): Promise<T> {
    if (this.disposed || !this.connectionOpen) {
      return Promise.reject(new WireError("not_ready", "connection is not ready", sent.op));
    }
    if (this.requests.size >= MAX_IN_FLIGHT) {
      return Promise.reject(new WireError("busy", `at most ${MAX_IN_FLIGHT} requests in flight`, sent.op));
    }
    const id = String(this.nextId);
    const epoch = this.activeEpoch;
    const frame = JSON.stringify({ type: "req", id, op: sent.op, params });
    if (utf8ByteLength(frame) > REQUEST_BYTES) {
      return Promise.reject(new WireError("too_large", "request frame exceeds 25 MiB limit", sent.op));
    }
    this.nextId++;
    const dl = deadlineMs(sent.op, sent.kind === "custom");

    return new Promise<T>((resolve, reject) => {
      const req: PendingRequest = {
        id,
        epoch,
        sent,
        session,
        sub: null,
        stated: null,
        instance_id: typeof params.instance_id === "string" ? params.instance_id : null,
        deadline_ms: dl,
        timer: null,
        resolve: resolve as (r: WireReply) => void,
        reject,
      };
      if (timeoutMs !== undefined && timeoutMs > 0) {
        req.timer = setTimeout(() => {
          this.expireRequest(req, `request ${sent.op} timed out locally`);
        }, timeoutMs);
      }
      this.requests.set(id, req);
      try {
        this.flushOutbound(epoch, [frame]);
      } catch (err) {
        this.requests.delete(id);
        if (req.timer !== null) clearTimeout(req.timer);
        reject(
          err instanceof WireError
            ? err
            : new WireError("failed", err instanceof Error ? err.message : String(err), sent.op),
        );
        return;
      }
      this.markDirtyAndNotify();
    });
  }

  private expireRequest(req: PendingRequest, message: string): void {
    if (this.disposed || this.activeEpoch !== req.epoch) return;
    if (this.requests.get(req.id) !== req) return;
    this.requests.delete(req.id);
    if (req.timer !== null) clearTimeout(req.timer);
    this.expired.add(req.id);
    if (this.expired.size > MAX_EXPIRED_IDS) {
      const oldest = this.expired.values().next().value;
      if (oldest !== undefined) this.expired.delete(oldest);
    }
    req.reject?.(new WireError("timeout", message, req.sent.op, true));
    // Freeing a slot may unblock pending reconciliation subscribes.
    this.flushOutbound(req.epoch, this.pump());
    this.markDirtyAndNotify();
  }

  private resetConnectionState(reason: string): void {
    this.clearRecordsRetryTimer();
    const pendingHost = this.hostRequests();
    for (const req of this.requests.values()) {
      if (req.timer !== null) clearTimeout(req.timer);
    }
    this.requests.clear();
    this.subs.clear();
    this.answers.clear();
    this.replaced.clear();
    this.gone.clear();
    this.expired.clear();
    this.extensions = [];
    this.recordsLive = false;
    this.recordsUnsubscribedOnEpoch = false;
    this.recordsHeldStated = null;
    this.nextId = 0;

    // Reject in-flight host requests with unknown outcome (ADR 0006 §4), never retrying them.
    for (const req of pendingHost) {
      req.reject?.(new WireError("unknown", reason, req.sent.op, true));
    }
  }

  // -------------------------------------------------------------------------
  // Internal helpers
  // -------------------------------------------------------------------------

  private flushOutbound(epoch: number, frames: string[]): void {
    if (frames.length > 0 && !this.disposed && this.activeEpoch === epoch && this.connectionOpen && !this.epochBroken) {
      this.tunnel.send(epoch, frames);
    }
  }

  private holdOf(session: string, stated: number): FollowHold | null {
    const answer = this.answers.get(session);
    if (!answer || answer.stated !== stated) return null;
    if (answer.stop.kind === "refused") return "refused";
    if (this.replaced.get(session) === answer.stop.instance_id) return null;
    return "ended";
  }

  private liveSub(session: string): string | null {
    for (const [sub, s] of this.subs) {
      if (s === session) return sub;
    }
    return null;
  }

  private attached(session: string): boolean {
    return this.liveSub(session) !== null || this.inFlight(session, "subscribe");
  }

  private inFlight(session: string, op: string): boolean {
    for (const req of this.requests.values()) {
      if (req.sent.kind === "known" && req.sent.op === op && req.session === session) return true;
    }
    return false;
  }

  private anyInFlight(op: string): boolean {
    for (const req of this.requests.values()) {
      if (req.sent.kind === "known" && req.sent.op === op) return true;
    }
    return false;
  }

  private activeSubscriptionCount(): number {
    let count = this.subs.size;
    for (const req of this.requests.values()) {
      if (req.sent.kind === "known" && req.sent.op === "subscribe") count++;
    }
    return count;
  }

  private hostRequests(): PendingRequest[] {
    const list: PendingRequest[] = [];
    for (const req of this.requests.values()) {
      if (req.resolve !== undefined) list.push(req);
    }
    list.sort((a, b) => compareRequestIds(a.id, b.id));
    return list;
  }

  private buildSnapshot(): WireClientSnapshot {
    const sessions = new Map<string, SessionFoldState>();
    for (const [id, entry] of this.sessions) {
      sessions.set(id, entry.state);
    }
    return {
      epoch: this.activeEpoch,
      status: this.status,
      extensions: this.extensions.slice(),
      sessions,
      records: this.records,
      recordsLive: this.recordsLive,
      outstanding: this.outstanding(),
    };
  }

  private markDirtyAndNotify(): void {
    this.dirty = true;
    this.flushNotifyIfDirty();
  }

  private flushNotifyIfDirty(): void {
    if (!this.dirty || this.disposed) return;
    this.dirty = false;
    this.snapshot = this.buildSnapshot();
    for (const listener of [...this.listeners]) {
      listener();
    }
  }
}
