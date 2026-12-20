// The Inspector of a thread: the rail is the index, the pane is the detail.
// Each contribution gives its summary and its turn foot through a probe; the
// frame keeps them for each thread.

import { useMemo, useState } from "react";
import type { Thread } from "../lib/types";
import type { InspectorRow } from "./Inspector";
import { INSPECTOR_ROWS, type InspectorSummary, type Registry, type TurnFoot } from "./regions";

interface Input {
  registry: Registry;
  selected: string | null;
  thread: Thread | null;
  connected: boolean;
  /** The id of the detail that the boot parameters open. */
  bootPane?: string;
}

export function useInspector({ registry, selected, thread, connected, bootPane }: Input) {
  const [pane, setPane] = useState<{ id: string; arg?: unknown } | null>(bootPane ? { id: bootPane } : null);
  /** The Inspector rail of a thread is on. ⌘I changes it. */
  const [railOn, setRailOn] = useState(true);
  const [summaries, setSummaries] = useState<Record<string, InspectorSummary | null>>({});
  const [turnFeet, setTurnFeet] = useState<Record<string, TurnFoot | null>>({});

  const keyOf = (id: string) => `${selected}:${id}`;
  const onSummary = (id: string, summary: InspectorSummary | null) => setSummaries((all) => ({ ...all, [keyOf(id)]: summary }));
  const onTurnFoot = (id: string, foot: TurnFoot | null) => setTurnFeet((all) => ({ ...all, [keyOf(id)]: foot }));
  const hasThread = !!thread;
  const feet = useMemo(
    () => (hasThread && connected ? registry.inspector.flatMap((c) => (turnFeet[keyOf(c.id)] ? [{ id: c.id, foot: turnFeet[keyOf(c.id)]! }] : [])) : []),
    [hasThread, connected, registry, turnFeet, selected],
  );
  const rows: InspectorRow[] = thread
    ? registry.inspector.flatMap((c) => (summaries[keyOf(c.id)] ? [{ contribution: c, summary: summaries[keyOf(c.id)]! }] : [])).slice(0, INSPECTOR_ROWS)
    : [];
  const contribution = pane && thread ? registry.inspector.find((c) => c.id === pane.id && c.detail) ?? null : null;

  /** Opens the detail of a contribution in the pane. False: the contribution has no detail. */
  const open = (id: string, arg?: unknown): boolean => {
    if (!registry.inspector.some((c) => c.id === id && c.detail)) return false;
    setPane({ id, arg });
    return true;
  };
  const close = () => setPane(null);
  const toggle = () => (contribution ? close() : setRailOn((on) => !on));

  return {
    railOn,
    rows,
    feet,
    /** The contribution of the open pane, with its argument and its summary. */
    pane: contribution ? { contribution, arg: pane!.arg, summary: summaries[keyOf(contribution.id)] ?? null } : null,
    open,
    close,
    toggle,
    onSummary,
    onTurnFoot,
  };
}
