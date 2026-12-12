// The notifications of the system, through the Notification API of the web
// view. A web view with no such API gives no notification, and Settings says
// so.

import type { Thread } from "./types";

type Api = { permission: string; requestPermission: () => Promise<string>; new (title: string, options?: { body?: string }): unknown };

const api = (): Api | null => (typeof window !== "undefined" && "Notification" in window ? (window as unknown as { Notification: Api }).Notification : null);

export function canNotify(): boolean {
  return api() !== null;
}

/** Asks the system for the right to notify, one time. */
export function askToNotify(): void {
  const n = api();
  if (n && n.permission === "default") void n.requestPermission().catch(() => {});
}

export function notify(title: string, body: string): void {
  const n = api();
  if (!n || n.permission !== "granted") return;
  try {
    new n(title, { body });
  } catch {
    // A web view can refuse a notification. The thread row still shows the state.
  }
}

export interface Notice {
  kind: "asks" | "done";
  session: string;
  title: string;
}

/**
 * What changed between two snapshots that a person wants to know: a thread
 * now waits for them, or a turn ended. A subagent gives no notice.
 */
export function noticesOf(before: Thread[], after: Thread[]): Notice[] {
  const was = new Map(before.map((t) => [t.session, t.status]));
  return after.flatMap((t): Notice[] => {
    const old = was.get(t.session);
    if (t.parent?.kind === "child" || old === undefined || old === t.status) return [];
    if (t.status === "waiting") return [{ kind: "asks", session: t.session, title: t.title }];
    if (old === "running" && t.status !== "running") return [{ kind: "done", session: t.session, title: t.title }];
    return [];
  });
}
