// The attention of a thread and the one calm list of the root screen.
// Attention is derived and never stored: `Needs you` while an ask is open,
// `Working` while a turn runs, idle in all other cases. A thread is in one
// place only.

import type { Inbox, Record, Snapshot, Status } from "./types";

export type Attention = "needs" | "working" | "idle";

/** A row of the thread list: a record of the Hub feed, or a live session of a server with no Hub. */
export interface Thread {
  id: string;
  title: string;
  project: string | null;
  cwd: string;
  model: string;
  status: Status;
  activeAt: number;
  inbox: Inbox;
  /** A subagent of another thread: it is in no section. */
  child: boolean;
}

const OPEN_INBOX: Inbox = {
  pinned: false,
  snoozedUntil: null,
  settledAt: null,
  archivedAt: null,
  lastReadSeq: 0,
  state: "active",
  unread: false,
};

/** The first line of a prompt, cut for a row. */
export function titleOf(title: string, prompt: string, fallback: string): string {
  const text = (title || prompt).split("\n")[0].trim();
  if (!text) return fallback;
  return text.length > 80 ? `${text.slice(0, 79)}…` : text;
}

export function basename(path: string): string {
  const parts = path.split("/").filter(Boolean);
  return parts[parts.length - 1] ?? path;
}

export function threadOfRecord(r: Record): Thread {
  return {
    id: r.session,
    title: titleOf(r.title, r.prompt, basename(r.cwd)),
    project: r.project,
    cwd: r.cwd,
    model: r.model,
    status: r.status,
    activeAt: r.activeAt,
    inbox: r.inbox,
    child: r.parentKind === "child",
  };
}

/** The threads of a snapshot: the records feed under a Hub, else the live sessions. */
export function threadsOf(snapshot: Snapshot): Thread[] {
  if (snapshot.recordsFeed) return snapshot.records.map(threadOfRecord);
  return snapshot.live.map((s) => ({
    id: s.id,
    title: basename(s.cwd) || s.id,
    project: null,
    cwd: s.cwd,
    model: s.model,
    status: s.running ? "running" : "idle",
    activeAt: 0,
    inbox: OPEN_INBOX,
    child: false,
  }));
}

export function attentionOf(thread: Pick<Thread, "status">): Attention {
  if (thread.status === "waiting") return "needs";
  if (thread.status === "running") return "working";
  return "idle";
}

export interface ThreadGroup {
  key: string;
  label: string;
  threads: Thread[];
  /** The cwd that a `+` of the group starts a thread in, when the group has one. */
  cwd: string | null;
}

/** A product groups the open threads its own way (Helyx Code: by project). */
export type Grouping = (open: Thread[]) => ThreadGroup[];

export interface Sections {
  /** The queue at the top, across all groups. */
  needs: Thread[];
  /** The project groups of a product, or `Working` and `Idle` in the bare shell. Empty groups are left out. */
  groups: ThreadGroup[];
  snoozed: Thread[];
  settled: Thread[];
}

export const byPinThenActivity = (a: Thread, b: Thread) =>
  Number(b.inbox.pinned) - Number(a.inbox.pinned) || b.activeAt - a.activeAt;

const isSettled = (t: Thread) => t.inbox.state === "settled" || t.inbox.settledAt !== null;
const isArchived = (t: Thread) => t.inbox.state === "archived" || t.inbox.archivedAt !== null;

/** The bare shell: two flat attention groups. */
export const attentionGroups: Grouping = (open) =>
  [
    { key: "working", label: "Working", threads: open.filter((t) => attentionOf(t) === "working"), cwd: null },
    { key: "idle", label: "Idle", threads: open.filter((t) => attentionOf(t) === "idle"), cwd: null },
  ].filter((g) => g.threads.length > 0);

/**
 * Puts each thread in one place. Attention comes before a mark: a thread that
 * needs you is in `needs` also when it is snoozed or settled. An archived
 * thread and a subagent are in no section (archived threads are in search).
 */
export function sections(threads: Thread[], nowSeconds: number, grouping: Grouping | null = null): Sections {
  const out: Sections = { needs: [], groups: [], snoozed: [], settled: [] };
  const open: Thread[] = [];
  for (const t of threads) {
    if (t.child || isArchived(t)) continue;
    if (attentionOf(t) === "needs") out.needs.push(t);
    else if (t.inbox.snoozedUntil !== null && t.inbox.snoozedUntil > nowSeconds) out.snoozed.push(t);
    else if (isSettled(t)) out.settled.push(t);
    else open.push(t);
  }
  out.needs.sort((a, b) => b.activeAt - a.activeAt);
  out.snoozed.sort((a, b) => (a.inbox.snoozedUntil ?? 0) - (b.inbox.snoozedUntil ?? 0));
  out.settled.sort((a, b) => b.activeAt - a.activeAt);
  open.sort(byPinThenActivity);
  out.groups = (grouping ?? attentionGroups)(open).filter((g) => g.threads.length > 0);
  return out;
}

/** The instant filter of the search field: each word in the title or the project. */
export function filterThreads(threads: Thread[], query: string): Thread[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return threads;
  return threads.filter((t) => {
    const text = `${t.title} ${t.project ?? ""} ${basename(t.cwd)}`.toLowerCase();
    return words.every((w) => text.includes(w));
  });
}

export function relativeTime(seconds: number, nowSeconds: number): string {
  if (!seconds) return "";
  const d = Math.max(0, nowSeconds - seconds);
  if (d < 60) return "now";
  if (d < 3600) return `${Math.floor(d / 60)}m`;
  if (d < 86400) return `${Math.floor(d / 3600)}h`;
  if (d < 604800) return `${Math.floor(d / 86400)}d`;
  return `${Math.floor(d / 604800)}w`;
}

export function formatDuration(ms: number): string {
  const s = Math.max(0, Math.round(ms / 1000));
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  return s % 60 ? `${m}m ${String(s % 60).padStart(2, "0")}s` : `${m}m`;
}

/** The snooze time of a swipe: tomorrow at 9:00, local time. */
export function tomorrowAtNine(now: Date): number {
  const t = new Date(now);
  t.setDate(t.getDate() + 1);
  t.setHours(9, 0, 0, 0);
  return Math.floor(t.getTime() / 1000);
}
