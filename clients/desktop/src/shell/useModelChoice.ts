// The model and the thinking level of the composer: those of the open
// thread, or the choice for the next thread, and the favorites of the picker.

import { useMemo, useState } from "react";
import type { Bridge } from "../lib/bridge";
import { defaultModel, effortFor, loadModelMemory, saveModelMemory, togglePin, unknownModel, type ModelEntry } from "../lib/models";
import type { DesktopState, SessionView, Thread } from "../lib/types";

interface Input {
  bridge: Bridge;
  state: DesktopState;
  catalog: ModelEntry[];
  selected: string | null;
  thread: Thread | null;
  view: SessionView | null;
  pref: <T>(key: string) => T;
  fail: (e: unknown) => void;
}

export function useModelChoice({ bridge, state, catalog, selected, thread, view, pref, fail }: Input) {
  const [newModel, setNewModel] = useState<string | null>(null);
  const [newEffort, setNewEffort] = useState<string | null>(null);
  const [memory, setMemory] = useState(loadModelMemory);

  const modelRef = view?.model ?? thread?.model ?? defaultModel(state.providers, newModel ?? pref<string>("models.default"));
  const model: ModelEntry | null = useMemo(() => {
    if (!modelRef) return null;
    return catalog.find((m) => m.ref === modelRef) ?? unknownModel(modelRef);
  }, [catalog, modelRef]);
  const effort = effortFor(model ?? undefined, selected ? view?.effort : newEffort ?? pref<string>("models.effort"));

  const pickModel = (m: ModelEntry) => {
    if (selected) bridge.setModel(selected, m.ref, effortFor(m, effort)).catch(fail);
    else setNewModel(m.ref);
  };
  const pickEffort = (level: string) => {
    if (selected && model) bridge.setModel(selected, model.ref, level).catch(fail);
    else setNewEffort(level);
  };
  /** Adds a model to the favorites of the picker, or removes it. */
  const pin = (ref: string) => {
    const next = togglePin(memory, ref);
    setMemory(next);
    saveModelMemory(next);
  };

  return { model, effort, memory, pickModel, pickEffort, pin };
}
