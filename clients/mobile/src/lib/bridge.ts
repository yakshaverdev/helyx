// The one seam between the app and a Helyx server. On a device build the
// `HelyxFfi` native module wraps the Rust client kit (`clients/rust/ffi`).
// When the module is not compiled in (Expo Go, a web preview, a unit test),
// the app falls back to the mock server driver of `mock.ts`, so every screen
// works at once.

import type {
  AskAnswer,
  DiffScope,
  InteractionMode,
  NewWorktree,
  OrganizeAction,
  PermissionMode,
  Route,
  Snapshot,
  StartRequest,
  Transcribe,
} from "./types";

/**
 * The operations of one connection. Each method that sends an operation
 * gives the number of the send; its outcome comes in a later snapshot. A
 * method that refuses its input rejects, and nothing goes on the wire.
 */
export interface Bridge {
  readonly kind: "native" | "mock";
  connectLocal(address: string, port: number, token: string, fallbacks: Route[]): Promise<void>;
  /** Pairs with the server of a link; resolves to the pairing name that `connectPaired` takes. */
  connectPair(link: string, fallbacks: Route[]): Promise<string>;
  connectPaired(name: string, fallbacks: Route[]): Promise<void>;
  disconnect(): Promise<void>;
  /** Drops the saved state of a pairing from the keychain. */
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
  /**
   * Sends the op `op` with `paramsJson`, the JSON text of an object, as it
   * is: an op with no method of its own, such as the op of a product
   * extension. Its result comes once as the `custom` reply of the send, and
   * its error as the outcome of the send, `<code>: <text>`.
   */
  invokeOp(op: string, paramsJson: string): Promise<number>;
  becameActive(): Promise<void>;
  /** Calls `listener` with each snapshot; gives the function that stops it. */
  addSnapshotListener(listener: (snapshot: Snapshot) => void): () => void;
}

/** Starts the session of a New thread request. A field that no product set takes its default. */
export function startSessionFrom(bridge: Bridge, request: StartRequest): Promise<number> {
  return bridge.startSessionWith(request.cwd, request.model, request.worktree ?? null, request.permission ?? "supervised", request.effort);
}

/** The native module, or the mock driver when the module is not there. */
export function resolveBridge(native: Bridge | null, mock: () => Bridge): Bridge {
  return native ?? mock();
}
