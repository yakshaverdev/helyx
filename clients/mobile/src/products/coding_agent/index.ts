// Helyx Code: the contributions of the coding agent to the neutral shell.
// Project groups in the thread list, the worktree facet of a row, the Changes
// pill and sheet, the checkpoint facts of a turn footer, the context strip
// with the permission mode, the New thread fields, and a Settings group.

import { formatCounts, totalsOfFiles } from "../../lib/diff";
import { parseUnifiedDiff } from "../../lib/diff";
import { shortSha } from "../../lib/transcript";
import type { Product } from "../../shell/contributions";
import { ChangesSheet } from "./ChangesSheet";
import { ContextStrip } from "./ContextStrip";
import { DiffBlock } from "./DiffView";
import { projectGrouping, rootOf, workspaceFacet } from "./grouping";
import { loadPrefs } from "./prefs";
import { CodeSettings } from "./Settings";
import { startContribution } from "./StartFields";

export const CHANGES = "changes";

export const codingAgent: Product = {
  id: "coding_agent",
  word: "Code",
  grouping: projectGrouping,
  rowFacet: (thread, state) => workspaceFacet(thread, state.snapshot.worktrees),
  onOpenThread: ({ store, thread }) => {
    if (!thread) return;
    store.listWorktrees(rootOf(thread.cwd));
    void store.requestChanges(thread.cwd, "uncommitted");
  },
  inspector: [
    {
      id: CHANGES,
      pill: ({ state }) => {
        const changes = state.changes;
        if (!changes) return null;
        const files = changes.files.length ? changes.files : parseUnifiedDiff(changes.diff);
        const totals = totalsOfFiles(files);
        return totals.files ? formatCounts(totals.added, totals.removed) : null;
      },
      Sheet: ChangesSheet,
    },
  ],
  turnFacts: (turn, { store, thread }) => {
    const facts = [];
    if (turn.paths.length) {
      facts.push({
        key: "files",
        text: `${turn.paths.length} ${turn.paths.length === 1 ? "file" : "files"} changed`,
        opens: turn.checkpoint ? { inspector: CHANGES, focus: `turn:${turn.checkpoint.turnId}` } : { inspector: CHANGES, focus: "turn" },
      });
    }
    const checkpoint = turn.checkpoint;
    if (checkpoint && thread) {
      facts.push({
        key: "restore",
        text: `Restore ${shortSha(checkpoint.sha)}`,
        menu: {
          title: `Restore ${shortSha(checkpoint.sha)}`,
          items: [
            {
              title: "Files",
              detail: "The work tree goes back to the end of this turn. The conversation stays.",
              onPress: () => void store.restore(thread.id, checkpoint.turnId),
            },
          ],
        },
      });
    }
    return facts;
  },
  ContextStrip,
  start: startContribution,
  blockViews: { diff: DiffBlock },
  Settings: CodeSettings,
};

/** Reads the stored preferences of the product once at start. */
export function bootCodingAgent(): void {
  void loadPrefs();
}

export const PRODUCTS: Product[] = [codingAgent];
