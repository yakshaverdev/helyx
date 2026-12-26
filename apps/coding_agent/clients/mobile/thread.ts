// What Helyx Code asks for when a thread opens and when a turn ends, and the
// facts that it adds to the footer of a turn. No view is here, so the unit
// tests run these contributions against the store.

import { formatCounts, parseUnifiedDiff, totalsOfFiles } from "../../../../clients/mobile/src/lib/diff";
import type { Product, ShellContext, TurnFact } from "../../../../clients/mobile/src/shell/contributions";
import { requestCheckpoints, restoreFact, turnCheckpoint } from "./checkpoints";
import { codingOf, codingState } from "./codingStore";
import { rootOf } from "./grouping";

/** The id of the Changes inspector. */
export const CHANGES = "changes";

/** The pill counts of the Changes inspector, or null when the thread has no matching changes. */
export function changesPill({ state, thread }: Pick<ShellContext, "state" | "thread">): string | null {
  if (!thread?.cwd) return null;
  const changes = codingState(state).changes;
  if (!changes || changes.cwd !== thread.cwd) return null;
  const files = changes.files.length ? changes.files : parseUnifiedDiff(changes.diff);
  const totals = totalsOfFiles(files);
  return totals.files ? formatCounts(totals.added, totals.removed) : null;
}

export const threadContributions: Pick<Product, "onOpenThread" | "onTurnEnd" | "turnFacts"> = {
  onOpenThread: (ctx) => {
    const { store, thread } = ctx;
    if (!thread?.cwd) return;
    const coding = codingOf(store);
    coding.listWorktrees(rootOf(thread.cwd));
    void coding.requestChanges(thread.cwd, "uncommitted");
    requestCheckpoints(ctx);
  },
  onTurnEnd: (ctx) => {
    if (ctx.thread?.cwd) requestCheckpoints(ctx);
  },
  turnFacts: (turn, ctx) => {
    if (!ctx.thread?.cwd) return [];
    const facts: TurnFact[] = [];
    if (turn.paths.length) {
      const checkpoint = turnCheckpoint(turn, ctx);
      facts.push({
        key: "files",
        text: `${turn.paths.length} ${turn.paths.length === 1 ? "file" : "files"} changed`,
        opens: checkpoint ? { inspector: CHANGES, focus: `turn:${checkpoint.turnId}` } : { inspector: CHANGES, focus: "turn" },
      });
    }
    const restore = restoreFact(turn, ctx);
    if (restore) facts.push(restore);
    return facts;
  },
};
