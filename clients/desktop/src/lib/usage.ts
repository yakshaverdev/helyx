// The usage that the snapshot holds: the context of the open thread, and the
// activity of the last 7 days by model. The snapshot holds no cost. When the
// bridge gives the totals of the ledger of the server, they go here.

import type { DesktopState, Thread, Usage } from "./types";

const WEEK_SECONDS = 7 * 86_400;

export interface ContextUse {
  tokens: number;
  window: number;
  /** 0 to 100. */
  percent: number;
}

/** The part of the context window that a thread uses. Null when the server did not say. */
export function contextUse(usage: Usage | null | undefined): ContextUse | null {
  if (!usage || usage.context_window <= 0) return null;
  return { tokens: usage.context_tokens, window: usage.context_window, percent: Math.min(100, Math.round((usage.context_tokens / usage.context_window) * 100)) };
}

export interface WeekUse {
  /** The threads with activity in the last 7 days. Subagents count. */
  threads: number;
  running: number;
  waiting: number;
  /** The threads of each model, most threads first. */
  models: { model: string; threads: number }[];
}

/** What the threads of the server did in the last 7 days. */
export function weekUse(threads: Thread[], nowSeconds: number): WeekUse {
  const recent = threads.filter((t) => nowSeconds - t.active_at < WEEK_SECONDS);
  const byModel = new Map<string, number>();
  for (const t of recent) byModel.set(t.model, (byModel.get(t.model) ?? 0) + 1);
  return {
    threads: recent.length,
    running: recent.filter((t) => t.status === "running").length,
    waiting: recent.filter((t) => t.status === "waiting").length,
    models: [...byModel].map(([model, count]) => ({ model, threads: count })).sort((a, b) => b.threads - a.threads || a.model.localeCompare(b.model)),
  };
}

/** The open thread of the snapshot with its context, for the Usage page. */
export function sessionUse(state: DesktopState): { title: string; context: ContextUse | null } | null {
  const view = state.followed;
  if (!view) return null;
  const title = state.threads.find((t) => t.session === view.session)?.title ?? "Thread";
  return { title, context: contextUse(view.usage) };
}
