// Helyx Code: the contributions of the coding agent to the neutral shell.
// Project groups in the thread list, the worktree facet of a row, the Changes
// pill and sheet, the checkpoint facts of a turn footer, the context strip
// with the permission mode, the New thread fields, and a Settings group.

import type { Store } from "../../../../clients/mobile/src/lib/store";
import type { Product } from "../../../../clients/mobile/src/shell/contributions";
import { ChangesSheet } from "./ChangesSheet";
import { codingOf, codingState } from "./codingStore";
import { ContextStrip } from "./ContextStrip";
import { DiffBlock } from "./DiffView";
import { projectGrouping, workspaceFacet } from "./grouping";
import { loadPrefs } from "./prefs";
import { CodeSettings } from "./Settings";
import { startContribution } from "./StartFields";
import { CHANGES, changesPill, threadContributions } from "./thread";

export { CHANGES };

export const codingAgent: Product = {
  id: "coding_agent",
  word: "Code",
  workspace: "threads",
  grouping: projectGrouping,
  rowFacet: (thread, state) => workspaceFacet(thread, codingState(state).worktrees),
  ...threadContributions,
  inspector: [
    {
      id: CHANGES,
      pill: changesPill,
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
