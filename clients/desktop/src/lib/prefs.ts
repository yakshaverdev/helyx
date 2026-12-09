import type { PermissionMode } from "./types";
import { DEFAULT_PERMISSION_MODE } from "./providers";

/** The client preferences of Settings, kept in local storage. */
export interface Prefs {
  appearance: "system" | "dark" | "light";
  grouping: "inbox" | "projects";
  notifyOnApproval: boolean;
  notifyOnFinish: boolean;
  defaultModel: string | null;
  utilityModel: string | null;
  defaultPermission: PermissionMode;
  worktreeBase: string;
  branchPrefix: string;
  cleanupOnSettle: boolean;
  dictationMode: "auto" | "hold" | "toggle";
  sttBackend: "local" | "cloud";
  language: string;
  dictionary: string;
  cleanupTranscript: boolean;
  ttsVoice: string;
}

export const DEFAULT_PREFS: Prefs = {
  appearance: "system",
  grouping: "inbox",
  notifyOnApproval: true,
  notifyOnFinish: false,
  defaultModel: null,
  utilityModel: null,
  defaultPermission: DEFAULT_PERMISSION_MODE,
  worktreeBase: "main",
  branchPrefix: "helyx/",
  cleanupOnSettle: true,
  dictationMode: "auto",
  sttBackend: "local",
  language: "auto",
  dictionary: "",
  cleanupTranscript: true,
  ttsVoice: "system",
};

const KEY = "helyx-code:prefs";

export function loadPrefs(): Prefs {
  try {
    const raw = localStorage.getItem(KEY);
    return raw ? { ...DEFAULT_PREFS, ...(JSON.parse(raw) as Partial<Prefs>) } : DEFAULT_PREFS;
  } catch {
    return DEFAULT_PREFS;
  }
}

export function savePrefs(prefs: Prefs): void {
  try {
    localStorage.setItem(KEY, JSON.stringify(prefs));
  } catch {
    // Storage is a convenience; the app works without it.
  }
}
