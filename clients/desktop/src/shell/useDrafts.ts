// The drafts of the composer: one text, its cites, and one stash for each
// thread and for the new-thread stage.

import { useCallback, useMemo, useRef, useState } from "react";
import { addCite, type Cite } from "../lib/cites";
import { PromptStash } from "../lib/stash";

const EMPTY_CITES: Cite[] = [];
const EMPTY_CITED: ReadonlySet<string> = new Set();

export function useDrafts(key: string, toast: (message: string) => void) {
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [citesBy, setCitesBy] = useState<Record<string, Cite[]>>({});
  const [, setStashTick] = useState(0);
  const stash = useRef(new PromptStash());

  const draft = drafts[key] ?? "";
  const cites = citesBy[key] ?? EMPTY_CITES;
  const cited = useMemo(() => (cites.length ? new Set(cites.map((c) => c.ref)) : EMPTY_CITED), [cites]);
  const setDraft = useCallback((text: string) => setDrafts((d) => ({ ...d, [key]: text })), [key]);
  /** Changes the draft of `at`, which can be a stage that is not open. */
  const editDraft = (at: string, edit: (text: string) => string) => setDrafts((d) => ({ ...d, [at]: edit(d[at] ?? "") }));

  const cite = (c: Cite) => setCitesBy((all) => ({ ...all, [key]: addCite(all[key] ?? EMPTY_CITES, c) }));
  const uncite = (ref: string) =>
    setCitesBy((all) => {
      const next = (all[key] ?? EMPTY_CITES).filter((c) => c.ref !== ref);
      return { ...all, [key]: next.length ? next : EMPTY_CITES };
    });
  const clearCites = (at: string) => setCitesBy((c) => ({ ...c, [at]: EMPTY_CITES }));

  /** Puts a text and its cites back before what the person wrote after a send that failed. */
  const restore = (at: string, previousText: string, previousCites: Cite[]) => {
    if (previousText) {
      setDrafts((d) => ({ ...d, [at]: d[at] ? `${previousText}\n${d[at]}` : previousText }));
    }
    if (previousCites.length) {
      setCitesBy((all) => {
        const current = all[at] ?? [];
        const seen = new Set(current.map((c) => c.ref));
        return { ...all, [at]: [...previousCites.filter((c) => !seen.has(c.ref)), ...current] };
      });
    }
  };

  const toggleStash = () => {
    const result = stash.current.toggle(key, draft);
    setDraft(result.draft);
    setStashTick((n) => n + 1);
    toast({ stashed: "The draft is in the stash", restored: "The draft is back", swapped: "The draft and the stash changed places", empty: "The stash is empty" }[result.action]);
  };

  return { key, draft, cites, cited, setDraft, editDraft, cite, uncite, clearCites, restore, toggleStash, stashed: stash.current.has(key) };
}

export type Drafts = ReturnType<typeof useDrafts>;
