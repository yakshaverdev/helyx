// Coding-agent wire extension ops (`apps/coding_agent/lib/coding_agent/wire_ops.ex`).
// Invoked over the neutral `Bridge.invoke` surface so the desktop shell stays
// free of Git, worktree, and checkpoint protocol knowledge.

import type { Bridge } from "../../../../clients/desktop/src/lib/bridge";
import { OP_TIMEOUT_MARGIN_MS } from "../../../../clients/desktop/src/lib/bridge";

/** Per-op local timeouts aligned with `CodingAgent.WireOps` deadlines + client margin. */
export const CODING_OP_TIMEOUT_MS = {
  "worktrees.list": 30_000 + OP_TIMEOUT_MARGIN_MS,
  "worktrees.remove": 95_000 + OP_TIMEOUT_MARGIN_MS,
  "git.diff": 65_000 + OP_TIMEOUT_MARGIN_MS,
  "git.commit": 95_000 + OP_TIMEOUT_MARGIN_MS,
  "git.push": 80_000 + OP_TIMEOUT_MARGIN_MS,
  "checkpoints.list": 70_000 + OP_TIMEOUT_MARGIN_MS,
  "checkpoints.diff": 160_000 + OP_TIMEOUT_MARGIN_MS,
  "checkpoints.restore": 220_000 + OP_TIMEOUT_MARGIN_MS,
} as const;

export interface Worktree {
  path: string;
  branch: string | null;
  head: string | null;
  dirty: number;
  ahead: number;
  behind: number;
}

export interface WorkspaceFacts {
  cwd: string;
  branch: string | null;
  worktree: boolean;
  dirty: number;
}

export interface GitFile {
  path: string;
  status: "added" | "modified" | "deleted" | "untracked";
  added: number | null;
  removed: number | null;
}

export interface GitDiff {
  diff: string;
  truncated: boolean;
  files: GitFile[];
}

export interface Checkpoint {
  turn_id: string;
  ref_name: string;
  sha: string;
  created_at: number;
}

const GIT_STATUSES = new Set<GitFile["status"]>(["added", "modified", "deleted", "untracked"]);

export async function worktreesList(bridge: Bridge, cwd: string): Promise<Worktree[]> {
  const res = await bridge.invoke<{ worktrees?: unknown[] }>(
    "worktrees.list",
    { cwd },
    { timeoutMs: CODING_OP_TIMEOUT_MS["worktrees.list"] },
  );
  if (!Array.isArray(res?.worktrees)) return [];
  const out: Worktree[] = [];
  for (const item of res.worktrees) {
    if (!item || typeof item !== "object") continue;
    const w = item as Record<string, unknown>;
    if (typeof w.path !== "string") continue;
    out.push({
      path: w.path,
      branch: typeof w.branch === "string" ? w.branch : null,
      head: typeof w.head === "string" ? w.head : null,
      dirty: typeof w.dirty === "number" ? w.dirty : 0,
      ahead: typeof w.ahead === "number" ? w.ahead : 0,
      behind: typeof w.behind === "number" ? w.behind : 0,
    });
  }
  return out;
}

export async function gitDiff(bridge: Bridge, cwd: string, scope: "uncommitted" | "branch"): Promise<GitDiff> {
  const res = await bridge.invoke<Record<string, unknown>>(
    "git.diff",
    { cwd, scope },
    { timeoutMs: CODING_OP_TIMEOUT_MS["git.diff"] },
  );
  const rawFiles = Array.isArray(res?.files) ? res.files : [];
  const files: GitFile[] = [];
  for (const item of rawFiles) {
    if (!item || typeof item !== "object") continue;
    const f = item as Record<string, unknown>;
    if (typeof f.path !== "string" || typeof f.status !== "string" || !GIT_STATUSES.has(f.status as GitFile["status"])) continue;
    files.push({
      path: f.path,
      status: f.status as GitFile["status"],
      added: typeof f.added === "number" ? f.added : null,
      removed: typeof f.removed === "number" ? f.removed : null,
    });
  }
  return {
    diff: typeof res?.diff === "string" ? res.diff : "",
    truncated: Boolean(res?.truncated),
    files,
  };
}

export async function gitCommit(bridge: Bridge, cwd: string, message: string, paths: string[]): Promise<string> {
  if (paths.length === 0) throw new Error("choose at least one file to commit");
  const res = await bridge.invoke<{ sha?: unknown }>(
    "git.commit",
    { cwd, message, paths },
    { timeoutMs: CODING_OP_TIMEOUT_MS["git.commit"] },
  );
  if (typeof res?.sha !== "string") throw new Error("unexpected git.commit reply");
  return res.sha;
}

export async function gitPush(bridge: Bridge, cwd: string): Promise<string> {
  const res = await bridge.invoke<{ output?: unknown }>(
    "git.push",
    { cwd },
    { timeoutMs: CODING_OP_TIMEOUT_MS["git.push"] },
  );
  return typeof res?.output === "string" ? res.output : "";
}

export async function checkpointsList(bridge: Bridge, session: string): Promise<Checkpoint[]> {
  const res = await bridge.invoke<{ checkpoints?: unknown[] }>(
    "checkpoints.list",
    { session },
    { timeoutMs: CODING_OP_TIMEOUT_MS["checkpoints.list"] },
  );
  if (!Array.isArray(res?.checkpoints)) return [];
  const out: Checkpoint[] = [];
  for (const item of res.checkpoints) {
    if (!item || typeof item !== "object") continue;
    const c = item as Record<string, unknown>;
    const refName = typeof c.ref === "string" ? c.ref : typeof c.ref_name === "string" ? c.ref_name : null;
    if (typeof c.turn_id !== "string" || !refName || typeof c.sha !== "string" || typeof c.created_at !== "number") continue;
    out.push({ turn_id: c.turn_id, ref_name: refName, sha: c.sha, created_at: c.created_at });
  }
  return out;
}

export async function checkpointsDiff(
  bridge: Bridge,
  session: string,
  from: string,
  to?: string | null,
): Promise<{ diff: string; truncated: boolean }> {
  const params: Record<string, unknown> = { session, from };
  if (to) params.to = to;
  const res = await bridge.invoke<{ diff?: unknown; truncated?: unknown }>(
    "checkpoints.diff",
    params,
    { timeoutMs: CODING_OP_TIMEOUT_MS["checkpoints.diff"] },
  );
  return {
    diff: typeof res?.diff === "string" ? res.diff : "",
    truncated: Boolean(res?.truncated),
  };
}

export async function checkpointsRestore(bridge: Bridge, session: string, turnId: string): Promise<void> {
  await bridge.invoke(
    "checkpoints.restore",
    { session, turn_id: turnId },
    { timeoutMs: CODING_OP_TIMEOUT_MS["checkpoints.restore"] },
  );
}
