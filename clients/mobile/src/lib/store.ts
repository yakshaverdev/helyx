// The store of the app: one connection to one server, the snapshot that the
// views draw, and the few things that the phone itself keeps: the paired
// server and its routes (in the secure store), the composer drafts, the
// pending sends, the replies of the helper ops, and a 5 second undo for
// triage and restore. The server owns thread state; the store keeps no copy
// of it beyond the last snapshot and short optimistic marks.
//
// This module imports React only. The native edges (the bridge, the secure
// store, timers) are injected, so the tests run it in Node.

import { createContext, useContext, useSyncExternalStore } from "react";
import { threadsOf, type Thread } from "./attention";
import type { Bridge } from "./bridge";
import { EMPTY_MODEL_MEMORY, parseModelMemory, togglePin, touchRecent, type ModelMemory } from "./models";
import { PINNED_KEY, pinnedKeyFor, type KeyValue } from "./ota";
import { parsePairLink } from "./pairing";
import type {
  AskAnswer,
  Checkpoint,
  DiffScope,
  GitFile,
  Inbox,
  OrganizeAction,
  PermissionMode,
  Route,
  SearchHit,
  Snapshot,
  StartRequest,
} from "./types";
import { EMPTY_SNAPSHOT } from "./types";

export const UNDO_MS = 5_000;
const SERVER_KEY = "helyx.server";
const MODELS_KEY = "helyx.models";
const APPEARANCE_KEY = "helyx.appearance";

export type ServerConfig =
  | { kind: "paired"; name: string; routes: Route[]; pairedAt: number }
  | { kind: "local"; name: string; routes: Route[]; token: string };

export type Appearance = "system" | "light" | "dark";

export type Phase = "booting" | "unpaired" | "connecting" | "ready";

export interface PendingSend {
  send: number;
  session: string;
  text: string;
  op: "prompt" | "steer" | "followUp";
}

export interface Toast {
  id: number;
  text: string;
  /** The toast has an Undo button. */
  undo: boolean;
}

export interface Changes {
  cwd: string;
  scope: DiffScope | "turn";
  diff: string;
  files: GitFile[];
  truncated: boolean;
}

export interface AppState {
  phase: Phase;
  server: ServerConfig | null;
  /** The reason of the last failed connect, for the gate. */
  connectError: string | null;
  snapshot: Snapshot;
  drafts: { [session: string]: string };
  pending: PendingSend[];
  /** Inbox marks sent and not yet confirmed, by session. */
  optimistic: { [session: string]: Partial<Inbox> };
  toast: Toast | null;
  /** The time of each turn that the phone saw, by the id of its prompt. */
  durations: { [promptId: string]: number };
  /** The start of the running turn of the followed session, in ms. */
  turnStartedAt: number | null;
  changes: Changes | null;
  changesError: string | null;
  checkpoints: { [session: string]: Checkpoint[] };
  asideAnswer: string | null;
  handoff: { prompt: string; sourceSession: string } | null;
  searchHits: SearchHit[] | null;
  lastCommit: string | null;
  modelMemory: ModelMemory;
  appearance: Appearance;
  /** The session whose composer waits for a voice transcript. */
  dictating: string | null;
  /** The effort that the phone last set for each session; the snapshot does not carry it. */
  efforts: { [session: string]: string | null };
}

export interface StoreDeps {
  bridge: Bridge;
  storage: KeyValue;
  now?: () => number;
  setTimer?: (fn: () => void, ms: number) => unknown;
  clearTimer?: (timer: unknown) => void;
}

interface UndoEntry {
  run: () => void;
  timer: unknown;
}

const INVERSE: { [K in OrganizeAction["type"]]?: OrganizeAction } = {
  pin: { type: "unpin" },
  unpin: { type: "pin" },
  snooze: { type: "unsnooze" },
  settle: { type: "reopen" },
  archive: { type: "reopen" },
};

/** The inbox fields that an action changes, for the optimistic mark. */
export function inboxPatch(action: OrganizeAction, nowSeconds: number): Partial<Inbox> {
  switch (action.type) {
    case "pin":
      return { pinned: true };
    case "unpin":
      return { pinned: false };
    case "snooze":
      return { snoozedUntil: action.until };
    case "unsnooze":
      return { snoozedUntil: null };
    case "settle":
      return { settledAt: nowSeconds, state: "settled" };
    case "reopen":
      return { settledAt: null, archivedAt: null, state: "active" };
    case "archive":
      return { archivedAt: nowSeconds, state: "archived" };
    case "markRead":
      return { unread: false };
  }
}

const reason = (error: unknown) => (error instanceof Error ? error.message : typeof error === "string" ? error : "The request failed.");

