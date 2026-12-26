// The state of Helyx Code on the phone: the changes of the open thread, the
// checkpoints of each thread, and the last commit that waits for a push.
// The neutral store keeps this state under the id of the product and tells
// this controller of each snapshot and each reset. The controller matches
// each reply to the request that asked for it by the number of its send, so
// a late, an early, or a failed reply never shows under the wrong scope.

import { reason, type AppState, type ResetScope, type Store } from "../../../../clients/mobile/src/lib/store";
import type { PermissionMode, Snapshot } from "../../../../clients/mobile/src/lib/types";

export const CODING_AGENT = "coding_agent";

export const CODING_OP_TIMEOUT_MARGIN_MS = 15_000;

/**
 * Wait timeouts for coding wire ops (`CodingAgent.WireOps` deadlines + 15 s margin).
 */
export const CODING_OP_TIMEOUT_MS = {
  "worktrees.list": 30_000 + CODING_OP_TIMEOUT_MARGIN_MS,
  "worktrees.remove": 95_000 + CODING_OP_TIMEOUT_MARGIN_MS,
  "git.diff": 65_000 + CODING_OP_TIMEOUT_MARGIN_MS,
  "git.commit": 95_000 + CODING_OP_TIMEOUT_MARGIN_MS,
  "git.push": 80_000 + CODING_OP_TIMEOUT_MARGIN_MS,
  "checkpoints.list": 70_000 + CODING_OP_TIMEOUT_MARGIN_MS,
  "checkpoints.diff": 160_000 + CODING_OP_TIMEOUT_MARGIN_MS,
  "checkpoints.restore": 220_000 + CODING_OP_TIMEOUT_MARGIN_MS,
} as const;

export type DiffScope = "uncommitted" | "branch";

export interface Worktree {
  path: string;
  branch: string | null;
  head: string | null;
  dirty: number;
  ahead: number | null;
  behind: number | null;
}

export interface GitFile {
  path: string;
  status: "added" | "modified" | "deleted" | "untracked" | string;
  added: number | null;
  removed: number | null;
}

export interface Checkpoint {
  turnId: string;
  refName: string;
  sha: string;
  createdAt: number;
}

export interface Changes {
  cwd: string;
  scope: DiffScope | "turn";
  diff: string;
  files: GitFile[];
  truncated: boolean;
}

export interface CodingState {
  changes: Changes | null;
  changesError: string | null;
  checkpoints: { [session: string]: Checkpoint[] };
  worktrees: Worktree[];
  lastCommit: string | null;
}

const EMPTY: CodingState = { changes: null, changesError: null, checkpoints: {}, worktrees: [], lastCommit: null };

/** The state of Helyx Code in the state of the store. */
export function codingState(state: AppState): CodingState {
  return (state.products[CODING_AGENT] as CodingState | undefined) ?? EMPTY;
}

type DiffReply = { kind: "gitDiff" | "checkpointsDiff"; diff: string; files: GitFile[]; truncated: boolean };

/** Adds `value` under `key` and drops the oldest entry of a map that is over `max`. */
function keep<V>(map: Map<number, V>, key: number, value: V, max: number): void {
  map.set(key, value);
  if (map.size > max) {
    const first = map.keys().next().value;
    if (first !== undefined) map.delete(first);
  }
}

export class CodingStore {
  /** In-flight diff requests keyed by send ID so out-of-order and failed replies never mislabel changes. */
  private diffRequests = new Map<number, { seq: number; cwd: string; scope: DiffScope | "turn" }>();
  /** Diff replies that arrived before the bridge send promise resolved. */
  private earlyDiffReplies = new Map<number, DiffReply>();
  /** Terminal failures that arrived before a pending diff send promise resolved. */
  private earlyDiffFailures = new Map<number, string>();
  private pendingDiffCalls = 0;
  private latestDiffSeq = 0;
  private diffEpoch = 0;
  /** The session and request order of each checkpoint list request, by its send ID: a reply goes to the session that asked, and an older reply never overwrites a newer one. */
  private checkpointRequests = new Map<number, { session: string; seq: number }>();
  /** Checkpoint lists that arrived before the bridge send promise resolved. */
  private earlyCheckpointReplies = new Map<number, Checkpoint[]>();
  private appliedCheckpointSeq = new Map<string, number>();
  private pendingCheckpointCalls = 0;
  private checkpointSeq = 0;
  private checkpointEpoch = 0;

