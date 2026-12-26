// The preferences of Helyx Code on the phone: the permission mode and the
// worktree default of a new thread, and the mode that the phone last set for
// each session (the snapshot does not carry it). A new thread never starts
// silently in Full access.

import { useSyncExternalStore } from "react";
import { secureStorage } from "../../../../clients/mobile/src/lib/secureStorage";
import type { PermissionMode } from "../../../../clients/mobile/src/lib/types";

export interface CodePrefs {
  permission: PermissionMode;
  worktree: boolean;
}

const KEY = "helyx.code.prefs";
const DEFAULT_PREFS: CodePrefs = { permission: "autoAcceptEdits", worktree: true };
let prefs: CodePrefs = { permission: "supervised", worktree: true };
const modes = new Map<string, PermissionMode>();
const listeners = new Set<() => void>();
let version = 0;

const notify = () => {
  version++;
  listeners.forEach((l) => l());
};

export async function loadPrefs(): Promise<void> {
  try {
    const saved = await secureStorage.get(KEY);
    if (saved === null) {
      prefs = DEFAULT_PREFS;
    } else {
      const raw = JSON.parse(saved) as Partial<CodePrefs> | null;
      prefs = {
        permission: resolveMode(raw?.permission).id,
        worktree: typeof raw?.worktree === "boolean" ? raw.worktree : true,
      };
    }
  } catch {
    // A damaged or unreadable preference is not consent to edit.
    prefs = { permission: "supervised", worktree: true };
  }
  notify();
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

/** A missing or unrecognized selection must never grant automatic edits. */
export function resolveMode(value: unknown) {
  return MODES.find((mode) => mode.id === value) ?? MODES[0];
}

export const modeLabel = (mode: PermissionMode) => MODES.find((m) => m.id === mode)?.label ?? mode;