export class Store {
  private state: AppState;
  private listeners = new Set<() => void>();
  private deps: Required<StoreDeps>;
  private unsubscribe: (() => void) | null = null;
  private undoEntry: UndoEntry | null = null;
  private toastTimer: unknown = null;
  private toastId = 0;
  /** The optimistic mark of each organize send, cleared at its outcome. */
  private organizeSends = new Map<number, string>();
  private turnKey: string | null = null;
  /** Send the draft once the voice transcript lands in it. */
  private sendAfterTranscript = false;
  /** In-flight diff requests keyed by send ID so out-of-order and failed replies never mislabel changes. */
  private diffRequests = new Map<number, { seq: number; cwd: string; scope: DiffScope | "turn" }>();
  /** Diff replies that arrived before the bridge send promise resolved. */
  private earlyDiffReplies = new Map<number, { kind: "gitDiff" | "checkpointsDiff"; diff: string; files: GitFile[]; truncated: boolean }>();
  /** Terminal failures that arrived before a pending diff send promise resolved. */
  private earlyDiffFailures = new Map<number, string>();
  private pendingDiffCalls = 0;
  /** The session and request order of each checkpoint list request, by its send ID: a reply goes to the session that asked, and an older reply never overwrites a newer one. */
  private checkpointRequests = new Map<number, { session: string; seq: number }>();
  /** Checkpoint lists that arrived before the bridge send promise resolved. */
  private earlyCheckpointReplies = new Map<number, Checkpoint[]>();
  private appliedCheckpointSeq = new Map<string, number>();
  private pendingCheckpointCalls = 0;
  private checkpointSeq = 0;
  private checkpointEpoch = 0;
  private turnEndListeners = new Set<(session: string) => void>();
  private latestDiffSeq = 0;
  private diffEpoch = 0;

  constructor(deps: StoreDeps) {
    this.deps = {
      now: () => Date.now(),
      setTimer: (fn, ms) => setTimeout(fn, ms),
      clearTimer: (t) => clearTimeout(t as ReturnType<typeof setTimeout>),
      ...deps,
    };
    this.state = {
      phase: "booting",
      server: null,
      connectError: null,
      snapshot: EMPTY_SNAPSHOT,
      drafts: {},
      pending: [],
      optimistic: {},
      toast: null,
      durations: {},
      turnStartedAt: null,
      changes: null,
      changesError: null,
      checkpoints: {},
      asideAnswer: null,
      handoff: null,
      searchHits: null,
      lastCommit: null,
      modelMemory: EMPTY_MODEL_MEMORY,
      appearance: "system",
      dictating: null,
      efforts: {},
    };
  }

  get bridge(): Bridge {
    return this.deps.bridge;
  }

  // The external store contract of React.

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  getState = (): AppState => this.state;

  /** Calls `listener` with the session when a turn of the followed session ends; gives the function that stops it. */
  onTurnEnd = (listener: (session: string) => void) => {
    this.turnEndListeners.add(listener);
    return () => this.turnEndListeners.delete(listener);
  };

  private set(patch: Partial<AppState>) {
    this.state = { ...this.state, ...patch };
    this.listeners.forEach((l) => l());
  }

  // Lifecycle.

  /** Reads the saved server and preferences, and connects when a server is saved. */
  async boot(): Promise<void> {
    this.listen();
    const [server, models, appearance] = await Promise.all([
      this.deps.storage.get(SERVER_KEY),
      this.deps.storage.get(MODELS_KEY),
      this.deps.storage.get(APPEARANCE_KEY),
    ]);
    this.set({
      modelMemory: parseModelMemory(models),
      appearance: appearance === "light" || appearance === "dark" ? appearance : "system",
    });
    const saved = parseServer(server);
    if (!saved) {
      this.set({ phase: "unpaired" });
      return;
    }
    await this.reconnect(saved);
  }

  private listen() {
    if (this.unsubscribe) return;
    this.unsubscribe = this.deps.bridge.addSnapshotListener((s) => this.onSnapshot(s));
  }

  private resetDiffs() {
    this.diffEpoch++;
    this.latestDiffSeq++;
    this.diffRequests.clear();
    this.earlyDiffReplies.clear();
    this.earlyDiffFailures.clear();
  }

  /** A new connection counts its sends again: no request of the connection before is open. */
  private resetRequests() {
    this.resetDiffs();
    this.checkpointEpoch++;
    this.checkpointRequests.clear();
    this.earlyCheckpointReplies.clear();
    this.appliedCheckpointSeq.clear();
  }

  private async reconnect(server: ServerConfig) {
    this.resetRequests();
    this.set({ phase: "connecting", server, connectError: null, changes: null, changesError: null });
    const [first, ...fallbacks] = server.routes;
    try {
      if (server.kind === "paired") await this.deps.bridge.connectPaired(server.name, fallbacks);
      else await this.deps.bridge.connectLocal(first.host, first.port, server.token, fallbacks);
      this.set({ phase: "ready" });
    } catch (error) {
      this.set({ phase: "ready", connectError: reason(error) });
    }
  }

