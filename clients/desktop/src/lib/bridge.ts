// The typed bridge to `src-tauri`. Each method is one Tauri command; Tauri v2
// maps the camelCase argument keys here to the snake_case parameters of the
// Rust command. The Rust side pushes the whole `DesktopState` on
// `helyx:state` after every change and a `MenuId` on `helyx:menu` for each
// native menu item.
//
// Outside Tauri (`window.__TAURI_INTERNALS__` absent) the bridge runs in
// Browser Preview Mode over the in-memory server of `mock.ts`.

import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { open } from "@tauri-apps/plugin-dialog";
import { createMockBridge } from "./mock";
import type {
  Checkpoint,
  Delivery,
  DesktopState,
  GitDiff,
  InteractionMode,
  MenuId,
  OrganizeAction,
  PermissionMode,
  SearchHit,
  SendResult,
  StartRequest,
} from "./types";

export type Unlisten = () => void;

export interface Bridge {
  /** True in Browser Preview Mode. */
  readonly preview: boolean;
  getSnapshot(): Promise<DesktopState>;
  onState(handler: (state: DesktopState) => void): Promise<Unlisten>;
  onMenu(handler: (id: MenuId) => void): Promise<Unlisten>;
  followSession(session: string): Promise<void>;
  startSession(request: StartRequest): Promise<{ session: string }>;
  resumeSession(session: string): Promise<void>;
  sendMessage(session: string, text: string, delivery: Delivery): Promise<SendResult>;
  /** `answer` null denies an approval or cancels a form or a secret. */
  answerAsk(session: string, askId: string, answer: unknown | null): Promise<void>;
  abortTurn(session: string): Promise<void>;
  setModel(session: string, model: string): Promise<void>;
  setMode(session: string, mode: { permissionMode?: PermissionMode; interactionMode?: InteractionMode }): Promise<void>;
  organizeSession(session: string, action: OrganizeAction): Promise<void>;
  searchSessions(query: string): Promise<SearchHit[]>;
  /** `uncommitted` or `branch`; the drawer reads `last_turn` from checkpoints. */
  gitDiff(cwd: string, scope: "uncommitted" | "branch"): Promise<GitDiff>;
  gitCommit(cwd: string, message: string): Promise<string>;
  gitPush(cwd: string): Promise<string>;
  checkpointsList(session: string): Promise<Checkpoint[]>;
  checkpointsDiff(session: string, turnId: string): Promise<{ diff: string; truncated: boolean }>;
  checkpointsRestore(session: string, turnId: string): Promise<void>;
  /** Writes a large paste to a file and gives back its path. */
  saveLargePaste(text: string): Promise<string>;
  openInFinder(path: string): Promise<void>;
  pickFolder(defaultPath?: string | null): Promise<string | null>;
  /** The native file picker, for attaching files to the composer. */
  pickFiles(): Promise<string[]>;
}

export function isTauri(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

function createTauriBridge(): Bridge {
  return {
    preview: false,
    getSnapshot: () => invoke<DesktopState>("get_snapshot"),
    onState: (handler) => listen<DesktopState>("helyx:state", (e) => handler(e.payload)),
    onMenu: (handler) => listen<MenuId>("helyx:menu", (e) => handler(e.payload)),
    followSession: (session) => invoke("follow_session", { session }),
    startSession: (r) =>
      invoke("start_session", {
        cwd: r.cwd,
        prompt: r.prompt,
        model: r.model,
        permissionMode: r.permissionMode,
        interactionMode: r.interactionMode,
        worktree: r.worktree,
      }),
    resumeSession: (session) => invoke("resume_session", { session }),
    sendMessage: (session, text, delivery) => invoke("send_message", { session, text, delivery }),
    answerAsk: (session, askId, answer) => invoke("answer_ask", { session, askId, answer }),
    abortTurn: (session) => invoke("abort_turn", { session }),
    setModel: (session, model) => invoke("set_model", { session, model }),
    setMode: (session, mode) =>
      invoke("set_mode", {
        session,
        permissionMode: mode.permissionMode ?? null,
        interactionMode: mode.interactionMode ?? null,
      }),
    organizeSession: (session, action) => invoke("organize_session", { session, action }),
    searchSessions: (query) => invoke("search_sessions", { query }),
    gitDiff: (cwd, scope) => invoke("git_diff", { cwd, scope }),
    gitCommit: (cwd, message) => invoke("git_commit", { cwd, message }),
    gitPush: (cwd) => invoke("git_push", { cwd }),
    checkpointsList: (session) => invoke("checkpoints_list", { session }),
    checkpointsDiff: (session, turnId) => invoke("checkpoints_diff", { session, turnId }),
    checkpointsRestore: (session, turnId) => invoke("checkpoints_restore", { session, turnId }),
    saveLargePaste: (text) => invoke("save_large_paste", { text }),
    openInFinder: (path) => invoke("open_in_finder", { path }),
    pickFolder: async (defaultPath) => {
      const picked = await open({ directory: true, multiple: false, defaultPath: defaultPath ?? undefined });
      return typeof picked === "string" ? picked : null;
    },
    pickFiles: async () => {
      const picked = await open({ multiple: true });
      return Array.isArray(picked) ? picked : picked ? [picked] : [];
    },
  };
}

export function createBridge(): Bridge {
  return isTauri() ? createTauriBridge() : createMockBridge();
}
