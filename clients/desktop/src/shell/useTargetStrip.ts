// The target strip: the values that a new thread starts with, and the modes
// of the open thread. On the new-thread stage the frame holds the values; in
// a thread the server holds the modes.

import { useEffect, useMemo, useState } from "react";
import type { Bridge } from "../lib/bridge";
import type { DesktopState, SessionView } from "../lib/types";
import { currentOption, initialStripValues, modesAt, stripModes, type Registry } from "./regions";

interface Input {
  bridge: Bridge;
  registry: Registry;
  state: DesktopState;
  pref: <T>(key: string) => T;
  selected: string | null;
  view: SessionView | null;
  fail: (e: unknown) => void;
}

export function useTargetStrip({ bridge, registry, state, pref, selected, view, fail }: Input) {
  const [strip, setStrip] = useState<Record<string, string> | null>(null);

  const ctx = useMemo(() => ({ state, pref }), [state, pref]);
  // The first frame shows the initial values. After it, the state holds them, so a new snapshot does not change a choice.
  const initial = useMemo(() => initialStripValues(registry, ctx), [registry, ctx]);
  useEffect(() => {
    if (strip === null) setStrip(initial);
  }, [strip, initial]);
  const values = strip ?? initial;
  const modes: Record<string, string> = selected ? view?.modes ?? {} : Object.fromEntries(stripModes(registry).flatMap((m) => (values[m.key] ? [[m.key, values[m.key]]] : [])));

  const setValue = (key: string, value: string) => setStrip((s) => ({ ...(s ?? initial), [key]: value }));
  const setMode = (key: string, value: string) => {
    if (selected) bridge.setMode(selected, { [key]: value }).catch(fail);
    else setValue(key, value);
  };
  /** The mode that ⇧Tab cycles, when the thread has it. */
  const cycling = stripModes(registry).find((m) => m.cycle && modes[m.key] !== undefined);
  const cycleMode = () => {
    if (!cycling) return;
    const at = cycling.options.findIndex((o) => o.id === modes[cycling.key]);
    setMode(cycling.key, cycling.options[(at + 1) % cycling.options.length].id);
  };
  /** The values of a new thread again, with `given` over the initial ones. */
  const reset = (given?: Record<string, string>) => setStrip(initialStripValues(registry, ctx, { ...given }));

  // A mode in the foot of the model popover is not in view. At an elevated value, it also shows in the bar of the composer.
  const footModes = modesAt(registry, "foot", modes);
  const elevated = footModes.flatMap((mode) => {
    const option = currentOption(mode, modes);
    return option?.elevated ? [{ key: mode.key, label: option.label, detail: option.detail }] : [];
  });

  return { ctx, values, modes, setValue, setMode, canCycle: !!cycling, cycleMode, reset, footModes, elevated };
}