  /** Pairs with the server of a link (a raw link or a `helyx://pair?link=` URL), plus routes the person added. */
  async pair(text: string, extraRoutes: Route[] = []): Promise<boolean> {
    this.listen();
    const parsed = parsePairLink(text);
    if (!parsed.ok) {
      this.set({ connectError: parsed.reason });
      return false;
    }
    const routes = dedupeRoutes([{ host: parsed.value.host, port: parsed.value.port }, ...parsed.value.routes, ...extraRoutes]);
    this.set({ phase: "connecting", connectError: null });
    try {
      const previous = this.state.server;
      const name = await this.deps.bridge.connectPair(parsed.value.link, routes.slice(1));
      const server: ServerConfig = { kind: "paired", name, routes, pairedAt: Math.floor(this.deps.now() / 1000) };
      if (previous && (previous.kind !== server.kind || previous.name !== server.name)) {
        await this.deps.storage.set(pinnedKeyFor(`${previous.kind}:${previous.name}`), "").catch(() => {});
      }
      await this.deps.storage.set(PINNED_KEY, "").catch(() => {});
      await this.deps.storage.set(SERVER_KEY, JSON.stringify(server));
      this.resetRequests();
      this.set({ phase: "ready", server, changes: null, changesError: null });
      return true;
    } catch (error) {
      this.set({ phase: "unpaired", connectError: reason(error) });
      return false;
    }
  }

  /** The fallback of the gate: a local server address and its token. */
  async connectLocal(address: string, port: number, token: string, fallbacks: Route[] = []): Promise<boolean> {
    this.listen();
    this.set({ phase: "connecting", connectError: null });
    try {
      await this.deps.bridge.connectLocal(address.trim(), port, token.trim(), fallbacks);
      const server: ServerConfig = { kind: "local", name: address.trim(), routes: [{ host: address.trim(), port }, ...fallbacks], token: token.trim() };
      await this.deps.storage.set(SERVER_KEY, JSON.stringify(server));
      this.resetRequests();
      this.set({ phase: "ready", server, changes: null, changesError: null });
      return true;
    } catch (error) {
      this.set({ phase: "unpaired", connectError: reason(error) });
      return false;
    }
  }

  /** Forgets the server: awaits push unregister, drops pinned key, and shows the gate again. */
  async forget(): Promise<void> {
    const server = this.state.server;
    const deviceId = await this.deps.storage.get("helyx.push.device").catch(() => null);
    let unregisterFailed = false;
    if (deviceId) {
      const outcome = await this.awaitSend(() => this.deps.bridge.pushUnregister(deviceId), 3_000);
      if (!outcome.ok) unregisterFailed = true;
    }
    await this.deps.bridge.disconnect().catch(() => {});
    if (server?.kind === "paired") await this.deps.bridge.forgetPairing(server.name).catch(() => {});
    if (server) {
      await this.deps.storage.set(pinnedKeyFor(`${server.kind}:${server.name}`), "").catch(() => {});
    }
    await this.deps.storage.set(PINNED_KEY, "").catch(() => {});
    await this.deps.storage.set(SERVER_KEY, "");
    this.resetRequests();
    this.set({
      phase: "unpaired",
      server: null,
      connectError: unregisterFailed ? "Signed out locally, but could not unregister push notifications on the server." : null,
      snapshot: EMPTY_SNAPSHOT,
      pending: [],
      optimistic: {},
      changes: null,
      changesError: null,
    });
  }

  private awaitSend(request: () => Promise<number>, timeoutMs: number): Promise<{ ok: true } | { ok: false; reason: string }> {
    return new Promise((resolve) => {
      let send: number | undefined;
      let done = false;
      const early: Snapshot[] = [];
      const finish = (result: { ok: true } | { ok: false; reason: string }) => {
        if (done) return;
        done = true;
        stop();
        this.deps.clearTimer(timer);
        resolve(result);
      };
      const check = (snapshot: Snapshot) => {
        if (send === undefined) {
          early.push(snapshot);
          if (early.length > 16) early.shift();
          return;
        }
        const outcome = snapshot.outcomes.find((o) => o.send === send)?.outcome;
        if (outcome?.type === "ok") finish({ ok: true });
        else if (outcome?.type === "failed") finish({ ok: false, reason: outcome.reason });
      };
      const stop = this.subscribe(() => check(this.state.snapshot));
      const timer = this.deps.setTimer(() => finish({ ok: false, reason: "Request timed out." }), timeoutMs);
      request().then(
        (id) => {
          send = id;
          early.forEach(check);
          early.length = 0;
        },
        (e) => finish({ ok: false, reason: reason(e) }),
      );
    });
  }

