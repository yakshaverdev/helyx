// The attention state of a thread, and the one calm list of the sidebar.
// Attention is derived and never stored: `Needs you` while an ask is open,
// `Working` while a turn is open and no ask is open, `Idle` in all other cases.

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
  /** The queue at the top, across all projects. */
  needs: Thread[];
  /** The project groups. Empty when fewer than two groups exist. */
  groups: ThreadGroup[];
  /** The attention sections, used when `groups` is empty. */
  working: Thread[];
  idle: Thread[];
  snoozed: Thread[];
  settled: Thread[];
}

const byPinThenActivity = (a: Thread, b: Thread) =>
  Number(b.inbox.pinned) - Number(a.inbox.pinned) || b.active_at - a.active_at;

const isSettled = (t: Thread) => t.inbox.state === "settled" || t.inbox.settled_at !== null;
const isArchived = (t: Thread) => t.inbox.state === "archived" || t.inbox.archived_at !== null;

/**
 * Puts each thread in one place only. Attention comes before a mark: a thread
 * that needs you is in `needs` also when it is snoozed or settled, and it
 * leaves its project group while it is there. An archived thread and a
 * subagent are in no section.
 */
export function sidebarSections(threads: Thread[], projects: Project[], nowSeconds: number): SidebarSections {
  const out: SidebarSections = { needs: [], groups: [], working: [], idle: [], snoozed: [], settled: [] };
  const open: Thread[] = [];
  for (const t of threads) {
    if (t.parent?.kind === "child" || isArchived(t)) continue;
    if (attentionOf(t) === "needs") out.needs.push(t);
    else if (t.inbox.snoozed_until !== null && t.inbox.snoozed_until > nowSeconds) out.snoozed.push(t);
    else if (isSettled(t)) out.settled.push(t);
    else open.push(t);
  }
  out.needs.sort((a, b) => b.active_at - a.active_at);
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
  const groups = [...byProject.values()];
  if (groups.length >= 2) {
    out.groups = groups;
  } else {
    out.working = open.filter((t) => attentionOf(t) === "working");
    out.idle = open.filter((t) => attentionOf(t) === "idle");
  }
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
