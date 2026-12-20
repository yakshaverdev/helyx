// What Helyx Code asks for when a thread opens and when a turn ends, and the
// facts that it adds to the footer of a turn. No view is here, so the unit
// tests run these contributions against the store.

import type { Product, TurnFact } from "../../shell/contributions";
import { requestCheckpoints, restoreFact, turnCheckpoint } from "./checkpoints";
import { codingOf } from "./codingStore";
import { rootOf } from "./grouping";

/** The id of the Changes inspector. */
export const CHANGES = "changes";

export const threadContributions: Pick<Product, "onOpenThread" | "onTurnEnd" | "turnFacts"> = {
  onOpenThread: (ctx) => {
    const { store, thread } = ctx;
    if (!thread) return;
    const coding = codingOf(store);
    coding.listWorktrees(rootOf(thread.cwd));
    void coding.requestChanges(thread.cwd, "uncommitted");
    requestCheckpoints(ctx);
  },
  onTurnEnd: requestCheckpoints,
  turnFacts: (turn, ctx) => {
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