  /** The app came to the foreground: a socket that a suspend killed connects again. */
  appStateChanged(appState: string): void {
    if (appState !== "active" || !this.state.server) return;
    this.deps.bridge.becameActive().catch(() => {});
  }

  async registerPush(device: string, token: string, platform: string): Promise<void> {
    await this.deps.bridge.pushRegister(device, token, platform);
  }

  // Subscribe before sending because a native snapshot may beat the send id.
  async mobileRequest(platform: string, health?: { version: string; status: string }): Promise<unknown> {
    const server = this.state.server;
    if (!server) throw new Error("Pair with a server first.");
    const bridge = this.deps.bridge;
    return new Promise((resolve, reject) => {
      let send: number | undefined;
      const early: Snapshot[] = [];
      const finish = (err?: string, value?: unknown) => {
        stop();
        this.deps.clearTimer(timer);
        if (err) reject(new Error(err));
        else resolve(value);
      };
      const check = (snapshot: Snapshot) => {
        if (server !== this.state.server) return finish("The server changed.");
        if (send === undefined) {
          early.push(snapshot);
          if (early.length > 16) early.shift();
          return;
        }
        const outcome = snapshot.outcomes.find((o) => o.send === send)?.outcome;
        if (outcome?.type === "failed") return finish(outcome.reason);
        if (health && outcome?.type === "ok") return finish();
        for (const reply of snapshot.replies) {
          if (reply.type === "mobileManifest" && reply.send === send) {
            try { finish(undefined, JSON.parse(reply.json)); }
            catch { finish("Invalid mobile manifest."); }
          }
        }
      };
      const stop = this.subscribe(() => check(this.state.snapshot));
      const timer = this.deps.setTimer(() => finish("Mobile request timed out."), 12000);
      const request = health ? bridge.mobileHealth(health.version, health.status) : bridge.mobileManifest(platform);
      request.then((id) => {
        send = id;
        early.forEach(check);
        early.length = 0;
      }, (e) => finish(reason(e)));
    });
  }

  // Snapshots.

  private onSnapshot(snapshot: Snapshot) {
    const patch: Partial<AppState> = { snapshot };
    let pending = this.state.pending;
    let drafts = this.state.drafts;
    let optimistic = this.state.optimistic;
    for (const { send, outcome } of snapshot.outcomes) {
      const session = this.organizeSends.get(send);
      if (session !== undefined && outcome.type !== "pending") {
        this.organizeSends.delete(send);
        const { [session]: _, ...rest } = optimistic;
        optimistic = rest;
        if (outcome.type === "failed") this.showToast(outcome.reason, false);
      }
      const sent = pending.find((p) => p.send === send);
      if (!sent) {
        if (outcome.type === "failed" && session === undefined) this.showToast(outcome.reason, false);
        continue;
      }
      if (outcome.type === "pending") continue;
      pending = pending.filter((p) => p.send !== send);
      if (outcome.type === "failed") {
        drafts = { ...drafts, [sent.session]: joinDraft(sent.text, drafts[sent.session]) };
        this.showToast(`Not sent: ${outcome.reason}`, false);
      }
    }
    patch.pending = pending;
    patch.drafts = drafts;
    patch.optimistic = optimistic;
    this.applyReplies(snapshot, patch);
    for (const { send, outcome } of snapshot.outcomes) {
      if (outcome.type === "pending") continue;
      this.checkpointRequests.delete(send);
      const req = this.diffRequests.get(send);
      if (req) {
        this.diffRequests.delete(send);
        if (outcome.type === "failed" && req.seq === this.latestDiffSeq) {
          patch.changesError = outcome.reason;
        }
      } else if (outcome.type === "failed" && this.pendingDiffCalls > 0) {
        this.earlyDiffFailures.set(send, outcome.reason);
        if (this.earlyDiffFailures.size > 32) {
          const first = this.earlyDiffFailures.keys().next().value;
          if (first !== undefined) this.earlyDiffFailures.delete(first);
        }
      }
    }
    const ended = this.trackTurn(snapshot, patch);
    this.set(patch);
    if (ended) this.turnEndListeners.forEach((l) => l(ended));
  }

