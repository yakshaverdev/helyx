// The preferences of Helyx Code on the phone: the permission mode and the
// worktree default of a new thread, and the mode that the phone last set for
// each session (the snapshot does not carry it). A new thread never starts
// silently in Full access.

import { useSyncExternalStore } from "react";
import { secureStorage } from "../../lib/secureStorage";
import type { PermissionMode } from "../../lib/types";

export interface CodePrefs {
  permission: PermissionMode;
  worktree: boolean;
}

const KEY = "helyx.code.prefs";
let prefs: CodePrefs = { permission: "autoAcceptEdits", worktree: true };
const modes = new Map<string, PermissionMode>();
const listeners = new Set<() => void>();
let version = 0;

const notify = () => {
  version++;
  listeners.forEach((l) => l());
};

export async function loadPrefs(): Promise<void> {
  try {
    const raw = JSON.parse((await secureStorage.get(KEY)) ?? "null") as Partial<CodePrefs> | null;
    if (raw) prefs = { ...prefs, ...raw };
    notify();
  } catch {
    // A damaged value keeps the safe defaults.
  }
}

export function getPrefs(): CodePrefs {
  return prefs;
}

export function setPrefs(patch: Partial<CodePrefs>): void {
  prefs = { ...prefs, ...patch };
  notify();
  void secureStorage.set(KEY, JSON.stringify(prefs)).catch(() => {});
}

export function modeOf(session: string): PermissionMode | null {
  return modes.get(session) ?? null;
}

export function rememberMode(session: string, mode: PermissionMode): void {
  modes.set(session, mode);
  notify();
}

/** Draws again when a preference or a mode changes. */
export function usePrefsVersion(): number {
  return useSyncExternalStore(
    (l) => {
      listeners.add(l);
      return () => listeners.delete(l);
    },
    () => version,
  );
}

export const MODES: { id: PermissionMode; label: string; detail: string; elevated: boolean }[] = [
  { id: "supervised", label: "Supervised", detail: "Asks before each tool that changes anything.", elevated: false },
  { id: "autoAcceptEdits", label: "Auto-accept edits", detail: "Takes file edits without asking.", elevated: true },
  { id: "auto", label: "Auto", detail: "Lets the harness decide when to ask.", elevated: true },
  { id: "fullAccess", label: "Full access", detail: "Asks nothing. Use it only in a worktree you can throw away.", elevated: true },
];

export const modeLabel = (mode: PermissionMode) => MODES.find((m) => m.id === mode)?.label ?? mode;
