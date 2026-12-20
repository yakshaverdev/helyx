// The attention of a thread, and the short times of a thread row. Attention
// is derived and never stored: `needs` while an ask is open, `working` while
// a turn is open and no ask is open, `idle` in all other cases.

export type Attention = "needs" | "working" | "idle";

export function attentionOf(thread: { status: string }): Attention {
  if (thread.status === "waiting") return "needs";
  if (thread.status === "running") return "working";
  return "idle";
}

/** `now`, `5m`, `2h`, `3d`, `4w`: the time from `seconds` to `nowSeconds`. */
export function relativeTime(seconds: number, nowSeconds: number): string {
  const d = Math.max(0, nowSeconds - seconds);
  if (d < 60) return "now";
  if (d < 3600) return `${Math.floor(d / 60)}m`;
  if (d < 86400) return `${Math.floor(d / 3600)}h`;
  if (d < 604800) return `${Math.floor(d / 86400)}d`;
  return `${Math.floor(d / 604800)}w`;
}

/** `42s`, `3m`, `3m 07s`. A time below zero is `0s`. */
export function formatDuration(ms: number): string {
  const s = Math.max(0, Math.round(ms / 1000));
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  return s % 60 ? `${m}m ${String(s % 60).padStart(2, "0")}s` : `${m}m`;
}
