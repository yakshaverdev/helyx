import type { Thread } from "./types";

export interface InboxSections {
  waiting: Thread[];
  pinned: Thread[];
  active: Thread[];
  settled: Thread[];
}

const byActivity = (a: Thread, b: Thread) => b.active_at - a.active_at;

/**
 * Splits threads into the Inbox sections: waiting first, then pinned, active
 * (and working), and settled. Archived and snoozed threads are hidden.
 */
export function inboxSections(threads: Thread[], nowSeconds: number): InboxSections {
  const sections: InboxSections = { waiting: [], pinned: [], active: [], settled: [] };
  for (const t of [...threads].sort(byActivity)) {
    const { state, pinned, snoozed_until } = t.inbox;
    if (state === "archived") continue;
    if (state === "waiting") sections.waiting.push(t);
    else if (snoozed_until !== null && snoozed_until > nowSeconds) continue;
    else if (pinned) sections.pinned.push(t);
    else if (state === "settled") sections.settled.push(t);
    else sections.active.push(t);
  }
  return sections;
}

/** Threads by project folder, for the Projects view. */
export function projectGroups(threads: Thread[]): { project: string; threads: Thread[] }[] {
  const groups = new Map<string, Thread[]>();
  for (const t of [...threads].sort(byActivity)) {
    if (t.inbox.state === "archived") continue;
    const key = t.project ?? t.cwd;
    groups.set(key, [...(groups.get(key) ?? []), t]);
  }
  return [...groups].map(([project, threads]) => ({ project, threads }));
}

export function basename(path: string): string {
  const parts = path.replace(/\/+$/, "").split("/");
  return parts[parts.length - 1] || path;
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
  return s % 60 ? `${m}m ${s % 60}s` : `${m}m`;
}