  constructor(private store: Store) {
    store.onReplies((snapshot) => this.onSnapshot(snapshot));
    store.onReset((scope) => this.reset(scope));
  }

  private get state(): CodingState {
    return codingState(this.store.getState());
  }

  private set(patch: Partial<CodingState>) {
    this.store.setProductState(CODING_AGENT, { ...this.state, ...patch });
  }

  private get bridge() {
    return this.store.bridge;
  }

  // Resets.

  private resetDiffs() {
    this.diffEpoch++;
    this.latestDiffSeq++;
    this.diffRequests.clear();
    this.earlyDiffReplies.clear();
    this.earlyDiffFailures.clear();
  }

  /** A different thread drops the changes; a new connection also drops every open request and server-scoped coding state. */
  private reset(scope: ResetScope) {
    this.resetDiffs();
    if (scope === "connection") {
      this.checkpointEpoch++;
      this.checkpointRequests.clear();
      this.earlyCheckpointReplies.clear();
      this.appliedCheckpointSeq.clear();
      const hasCheckpoints = Object.keys(this.state.checkpoints).length > 0;
      const hasWorktrees = this.state.worktrees.length > 0;
      if (this.state.changes !== null || this.state.changesError !== null || this.state.lastCommit !== null || hasCheckpoints || hasWorktrees) {
        this.set({ changes: null, changesError: null, lastCommit: null, checkpoints: {}, worktrees: [] });
      }
      return;
    }
    if (this.state.changes !== null || this.state.changesError !== null) this.set({ changes: null, changesError: null });
  }

  // Replies.