  private applyReplies(snapshot: Snapshot, patch: Partial<AppState>) {
    for (const reply of snapshot.replies) {
      switch (reply.type) {
        case "gitDiff": {
          const req = this.diffRequests.get(reply.send);
          if (req) {
            this.diffRequests.delete(reply.send);
            if (req.seq === this.latestDiffSeq) {
              patch.changesError = null;
              patch.changes = {
                cwd: req.cwd,
                scope: req.scope,
                diff: reply.diff,
                files: reply.files,
                truncated: reply.truncated,
              };
            }
          } else if (this.pendingDiffCalls > 0) {
            this.earlyDiffReplies.set(reply.send, { kind: "gitDiff", diff: reply.diff, files: reply.files, truncated: reply.truncated });
            if (this.earlyDiffReplies.size > 16) {
              const first = this.earlyDiffReplies.keys().next().value;
              if (first !== undefined) this.earlyDiffReplies.delete(first);
            }
          }
          break;
        }
        case "gitCommit":
          patch.lastCommit = reply.sha;
          this.showToast(`Committed ${reply.sha.slice(0, 7)}`, false);
          break;
        case "gitPush":
          patch.lastCommit = null;
          this.showToast("Pushed", false);
          break;
        case "aside":
          patch.asideAnswer = reply.text;
          break;
        case "handoff":
          patch.handoff = { prompt: reply.prompt, sourceSession: reply.sourceSession };
          break;
        case "sessionsSearch":
          patch.searchHits = reply.hits;
          break;
        case "transcript": {
          const target = this.state.dictating;
          if (target) {
            const drafts = patch.drafts ?? this.state.drafts;
            patch.drafts = { ...drafts, [target]: joinDraft(drafts[target] ?? "", reply.text, " ") };
            if (this.sendAfterTranscript) {
              const text = patch.drafts[target];
              queueMicrotask(() => void this.send(target, text, false));
            }
          }
          this.sendAfterTranscript = false;
          patch.dictating = null;
          break;
        }
        case "checkpointsList": {
          const req = this.checkpointRequests.get(reply.send);
          if (req !== undefined) {
            this.checkpointRequests.delete(reply.send);
            if (req.seq >= (this.appliedCheckpointSeq.get(req.session) ?? 0)) {
              this.appliedCheckpointSeq.set(req.session, req.seq);
              patch.checkpoints = { ...(patch.checkpoints ?? this.state.checkpoints), [req.session]: reply.checkpoints };
            }
          } else if (this.pendingCheckpointCalls > 0) {
            this.earlyCheckpointReplies.set(reply.send, reply.checkpoints);
            if (this.earlyCheckpointReplies.size > 16) {
              const first = this.earlyCheckpointReplies.keys().next().value;
              if (first !== undefined) this.earlyCheckpointReplies.delete(first);
            }
          }
          break;
        }
        case "checkpointsDiff": {
          const req = this.diffRequests.get(reply.send);
          if (req) {
            this.diffRequests.delete(reply.send);
            if (req.seq === this.latestDiffSeq) {
              patch.changesError = null;
              patch.changes = {
                cwd: req.cwd,
                scope: "turn",
                diff: reply.diff,
                files: [],
                truncated: reply.truncated,
              };
            }
          } else if (this.pendingDiffCalls > 0) {
            this.earlyDiffReplies.set(reply.send, { kind: "checkpointsDiff", diff: reply.diff, files: [], truncated: reply.truncated });
            if (this.earlyDiffReplies.size > 16) {
              const first = this.earlyDiffReplies.keys().next().value;
              if (first !== undefined) this.earlyDiffReplies.delete(first);
            }
          }
          break;
        }
        case "checkpointsRestore":
          break;
      }
    }
  }

  /** Times the turn of the followed session, from the snapshot that starts it to the one that ends it. Gives the session of a turn that ended now. */
  private trackTurn(snapshot: Snapshot, patch: Partial<AppState>): string | null {
    const session = snapshot.session;
    const running = !!session?.running;
    if (running && this.state.turnStartedAt === null) {
      const rows = session!.rows;
      for (let i = rows.length - 1; i >= 0; i--) {
        const row = rows[i];
        if (row.type === "message" && row.message.role === "user") {
          this.turnKey = row.message.id;
          break;
        }
      }
      patch.turnStartedAt = this.deps.now();
    } else if (!running && this.state.turnStartedAt !== null) {
      if (this.turnKey) patch.durations = { ...this.state.durations, [this.turnKey]: this.deps.now() - this.state.turnStartedAt };
      patch.turnStartedAt = null;
      this.turnKey = null;
      return snapshot.followed;
    }
    return null;
  }

  // Threads.

  /** The threads of the snapshot with the optimistic marks applied. */
  threads(): Thread[] {
    const { optimistic } = this.state;
    return threadsOf(this.state.snapshot).map((t) => (optimistic[t.id] ? { ...t, inbox: { ...t.inbox, ...optimistic[t.id] } } : t));
  }

