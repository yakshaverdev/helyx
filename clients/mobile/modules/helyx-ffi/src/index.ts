// The typed JS face of the `HelyxFfi` native module: the methods of the
// UniFFI `Connection` of `clients/rust/ffi`, one connection at a time, and
// its snapshots as an event. The Swift and Kotlin modules encode each
// snapshot with camelCase fields and tagged enums (`src/lib/types.ts`).

import { requireOptionalNativeModule, type EventSubscription } from "expo-modules-core";
import type { Bridge } from "../../../src/lib/bridge";
import type {
  AskAnswer,
  DiffScope,
  InteractionMode,
  NewWorktree,
  OrganizeAction,
  PermissionMode,
  Route,
  Snapshot,
  Transcribe,
} from "../../../src/lib/types";

type Events = { onSnapshot: (snapshot: Snapshot) => void };

/** The functions that `HelyxFfiModule.swift` and `HelyxFfiModule.kt` define. */
export interface HelyxFfiNative {
  connectLocal(address: string, port: number, token: string, fallbacks: Route[]): Promise<void>;
  connectPair(link: string, fallbacks: Route[]): Promise<string>;
  connectPaired(name: string, fallbacks: Route[]): Promise<void>;
  disconnect(): Promise<void>;
  forgetPairing(name: string): Promise<void>;
  pairingName(link: string): Promise<string>;
  follow(session: string): Promise<void>;
  liveSessions(): Promise<void>;
  savedSessions(after: string | null): Promise<void>;
  startSession(cwd: string | null): Promise<number>;
  startSessionWith(cwd: string | null, model: string | null, worktree: NewWorktree | null, permission: PermissionMode, effort: string | null): Promise<number>;
  resumeSession(id: string): Promise<number>;
  resumeFolder(cwd: string): Promise<number>;
  prompt(session: string, text: string): Promise<number>;
  steer(session: string, text: string): Promise<number>;
  followUp(session: string, text: string): Promise<number>;
  abort(session: string): Promise<number>;
  stop(session: string): Promise<number>;
  setModel(session: string, model: string): Promise<number>;
  setModelWithEffort(session: string, model: string, effort: string | null): Promise<number>;
  setMode(session: string, permission: PermissionMode | null, interaction: InteractionMode | null): Promise<number>;
  compact(session: string, text: string): Promise<number>;
  answer(session: string, askId: string, answer: AskAnswer): Promise<number>;
  organizeSession(session: string, action: OrganizeAction): Promise<number>;
  listProviders(): Promise<number>;
  listWorktrees(cwd: string): Promise<void>;
  removeWorktree(path: string, force: boolean): Promise<number>;
  gitDiff(cwd: string, scope: DiffScope, base: string | null): Promise<number>;
  gitCommit(cwd: string, message: string, paths: string[] | null): Promise<number>;
  gitPush(cwd: string): Promise<number>;
  searchSessions(query: string, cwd: string | null, limit: number | null): Promise<number>;
  aside(session: string, text: string, model: string | null): Promise<number>;
  handoff(session: string, goal: string | null, model: string | null): Promise<number>;
  checkpointsList(session: string): Promise<number>;
  checkpointsDiff(session: string, from: string, to: string | null): Promise<number>;
  checkpointsRestore(session: string, turnId: string): Promise<number>;
  pushRegister(device: string, token: string, platform: string): Promise<number>;
  pushUnregister(device: string): Promise<number>;
  mobileManifest(platform: string): Promise<number>;
  mobileHealth(version: string, status: string): Promise<number>;
  voiceTranscribe(audioBase64: string, options: Transcribe): Promise<number>;
  invokeOp(op: string, paramsJson: string): Promise<number>;
  becameActive(): Promise<void>;
  hasOtaCodeSigning(): boolean;
  addListener<E extends keyof Events>(event: E, listener: Events[E]): EventSubscription;
}

/** The native module, or null when the app runs without it (Expo Go, web). */
export const HelyxFfi = requireOptionalNativeModule<HelyxFfiNative>("HelyxFfi");

export function addSnapshotListener(listener: (snapshot: Snapshot) => void): EventSubscription | null {
  return HelyxFfi?.addListener("onSnapshot", listener) ?? null;
}

/** True when the native binary embeds an Expo code-signing certificate. */
export function hasOtaCodeSigning(): boolean {
  return HelyxFfi?.hasOtaCodeSigning?.() ?? false;
}

/** The bridge of the native module, or null when it is not compiled in. */
export function nativeBridge(): Bridge | null {
  const m = HelyxFfi;
  if (!m) return null;
  return {
    kind: "native",
    connectLocal: (...a) => m.connectLocal(...a),
    connectPair: (...a) => m.connectPair(...a),
    connectPaired: (...a) => m.connectPaired(...a),
    disconnect: () => m.disconnect(),
    forgetPairing: (...a) => m.forgetPairing(...a),
    pairingName: (...a) => m.pairingName(...a),
    follow: (...a) => m.follow(...a),
    liveSessions: () => m.liveSessions(),
    savedSessions: (...a) => m.savedSessions(...a),
    startSession: (...a) => m.startSession(...a),
    startSessionWith: (...a) => m.startSessionWith(...a),
    resumeSession: (...a) => m.resumeSession(...a),
    resumeFolder: (...a) => m.resumeFolder(...a),
    prompt: (...a) => m.prompt(...a),
    steer: (...a) => m.steer(...a),
    followUp: (...a) => m.followUp(...a),
    abort: (...a) => m.abort(...a),
    stop: (...a) => m.stop(...a),
    setModel: (...a) => m.setModel(...a),
    setModelWithEffort: (...a) => m.setModelWithEffort(...a),
    setMode: (...a) => m.setMode(...a),
    compact: (...a) => m.compact(...a),
    answer: (...a) => m.answer(...a),
    organizeSession: (...a) => m.organizeSession(...a),
    listProviders: () => m.listProviders(),
    listWorktrees: (...a) => m.listWorktrees(...a),
    removeWorktree: (...a) => m.removeWorktree(...a),
    gitDiff: (...a) => m.gitDiff(...a),
    gitCommit: (...a) => m.gitCommit(...a),
    gitPush: (...a) => m.gitPush(...a),
    searchSessions: (...a) => m.searchSessions(...a),
    aside: (...a) => m.aside(...a),
    handoff: (...a) => m.handoff(...a),
    checkpointsList: (...a) => m.checkpointsList(...a),
    checkpointsDiff: (...a) => m.checkpointsDiff(...a),
    checkpointsRestore: (...a) => m.checkpointsRestore(...a),
    pushRegister: (...a) => m.pushRegister(...a),
    pushUnregister: (...a) => m.pushUnregister(...a),
    mobileManifest: (...a) => m.mobileManifest(...a),
    mobileHealth: (...a) => m.mobileHealth(...a),
    voiceTranscribe: (...a) => m.voiceTranscribe(...a),
    invokeOp: (op, paramsJson) =>
      typeof m.invokeOp === "function"
        ? m.invokeOp(op, paramsJson)
        : Promise.reject(new Error("this native build does not support invokeOp")),
    becameActive: () => m.becameActive(),
    addSnapshotListener: (listener) => {
      const sub = m.addListener("onSnapshot", listener);
      return () => sub.remove();
    },
  };
}
