// Helyx Code: the contributions of the coding agent to the neutral shell.
// Project groups in the thread list, the worktree facet of a row, the Changes
// pill and sheet, the checkpoint facts of a turn footer, the context strip
// with the permission mode, the New thread fields, and a Settings group.

import { formatCounts, totalsOfFiles } from "../../lib/diff";
import { parseUnifiedDiff } from "../../lib/diff";
import type { Store } from "../../lib/store";
import type { Product } from "../../shell/contributions";
import { ChangesSheet } from "./ChangesSheet";
import { codingOf, codingState } from "./codingStore";
import { ContextStrip } from "./ContextStrip";
import { DiffBlock } from "./DiffView";
import { projectGrouping, workspaceFacet } from "./grouping";
import { loadPrefs } from "./prefs";
import { CodeSettings } from "./Settings";
import { startContribution } from "./StartFields";
import { CHANGES, threadContributions } from "./thread";

export { CHANGES };

export const codingAgent: Product = {
  id: "coding_agent",
  word: "Code",
  grouping: projectGrouping,
  rowFacet: (thread, state) => workspaceFacet(thread, state.snapshot.worktrees),
  ...threadContributions,
  inspector: [
    {
      id: CHANGES,
      pill: ({ state }) => {
        const changes = codingState(state).changes;
        if (!changes) return null;
        const files = changes.files.length ? changes.files : parseUnifiedDiff(changes.diff);
        const totals = totalsOfFiles(files);
        return totals.files ? formatCounts(totals.added, totals.removed) : null;
      },
      Sheet: ChangesSheet,
    },
  ],
  ContextStrip,
  start: startContribution,
  blockViews: { diff: DiffBlock },
  Settings: CodeSettings,
};

/** Reads the stored preferences of the product once at start, and gives the store its controller. */
export function bootCodingAgent(store: Store): void {
  codingOf(store);
  void loadPrefs();
}

export const PRODUCTS: Product[] = [codingAgent];