  async openThread(id: string): Promise<void> {
    if (this.state.snapshot.followed !== id) {
      this.resetDiffs();
      this.set({ turnStartedAt: null, changes: null, changesError: null, asideAnswer: null });
      this.turnKey = null;
    }
    await this.deps.bridge.follow(id).catch((e) => this.showToast(reason(e), false));
    const thread = this.threads().find((t) => t.id === id);
    if (thread?.inbox.unread) this.deps.bridge.organizeSession(id, { type: "markRead", seq: null }).catch(() => {});
  }

  async startThread(request: StartRequest): Promise<number | null> {
    try {
      const send = await this.deps.bridge.startSessionWith(request.cwd, request.model, request.worktree ?? null, request.permission ?? "supervised", request.effort);
      if (request.model) this.rememberModel(request.model);
      return send;
    } catch (error) {
      this.showToast(reason(error), false);
      return null;
    }
  }

  /** Sends the first prompt of a new thread, once the server follows it. */
  async afterStart(session: string, request: StartRequest): Promise<void> {
    if (request.prompt.trim()) await this.send(session, request.prompt, false);
  }

  /** Resolves with the session that the server follows next, after a start; null after `timeoutMs`. */
  waitForFollow(previous: string | null, timeoutMs = 10_000): Promise<string | null> {
    return new Promise((resolve) => {
      let done = false;
      const finish = (id: string | null) => {
        if (done) return;
        done = true;
        stop();
        this.deps.clearTimer(timer);
        resolve(id);
      };
      const stop = this.subscribe(() => {
        const followed = this.state.snapshot.followed;
        if (followed && followed !== previous) finish(followed);
      });
      const timer = this.deps.setTimer(() => finish(null), timeoutMs);
    });
  }

  // The composer.

  setDraft(session: string, text: string): void {
    this.set({ drafts: { ...this.state.drafts, [session]: text } });
  }

  /**
   * Sends the text of the composer: a prompt, a steer while a turn runs, or
   * a follow-up when `queue` is set. The draft clears at once and comes back
   * when the send fails.
   */
  async send(session: string, text: string, queue: boolean): Promise<number | null> {
    const body = text.trim();
    if (!body) return null;
    const running = this.state.snapshot.followed === session && !!this.state.snapshot.session?.running;
    const op: PendingSend["op"] = running ? (queue ? "followUp" : "steer") : "prompt";
    this.set({ drafts: { ...this.state.drafts, [session]: "" } });
    try {
      const send = await this.deps.bridge[op](session, body);
      this.set({ pending: [...this.state.pending, { send, session, text: body, op }] });
      return send;
    } catch (error) {
      this.set({ drafts: { ...this.state.drafts, [session]: joinDraft(body, this.state.drafts[session]) } });
      this.showToast(`Not sent: ${reason(error)}`, false);
      return null;
    }
  }

  async abort(session: string): Promise<void> {
    await this.deps.bridge.abort(session).catch((e) => this.showToast(reason(e), false));
  }

  async answer(session: string, askId: string, answer: AskAnswer): Promise<boolean> {
    try {
      await this.deps.bridge.answer(session, askId, answer);
      return true;
    } catch (error) {
      this.showToast(reason(error), false);
      return false;
    }
  }

  async setModel(session: string, model: string, effort: string | null): Promise<void> {
    this.rememberModel(model);
    this.set({ efforts: { ...this.state.efforts, [session]: effort } });
    await this.deps.bridge.setModelWithEffort(session, model, effort).catch((e) => this.showToast(reason(e), false));
  }

  async setPermission(session: string, mode: PermissionMode): Promise<void> {
    await this.deps.bridge.setMode(session, mode, null).catch((e) => this.showToast(reason(e), false));
  }

  async compact(session: string): Promise<void> {
    await this.deps.bridge.compact(session, "").catch((e) => this.showToast(reason(e), false));
  }

  async aside(session: string, question: string): Promise<void> {
    this.set({ asideAnswer: null });
    await this.deps.bridge.aside(session, question, null).catch((e) => this.showToast(reason(e), false));
  }

  async handoff(session: string, goal: string | null): Promise<void> {
    await this.deps.bridge.handoff(session, goal, null).catch((e) => this.showToast(reason(e), false));
  }

  /** Opens the New thread sheet with a prompt, as a handoff does. */
  draftNewThread(prompt: string): void {
    this.set({ handoff: { prompt, sourceSession: "" } });
  }

  clearHandoff(): void {
    this.set({ handoff: null });
  }

  async search(query: string): Promise<void> {
    if (!query.trim()) {
      this.set({ searchHits: null });
      return;
    }
    await this.deps.bridge.searchSessions(query, null, 20).catch(() => {});
  }

