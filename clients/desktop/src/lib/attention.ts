// The attention state of a thread, and the thread groups of the sidebar.
// Attention is derived and never stored: `needs` while an ask is open,
// `working` while a turn is open and no ask is open, `idle` in all other cases.

import type { Project, Thread } from "./types";

export type Attention = "needs" | "working" | "idle";

export function attentionOf(thread: Pick<Thread, "status">): Attention {
  if (thread.status === "waiting") return "needs";
  if (thread.status === "running") return "working";
  return "idle";
}

export interface ThreadGroup {
  /** The project, or null for the threads with no project. */
  project: Project | null;
  threads: Thread[];
}

export interface SidebarSections {
  /** One group for each project, then one for the threads of no project when such a thread exists. */
  groups: ThreadGroup[];
  snoozed: Thread[];
  settled: Thread[];
}

const byPinThenActivity = (a: Thread, b: Thread) =>
  Number(b.inbox.pinned) - Number(a.inbox.pinned) || b.active_at - a.active_at;

const isSettled = (t: Thread) => t.inbox.state === "settled" || t.inbox.settled_at !== null;
const isArchived = (t: Thread) => t.inbox.state === "archived" || t.inbox.archived_at !== null;

/** The Activity filter keeps a thread that is unread, that runs, or that waits for you. */
export function hasActivity(thread: Pick<Thread, "status" | "inbox">): boolean {
  return thread.inbox.unread || attentionOf(thread) !== "idle";
}

/** The word of a thread row: what the thread does now, or that it ended with news. */
export function statusWord(thread: Pick<Thread, "status" | "inbox">): "Running" | "Waiting" | "Done" | null {
  const attention = attentionOf(thread);
  if (attention === "working") return "Running";
  if (attention === "needs") return "Waiting";
  return thread.inbox.unread ? "Done" : null;
}

/**
 * Puts each thread in one place only. Attention comes before a mark: a thread
 * that needs you stays in its group also when it is snoozed or settled, so the
 * Activity filter finds it. An archived thread and a subagent are in no
 * section.
 */
export function sidebarSections(threads: Thread[], projects: Project[], nowSeconds: number): SidebarSections {
  const out: SidebarSections = { groups: [], snoozed: [], settled: [] };
  const open: Thread[] = [];
  for (const t of threads) {
    if (t.parent?.kind === "child" || isArchived(t)) continue;
    if (attentionOf(t) === "needs") open.push(t);
    else if (t.inbox.snoozed_until !== null && t.inbox.snoozed_until > nowSeconds) out.snoozed.push(t);
    else if (isSettled(t)) out.settled.push(t);
    else open.push(t);
  }
  out.snoozed.sort((a, b) => (a.inbox.snoozed_until ?? 0) - (b.inbox.snoozed_until ?? 0));
  out.settled.sort((a, b) => b.active_at - a.active_at);
  open.sort(byPinThenActivity);

  const byProject = new Map<string | null, ThreadGroup>();
  for (const p of projects) byProject.set(p.id, { project: p, threads: [] });
  for (const t of open) {
    const known = t.project !== null && byProject.has(t.project);
    const key = known ? t.project : null;
    if (!byProject.has(key)) byProject.set(key, { project: null, threads: [] });
    byProject.get(key)!.threads.push(t);
  }
  out.groups = [...byProject.values()];
  return out;
}

export function relativeTime(seconds: number, nowSeconds: number): string {
  const d = Math.max(0, nowSeconds - seconds);
  if (d < 60) return "now";
  if (d < 3600) return `${Math.floor(d / 60)}m`;
  if (d < 86400) return `${Math.floor(d / 3600)}h`;
  if (d < 604800) return `${Math.floor(d / 86400)}d`;
  return `${Math.floor(d / 604800)}w`;
}

export function formatDuration(ms: number): string {
  const s = Math.round(ms / 1000);
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  return s % 60 ? `${m}m ${String(s % 60).padStart(2, "0")}s` : `${m}m`;
}
