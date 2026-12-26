// The project groups of Helyx Code: the open threads by project, in place of
// the `Working` and `Idle` sections of the bare shell, and the workspace
// facet of a row (its worktree branch, when it differs from the main checkout).

import { basename, type Grouping, type Thread, type ThreadGroup } from "../../../../clients/mobile/src/lib/attention";
import type { Worktree } from "./codingStore";

export const projectOf = (t: Pick<Thread, "project" | "cwd">): string => t.project ?? (basename(t.cwd) || "No project");

/** Groups the open threads by project, in the order of their newest thread. */
export const projectGrouping: Grouping = (open) => {
  const groups = new Map<string, ThreadGroup>();
  for (const t of open) {
    const key = projectOf(t);
    const group = groups.get(key);
    if (!group) {
      groups.set(key, { key, label: key, threads: [t], cwd: t.cwd ? rootOf(t.cwd) : null });
    } else {
      if (!group.cwd && t.cwd) group.cwd = rootOf(t.cwd);
      group.threads.push(t);
    }
  }
  return [...groups.values()];
};

/** The checkout of a worktree path: the part before `/.worktrees/`. */
export function rootOf(cwd: string): string {
  const at = cwd.indexOf("/.worktrees/");
  return at < 0 ? cwd : cwd.slice(0, at);
}

/** The worktree of a cwd: the longest worktree path that holds it. */
export function worktreeOf(cwd: string | null, worktrees: Worktree[]): Worktree | null {
  if (!cwd) return null;
  let best: Worktree | null = null;
  for (const w of worktrees) if ((cwd === w.path || cwd.startsWith(`${w.path}/`)) && (!best || w.path.length > best.path.length)) best = w;
  return best;
}

/** The second line of a row: the branch of a thread that runs in a worktree, none in the main checkout. */
export function workspaceFacet(t: Pick<Thread, "cwd">, worktrees: Worktree[]): string | null {
  if (!t.cwd) return null;
  const w = worktreeOf(t.cwd, worktrees);
  if (!w || w.path === rootOf(t.cwd)) return null;
  return w.branch ? `wt/${w.branch.replace(/^helyx\//, "")}` : "detached worktree";
}