  /** Sends recorded audio for a transcript; the text lands in the draft of `session`. */
  async transcribe(session: string, audioBase64: string, mime: string, thenSend = false): Promise<void> {
    this.sendAfterTranscript = thenSend;
    this.set({ dictating: session });
    try {
      await this.deps.bridge.voiceTranscribe(audioBase64, { mime, language: null, draft: this.state.drafts[session] ?? null, cleanupModel: null });
    } catch (error) {
      this.set({ dictating: null });
      this.showToast(reason(error), false);
    }
  }

  // Triage, with undo.

  /** Pins, snoozes, settles, or archives a thread; shows the Undo toast for 5 seconds. */
  async organize(session: string, action: OrganizeAction, label: string): Promise<void> {
    const nowSeconds = Math.floor(this.deps.now() / 1000);
    this.set({ optimistic: { ...this.state.optimistic, [session]: { ...this.state.optimistic[session], ...inboxPatch(action, nowSeconds) } } });
    try {
      const send = await this.deps.bridge.organizeSession(session, action);
      this.organizeSends.set(send, session);
    } catch (error) {
      const { [session]: _, ...rest } = this.state.optimistic;
      this.set({ optimistic: rest });
      this.showToast(reason(error), false);
      return;
    }
    const inverse = INVERSE[action.type];
    if (inverse) this.offerUndo(label, () => void this.organizeQuietly(session, inverse));
  }

  private async organizeQuietly(session: string, action: OrganizeAction) {
    const nowSeconds = Math.floor(this.deps.now() / 1000);
    this.set({ optimistic: { ...this.state.optimistic, [session]: { ...this.state.optimistic[session], ...inboxPatch(action, nowSeconds) } } });
    const send = await this.deps.bridge.organizeSession(session, action).catch(() => null);
    if (send !== null) this.organizeSends.set(send, session);
  }

  /** Restores the files of a session to a checkpoint; Undo restores the newest checkpoint again. */
  async restore(session: string, turnId: string): Promise<void> {
    const newest = [...(this.state.checkpoints[session] ?? [])].sort((a, b) => b.createdAt - a.createdAt)[0];
    try {
      await this.deps.bridge.checkpointsRestore(session, turnId);
    } catch (error) {
      this.showToast(reason(error), false);
      return;
    }
    if (newest && newest.turnId !== turnId) {
      this.offerUndo("Files restored", () => void this.deps.bridge.checkpointsRestore(session, newest.turnId).catch(() => {}));
    } else {
      this.showToast("Files restored", false);
    }
  }

  private offerUndo(label: string, run: () => void) {
    if (this.undoEntry) this.deps.clearTimer(this.undoEntry.timer);
    const timer = this.deps.setTimer(() => {
      this.undoEntry = null;
      if (this.state.toast?.undo) this.set({ toast: null });
    }, UNDO_MS);
    this.undoEntry = { run, timer };
    this.showToast(label, true);
  }

  /** Runs the undo of the toast, while it shows. */
  undo(): boolean {
    const entry = this.undoEntry;
    if (!entry) return false;
    this.deps.clearTimer(entry.timer);
    this.undoEntry = null;
    this.set({ toast: null });
    entry.run();
    return true;
  }

  private showToast(text: string, undo: boolean) {
    if (this.toastTimer !== null) this.deps.clearTimer(this.toastTimer);
    this.toastTimer = null;
    const toast = { id: ++this.toastId, text, undo };
    if (!undo) {
      this.toastTimer = this.deps.setTimer(() => {
        this.toastTimer = null;
        if (this.state.toast?.id === toast.id) this.set({ toast: null });
      }, UNDO_MS);
    }
    this.state = { ...this.state, toast };
    this.listeners.forEach((l) => l());
  }

  dismissToast(): void {
    this.set({ toast: null });
  }

  // Helper ops of a product.

  private async trackDiffRequest(cwd: string, scope: DiffScope | "turn", request: () => Promise<number>): Promise<void> {
    const epoch = this.diffEpoch;
    const seq = ++this.latestDiffSeq;
    this.pendingDiffCalls++;
    this.set({ changes: null, changesError: null });
    try {
      const send = await request();
      if (epoch !== this.diffEpoch) return;
      const early = this.earlyDiffReplies.get(send);
      if (early) {
        this.earlyDiffReplies.delete(send);
        if (seq === this.latestDiffSeq) {
          this.set({
            changesError: null,
            changes: {
              cwd,
              scope: early.kind === "checkpointsDiff" ? "turn" : scope,
              diff: early.diff,
              files: early.files,
              truncated: early.truncated,
            },
          });
        }
        return;
      }
      const earlyError = this.earlyDiffFailures.get(send);
      if (earlyError !== undefined) {
        this.earlyDiffFailures.delete(send);
        if (seq === this.latestDiffSeq) this.set({ changesError: earlyError });
        return;
      }
      this.diffRequests.set(send, { seq, cwd, scope });
      if (this.diffRequests.size > 32) {
        const first = this.diffRequests.keys().next().value;
        if (first !== undefined) this.diffRequests.delete(first);
      }
    } catch (e) {
      const msg = reason(e);
      if (epoch === this.diffEpoch && seq === this.latestDiffSeq) {
        this.set({ changesError: msg });
      }
      this.showToast(msg, false);
    } finally {
      this.pendingDiffCalls--;
      if (this.pendingDiffCalls === 0) {
        this.earlyDiffReplies.clear();
        this.earlyDiffFailures.clear();
      }
    }
  }