  private onSnapshot(snapshot: Snapshot) {
    const patch: Partial<CodingState> = {};
    for (const reply of snapshot.replies) {
      if (reply.type !== "custom") continue;
      let data: Record<string, unknown>;
      try {
        const parsed = JSON.parse(reply.json);
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) continue;
        data = parsed as Record<string, unknown>;
      } catch {
        continue;
      }
      switch (reply.op) {
        case "git.diff": {
          const diff = typeof data.diff === "string" ? data.diff : "";
          const truncated = Boolean(data.truncated);
          const files = parseGitFiles(data.files);
          this.applyDiff(reply.send, { kind: "gitDiff", diff, files, truncated }, patch);
          break;
        }
        case "checkpoints.diff": {
          const diff = typeof data.diff === "string" ? data.diff : "";
          const truncated = Boolean(data.truncated);
          this.applyDiff(reply.send, { kind: "checkpointsDiff", diff, files: [], truncated }, patch);
          break;
        }
        case "git.commit":
          if (typeof data.sha === "string") {
            patch.lastCommit = data.sha;
            this.store.showToast(`Committed ${data.sha.slice(0, 7)}`);
          }
          break;
        case "git.push":
          patch.lastCommit = null;
          this.store.showToast("Pushed");
          break;
        case "worktrees.list": {
          const items = parseWorktrees(data.worktrees);
          if (items.length > 0) {
            const byPath = new Map((patch.worktrees ?? this.state.worktrees).map((w) => [w.path, w]));
            for (const wt of items) byPath.set(wt.path, wt);
            patch.worktrees = [...byPath.values()];
          }
          break;
        }
        case "checkpoints.list": {
          const checkpoints = parseCheckpoints(data.checkpoints);
          const req = this.checkpointRequests.get(reply.send);
          if (req !== undefined) {
            this.checkpointRequests.delete(reply.send);
            if (req.seq >= (this.appliedCheckpointSeq.get(req.session) ?? 0)) {
              this.appliedCheckpointSeq.set(req.session, req.seq);
              patch.checkpoints = { ...(patch.checkpoints ?? this.state.checkpoints), [req.session]: checkpoints };
            }
          } else if (this.pendingCheckpointCalls > 0) {
            keep(this.earlyCheckpointReplies, reply.send, checkpoints, 16);
          }
          break;
        }
      }
    }
    for (const { send, outcome } of snapshot.outcomes) {
      if (outcome.type === "pending") continue;
      this.checkpointRequests.delete(send);
      const req = this.diffRequests.get(send);
      if (req) {
        this.diffRequests.delete(send);
        if (outcome.type === "failed" && req.seq === this.latestDiffSeq) patch.changesError = outcome.reason;
      } else if (outcome.type === "failed" && this.pendingDiffCalls > 0) {
        keep(this.earlyDiffFailures, send, outcome.reason, 32);
      }
    }
    if (Object.keys(patch).length) this.set(patch);
  }

  private applyDiff(send: number, reply: DiffReply, patch: Partial<CodingState>) {
    const req = this.diffRequests.get(send);
    if (req) {
      this.diffRequests.delete(send);
      if (req.seq === this.latestDiffSeq) {
        patch.changesError = null;
        patch.changes = changesOf(req.cwd, req.scope, reply);
      }
    } else if (this.pendingDiffCalls > 0) {
      keep(this.earlyDiffReplies, send, reply, 16);
    }
  }

  // Requests.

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
        if (seq === this.latestDiffSeq) this.set({ changesError: null, changes: changesOf(cwd, scope, early) });
        return;
      }
      const earlyError = this.earlyDiffFailures.get(send);
      if (earlyError !== undefined) {
        this.earlyDiffFailures.delete(send);
        if (seq === this.latestDiffSeq) this.set({ changesError: earlyError });
        return;
      }
      keep(this.diffRequests, send, { seq, cwd, scope }, 32);
    } catch (e) {
      const msg = reason(e);
      if (epoch === this.diffEpoch && seq === this.latestDiffSeq) this.set({ changesError: msg });
      this.store.showToast(msg);
    } finally {
      this.pendingDiffCalls--;
      if (this.pendingDiffCalls === 0) {
        this.earlyDiffReplies.clear();
        this.earlyDiffFailures.clear();
      }
    }
  }

  async requestChanges(cwd: string, scope: DiffScope): Promise<void> {
    await this.trackDiffRequest(cwd, scope, () => this.bridge.invokeOp("git.diff", JSON.stringify({ cwd, scope })));
  }

  async requestTurnChanges(session: string, from: string, to: string | null, cwd = ""): Promise<void> {
    const params: Record<string, string> = { session, from };
    if (to) params.to = to;
    await this.trackDiffRequest(cwd, "turn", () => this.bridge.invokeOp("checkpoints.diff", JSON.stringify(params)));
  }

  /** Asks for the checkpoints of a session. The reply goes to `checkpoints` under this session, also when a second session is followed by then. */
  async requestCheckpoints(session: string): Promise<void> {
    const epoch = this.checkpointEpoch;
    const seq = ++this.checkpointSeq;
    this.pendingCheckpointCalls++;
    try {
      const send = await this.bridge.invokeOp("checkpoints.list", JSON.stringify({ session }));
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
      keep(this.checkpointRequests, send, { session, seq }, 32);
    } catch {
      // The footers keep the checkpoints that they have.
    } finally {
      this.pendingCheckpointCalls--;
      if (this.pendingCheckpointCalls === 0) this.earlyCheckpointReplies.clear();
    }
  }

  /** Restores the files of a session to a checkpoint; Undo restores the newest checkpoint again. */
  async restore(session: string, turnId: string): Promise<void> {
    const newest = [...(this.state.checkpoints[session] ?? [])].sort((a, b) => b.createdAt - a.createdAt)[0];
    try {
      await this.bridge.invokeOp("checkpoints.restore", JSON.stringify({ session, turn_id: turnId }));
    } catch (error) {
      this.store.showToast(reason(error));
      return;
    }
    if (newest && newest.turnId !== turnId) {
      this.store.offerUndo(
        "Files restored",
        () => void this.bridge.invokeOp("checkpoints.restore", JSON.stringify({ session, turn_id: newest.turnId })).catch(() => {}),
      );
    } else {
      this.store.showToast("Files restored");
    }
  }

  async commit(cwd: string, message: string, paths: string[]): Promise<boolean> {
    if (!paths.length) {
      this.store.showToast("Select at least one file to commit.");
      return false;
    }
    const outcome = await this.store.awaitSend(
      () => this.bridge.invokeOp("git.commit", JSON.stringify({ cwd, message, paths })),
      CODING_OP_TIMEOUT_MS["git.commit"],
    );
    if (!outcome.ok) {
      this.store.showToast(outcome.reason);
      return false;
    }
    return true;
  }

  async pushCommits(cwd: string): Promise<void> {
    await this.bridge.invokeOp("git.push", JSON.stringify({ cwd })).catch((e) => this.store.showToast(reason(e)));
  }

  listWorktrees(cwd: string): void {
    this.store.silentSend(() => this.bridge.invokeOp("worktrees.list", JSON.stringify({ cwd }))).catch(() => {});
  }

  async setPermission(session: string, mode: PermissionMode): Promise<void> {
    await this.bridge.setMode(session, mode, null).catch((e) => this.store.showToast(reason(e)));
  }
}