  /** Asks for the checkpoints of a session. The reply goes to `checkpoints` under this session, also when a second session is followed by then. */
  async requestCheckpoints(session: string): Promise<void> {
    const epoch = this.checkpointEpoch;
    const seq = ++this.checkpointSeq;
    this.pendingCheckpointCalls++;
    try {
      const send = await this.deps.bridge.checkpointsList(session);
      if (epoch !== this.checkpointEpoch) return;
      const early = this.earlyCheckpointReplies.get(send);
      if (early) {
        this.earlyCheckpointReplies.delete(send);
        if (seq >= (this.appliedCheckpointSeq.get(session) ?? 0)) {
          this.appliedCheckpointSeq.set(session, seq);
          this.set({ checkpoints: { ...this.state.checkpoints, [session]: early } });
        }
        return;
      }
      this.checkpointRequests.set(send, { session, seq });
      if (this.checkpointRequests.size > 32) {
        const first = this.checkpointRequests.keys().next().value;
        if (first !== undefined) this.checkpointRequests.delete(first);
      }
    } catch {
      // The footers keep the checkpoints that they have.
    } finally {
      this.pendingCheckpointCalls--;
      if (this.pendingCheckpointCalls === 0) this.earlyCheckpointReplies.clear();
    }
  }

  async requestChanges(cwd: string, scope: DiffScope): Promise<void> {
    await this.trackDiffRequest(cwd, scope, () => this.deps.bridge.gitDiff(cwd, scope, null));
  }

  async requestTurnChanges(session: string, from: string, to: string | null, cwd = ""): Promise<void> {
    await this.trackDiffRequest(cwd, "turn", () => this.deps.bridge.checkpointsDiff(session, from, to));
  }

  async commit(cwd: string, message: string, paths: string[]): Promise<boolean> {
    if (!paths.length) {
      this.showToast("Select at least one file to commit.", false);
      return false;
    }
    const outcome = await this.awaitSend(() => this.deps.bridge.gitCommit(cwd, message, paths), 65_000);
    if (!outcome.ok) {
      this.showToast(outcome.reason, false);
      return false;
    }
    return true;
  }

  async pushCommits(cwd: string): Promise<void> {
    await this.deps.bridge.gitPush(cwd).catch((e) => this.showToast(reason(e), false));
  }

  listWorktrees(cwd: string): void {
    this.deps.bridge.listWorktrees(cwd).catch(() => {});
  }

  // Preferences.

  rememberModel(ref: string): void {
    this.saveModels(touchRecent(this.state.modelMemory, ref));
  }

  togglePinnedModel(ref: string): void {
    this.saveModels(togglePin(this.state.modelMemory, ref));
  }

  private saveModels(memory: ModelMemory) {
    this.set({ modelMemory: memory });
    this.deps.storage.set(MODELS_KEY, JSON.stringify(memory)).catch(() => {});
  }

  setAppearance(appearance: Appearance): void {
    this.set({ appearance });
    this.deps.storage.set(APPEARANCE_KEY, appearance).catch(() => {});
  }
}

function joinDraft(a: string, b: string | undefined, separator = "\n"): string {
  if (!b) return a;
  if (!a) return b;
  return `${a}${separator}${b}`;
}

export function dedupeRoutes(routes: Route[]): Route[] {
  const seen = new Set<string>();
  return routes.filter((r) => {
    const key = `${r.host}:${r.port}`;
    if (!r.host || seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

function parseServer(text: string | null): ServerConfig | null {
  if (!text) return null;
  try {
    const value = JSON.parse(text) as ServerConfig;
    if ((value.kind !== "paired" && value.kind !== "local") || !Array.isArray(value.routes) || value.routes.length === 0) return null;
    return value;
  } catch {
    return null;
  }
}

// React.

const StoreContext = createContext<Store | null>(null);

export const StoreProvider = StoreContext.Provider;

export function useStore(): Store {
  const store = useContext(StoreContext);
  if (!store) throw new Error("useStore needs a StoreProvider");
  return store;
}

/** The state of the store; the view draws again on each change. */
export function useAppState(): AppState {
  const store = useStore();
  return useSyncExternalStore(store.subscribe, store.getState);
}