function parseGitFiles(raw: unknown): GitFile[] {
  if (!Array.isArray(raw)) return [];
  const out: GitFile[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const f = item as Record<string, unknown>;
    if (typeof f.path !== "string" || typeof f.status !== "string") continue;
    out.push({
      path: f.path,
      status: f.status,
      added: typeof f.added === "number" ? f.added : null,
      removed: typeof f.removed === "number" ? f.removed : null,
    });
  }
  return out;
}

function parseWorktrees(raw: unknown): Worktree[] {
  if (!Array.isArray(raw)) return [];
  const out: Worktree[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const w = item as Record<string, unknown>;
    if (typeof w.path !== "string" || typeof w.dirty !== "number") continue;
    out.push({
      path: w.path,
      branch: typeof w.branch === "string" ? w.branch : null,
      head: typeof w.head === "string" ? w.head : null,
      dirty: w.dirty,
      ahead: typeof w.ahead === "number" ? w.ahead : null,
      behind: typeof w.behind === "number" ? w.behind : null,
    });
  }
  return out;
}

function parseCheckpoints(raw: unknown): Checkpoint[] {
  if (!Array.isArray(raw)) return [];
  const out: Checkpoint[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const c = item as Record<string, unknown>;
    if (typeof c.turn_id !== "string" || typeof c.ref !== "string" || typeof c.sha !== "string" || typeof c.created_at !== "number") continue;
    out.push({ turnId: c.turn_id, refName: c.ref, sha: c.sha, createdAt: c.created_at });
  }
  return out;
}

function changesOf(cwd: string, scope: DiffScope | "turn", reply: DiffReply): Changes {
  return { cwd, scope: reply.kind === "checkpointsDiff" ? "turn" : scope, diff: reply.diff, files: reply.files, truncated: reply.truncated };
}

const stores = new WeakMap<Store, CodingStore>();

/** The controller of Helyx Code for a store: one for each store, made at the first call. */
export function codingOf(store: Store): CodingStore {
  let coding = stores.get(store);
  if (!coding) {
    coding = new CodingStore(store);
    stores.set(store, coding);
  }
  return coding;
}
