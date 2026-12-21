// The typed bridge to `src-tauri`. Translates between the Rust `AppSnapshot` /
// `SendId` / `ReplyEntry` wire-faithful bridge and the frontend `DesktopState`
// & Promise-based `Bridge` interface.
//
// Outside Tauri (`window.__TAURI_INTERNALS__` absent) the bridge runs in
// Browser Preview Mode over the in-memory server of `mock.ts`.

import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { open } from "@tauri-apps/plugin-dialog";
import { invokeError } from "./invoke";
import { createMockBridge } from "./mock";
import type {
  Ask,
  Checkpoint,
  ContentBlock,
  Delivery,
  DesktopState,
  GitDiff,
  GitFile,
  InboxState,
  MenuId,
  Message,
  ModelInfo,
  OrganizeAction,
  ActiveServer,
  PairedPeer,
  PairedServer,
  PairLink,
  Project,
  Provider,
  ProviderLimit,
  RecordStatus,
  SearchHit,
  SendResult,
  ServerStatus,
  ServerTarget,
  SessionView,
  StartRequest,
  Thread,
  UiBlock,
  WorkspaceFacts,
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
  /** `effort` is one of the effort levels of the model, when it has levels. */
  setModel(session: string, model: string, effort?: string | null): Promise<void>;
  /** Sets modes of the session by key, as `{ permission: "auto" }`. */
  setMode(session: string, modes: Record<string, string>): Promise<void>;
  organizeSession(session: string, action: OrganizeAction): Promise<void>;
  searchSessions(query: string): Promise<SearchHit[]>;
  gitDiff(cwd: string, scope: "uncommitted" | "branch"): Promise<GitDiff>;
  gitCommit(cwd: string, message: string, paths: string[]): Promise<string>;
  gitPush(cwd: string): Promise<string>;
  checkpointsList(session: string): Promise<Checkpoint[]>;
  /** The diff from the checkpoint of `from` to that of `to`, or to the work tree. */
  checkpointsDiff(session: string, from: string, to?: string | null): Promise<{ diff: string; truncated: boolean }>;
  checkpointsRestore(session: string, turnId: string): Promise<void>;
  /** A link that pairs a client app named `name` (1 to 64 of a-z, 0-9, and `_`). */
  pairCreate(name: string): Promise<PairLink>;
  /** The peers paired with the server, by kind and name. */
  pairList(): Promise<PairedPeer[]>;
  /** Ends the pairing of a peer and closes its connection. */
  pairRevoke(kind: PairedPeer["kind"], name: string): Promise<void>;
  /**
   * Sends the op `op` with `params` as they are and gives its result object:
   * an op that the bridge has no method for, such as the op of a product
   * extension. Rejects with an `InvokeError`, which has the error code of the
   * server or of the extension.
   */
  invoke<T = Record<string, unknown>>(
    op: string,
    params?: Record<string, unknown>,
    opts?: { timeoutMs?: number },
  ): Promise<T>;
  /** As `invoke`, with no wait: gives the number of the send. */
  invokeOp(op: string, params?: Record<string, unknown>): Promise<number>;
  /** Pairs with the server of a `helyx-pair:1:` link or a `helyx://pair?link=` URL, and connects to it. */
  connectPair(link: string): Promise<PairedServer>;
  /** Connects to the local server or to a paired one, and keeps the choice. */
  selectServer(target: ServerTarget): Promise<void>;
  /** Forgets a paired server. When it was active, the app connects to the local server. */
  removePairedServer(name: string): Promise<void>;
  /** Writes a large paste to a file and gives back its path. */
  saveLargePaste(text: string): Promise<string>;
  openInFinder(path: string): Promise<void>;
  pickFolder(defaultPath?: string | null): Promise<string | null>;
  /** Keeps a folder as a project of this client, and gives back its project. */
  addProject(path: string): Promise<Project>;
  /** The native file picker, for attaching files to the composer. */
  pickFiles(): Promise<string[]>;
}

// ---------------------------------------------------------------------------
// Raw shapes emitted by `clients/desktop/src-tauri/src/state.rs`
// ---------------------------------------------------------------------------

export interface RawAppSnapshot {
  revision: number;
  dataDir: string;
  initialCwd: string | null;
  connection: string;
  hasRecords: boolean;
  followed: string | null;
  providers: RawProvider[];
  records: {
    session: string;
    project: string | null;
    title: string;
    cwd: string;
    model: string;
    prompt: string;
    activeAt: number;
    status: RecordStatus;
    parent?: { session: string; kind: string } | null;
    inbox: {
      pinned: boolean;
      snoozedUntil: number | null;
      settledAt: number | null;
      archivedAt: number | null;
      unread: boolean;
      state: InboxState;
    };
  }[];
  live: { id: string; cwd: string; model: string; running: boolean }[];
  saved: { id: string; cwd: string; model: string; mtime: number; prompt: string }[];
  worktrees: { path: string; branch: string | null; dirty: number }[];
  outcomes: { send: number; state: "pending" | "ok" | "failed"; reason: string | null }[];
  replies: RawReplyEntry[];
  session: {
    id: string;
    instanceId?: string | null;
    permissionMode?: string | null;
    interactionMode?: string | null;
    model: string;
    running: boolean;
    asks: { askId: string; callId: string; tool: string; request: UiBlock }[];
    messages: RawMessage[];
    partial: RawMessage | null;
    queue: { steers: number; followUps: number };
    usage: { contextTokens: number | null; contextWindow: number | null };
  } | null;
  /** Absent from a bridge that knows only the local server. */
  activeServer?: ActiveServer;
  pairedServers?: PairedServer[];
}

/** `modelInfo`, `name`, `billing`, and `limit` are optional: a server that does not send them still maps. */
export interface RawProvider {
  id: string;
  harness: boolean;
  available: boolean;
  models: string[];
  name?: string | null;
  billing?: string | null;
  limit?: ProviderLimit | null;
  modelInfo?: Record<string, RawModelInfo> | (RawModelInfo & { id: string })[] | null;
}

export interface RawModelInfo {
  name?: string | null;
  displayName?: string | null;
  billing?: string | null;
  contextWindow?: number | null;
  efforts?: string[] | null;
  effortLevels?: string[] | null;
  defaultEffort?: string | null;
  /** The model is of an earlier generation. A server that does not know sends nothing. */
  legacy?: boolean | null;
}

interface RawMessage {
  id: string;
  role: "user" | "assistant" | "tool_result";
  content: (
    | { type: "text"; text: string }
    | { type: "thinking"; text: string }
    | { type: "tool_call"; id: string; name: string; arguments: Record<string, unknown> }
  )[];
  toolCallId?: string | null;
  toolName?: string | null;
  isError?: boolean;
  uiBlocks?: UiBlock[];
}

export type RawReplyEntry = { send: number } & RawReply;
type RawReply =
  | { seq: number; kind: "git_diff"; diff: string; truncated: boolean; files: GitFile[] }
  | { seq: number; kind: "git_commit"; sha: string }
  | { seq: number; kind: "git_push"; output: string }
  | { seq: number; kind: "aside"; text: string }
  | { seq: number; kind: "handoff"; prompt: string; sourceSession: string }
  | { seq: number; kind: "sessions_search"; hits: SearchHit[] }
  | { seq: number; kind: "transcript"; text: string }
  | {
      seq: number;
      kind: "checkpoints_list";
      checkpoints: { turnId: string; refName: string; sha: string; createdAt: number }[];
    }
  | { seq: number; kind: "checkpoints_diff"; diff: string; truncated: boolean }
  | { seq: number; kind: "checkpoints_restore"; turnId: string }
  | { seq: number; kind: "pair_created"; link: string; expiresMs: number }
  | {
      seq: number;
      kind: "pair_list";
      peers: { kind: PairedPeer["kind"]; name: string; createdAt: number; connected: boolean }[];
    }
  | { seq: number; kind: "pair_revoked" }
  | { seq: number; kind: "custom"; op: string; result: Record<string, unknown> };

const MENU_MAP: Record<string, MenuId> = {
  "app.settings": "settings",
  "app.providers": "providers",
  "app.pair": "pairing",
  "file.new_thread": "new_thread",
  "file.new_worktree_thread": "new_worktree_thread",
  "file.open_project": "open_project",
  "edit.stash_draft": "stash",
  "edit.dictation": "voice",
  "edit.search_threads": "command_palette",
  "view.toggle_sidebar": "toggle_sidebar",
  "view.group_inbox": "group_inbox",
  "view.group_project": "group_projects",
  "view.diff_drawer": "diff_drawer",
  "view.files_drawer": "files_drawer",
  "view.checkpoints_drawer": "checkpoints_drawer",
  "view.appearance_system": "appearance_system",
  "view.appearance_dark": "appearance_dark",
  "view.appearance_light": "appearance_light",
  "thread.interrupt": "interrupt",
  "thread.aside": "side_chat",
  "thread.handoff": "handoff",
  "thread.mode_plan": "toggle_plan",
  "thread.mode_build": "toggle_plan",
  "thread.pin": "pin",
  "thread.settle": "settle",
  "thread.archive": "archive",
  "thread.mark_read": "mark_read",
  "git.checkpoints": "checkpoints_drawer",
  "help.shortcuts": "shortcuts",
};

export const OP_TIMEOUT_MARGIN_MS = 15_000;
const DEFAULT_WAIT_MS = 30_000;

/**
 * Wait timeouts for wire ops whose server deadline (`test/fixtures/wire/bounds.json`)
 * exceeds 15 s: `server_deadline + 15_000`, matching `invoke`'s `315_000`
 * (`300_000 + 15_000`) convention.
 */
export const OP_TIMEOUT_MS = {
  abort: 46_000 + OP_TIMEOUT_MARGIN_MS,
  stop: 77_000 + OP_TIMEOUT_MARGIN_MS,
  "worktrees.list": 30_000 + OP_TIMEOUT_MARGIN_MS,
  "worktrees.remove": 95_000 + OP_TIMEOUT_MARGIN_MS,
  "git.diff": 65_000 + OP_TIMEOUT_MARGIN_MS,
  "git.commit": 95_000 + OP_TIMEOUT_MARGIN_MS,
  "git.push": 80_000 + OP_TIMEOUT_MARGIN_MS,
  "checkpoints.list": 70_000 + OP_TIMEOUT_MARGIN_MS,
  "checkpoints.diff": 160_000 + OP_TIMEOUT_MARGIN_MS,
  "checkpoints.restore": 220_000 + OP_TIMEOUT_MARGIN_MS,
  "files.tree": 20_000 + OP_TIMEOUT_MARGIN_MS,
  "files.read": 20_000 + OP_TIMEOUT_MARGIN_MS,
  "voice.transcribe": 155_000 + OP_TIMEOUT_MARGIN_MS,
  "session.aside": 35_000 + OP_TIMEOUT_MARGIN_MS,
  "session.handoff": 35_000 + OP_TIMEOUT_MARGIN_MS,
} as const;

export function mapMenuId(raw: string): MenuId | null {
  return MENU_MAP[raw] ?? null;
}

function mapConnection(line: string, dataDir: string, remote: boolean): ServerStatus {
  const lower = line.toLowerCase();
  if (lower === "connected" || lower.startsWith("connected ")) {
    return { kind: "connected", remote: null };
  }
  if (lower.includes("connecting") && !lower.includes("reconnect")) {
    return { kind: "starting" };
  }
  if (lower.includes("reconnect") || lower.includes("waiting")) {
    return { kind: "reconnecting" };
  }
  return { kind: "error", reason: line, log_path: remote ? null : `${dataDir}/server.log` };
}

function mapMessage(m: RawMessage): Message {
  const content: ContentBlock[] = m.content.map((b) =>
    b.type === "thinking" ? { type: "thinking", thinking: b.text } : b,
  );
  return {
    id: m.id,
    role: m.role,
    content,
    tool_call_id: m.toolCallId ?? undefined,
    tool_name: m.toolName ?? undefined,
    is_error: m.isError,
    ui_blocks: m.uiBlocks && m.uiBlocks.length > 0 ? m.uiBlocks : undefined,
  };
}

function mapModelInfo(raw: RawProvider["modelInfo"]): Record<string, ModelInfo> | undefined {
  if (!raw) return undefined;
  const entries: [string, RawModelInfo][] = Array.isArray(raw) ? raw.map((m) => [m.id, m]) : Object.entries(raw);
  if (entries.length === 0) return undefined;
  const out: Record<string, ModelInfo> = {};
  for (const [id, info] of entries) {
    const efforts = info.effortLevels?.length ? info.effortLevels : info.efforts?.length ? info.efforts : undefined;
    out[id] = {
      name: info.displayName ?? info.name ?? undefined,
      context_window: info.contextWindow ?? undefined,
      efforts,
      default_effort: info.defaultEffort ?? undefined,
      // With no flag from the server, `lib/models.ts` decides from the model ids.
      ...(info.legacy == null ? {} : { legacy: Boolean(info.legacy) }),
    };
  }
  return out;
}

function mapProvider(p: RawProvider): Provider {
  const firstInfo = Array.isArray(p.modelInfo) ? p.modelInfo[0] : undefined;
  return {
    id: p.id,
    name: p.name ?? undefined,
    harness: p.harness,
    available: p.available,
    models: p.models,
    model_info: mapModelInfo(p.modelInfo),
    billing: p.billing ?? firstInfo?.billing ?? undefined,
    limit: p.limit ?? undefined,
  };
}

function sameJson(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a) && Array.isArray(b)) {
    return a.length === b.length && a.every((v, i) => sameJson(v, b[i]));
  }
  const ak = Object.keys(a as Record<string, unknown>);
  const bk = Object.keys(b as Record<string, unknown>);
  if (ak.length !== bk.length) return false;
  return ak.every(
    (k) =>
      Object.prototype.hasOwnProperty.call(b, k) &&
      sameJson((a as Record<string, unknown>)[k], (b as Record<string, unknown>)[k]),
  );
}

function sameRawMessage(a: RawMessage, b: RawMessage): boolean {
  if (
    a.id !== b.id ||
    a.role !== b.role ||
    a.toolCallId !== b.toolCallId ||
    a.toolName !== b.toolName ||
    a.isError !== b.isError ||
    a.content.length !== b.content.length ||
    (a.uiBlocks?.length ?? 0) !== (b.uiBlocks?.length ?? 0)
  ) {
    return false;
  }
  for (let i = 0; i < a.content.length; i++) {
    const x = a.content[i];
    const y = b.content[i];
    if (x.type !== y.type) return false;
    if (x.type === "tool_call" && y.type === "tool_call") {
      if (x.id !== y.id || x.name !== y.name || !sameJson(x.arguments, y.arguments)) return false;
    } else if (x.type !== "tool_call" && y.type !== "tool_call") {
      if (x.text !== y.text) return false;
    }
  }
  return !a.uiBlocks?.length || sameJson(a.uiBlocks, b.uiBlocks);
}

/** What the client keeps of its own, because the snapshot does not hold it. */
export interface ClientMemory {
  modes: Map<string, Record<string, string>>;
  efforts: Map<string, string>;
  /** The folders that the person added as projects. */
  folders: string[];
  /** The open turn of a session: the id of its first message, and when the client saw it start. */
  turns: Map<string, { key: string; started: number }>;
  durations: Map<string, Record<string, number>>;
  /** Cached mapped completed messages for the followed session to preserve object identity. */
  messages?: {
    session: string;
    instance: string | null;
    byId: Map<string, { raw: RawMessage; mapped: Message }>;
    list: Message[];
  };
}

export function createClientMemory(folders: string[] = []): ClientMemory {
  return { modes: new Map(), efforts: new Map(), folders, turns: new Map(), durations: new Map() };
}

// An attached thread may belong to a different client. Only a new start
// can use the product default. Older servers and replays omit the modes.
const NEW_THREAD_PERMISSION = "auto_accept_edits";

function folderName(path: string): string {
  const parts = path.replace(/\/+$/, "").split("/");
  return parts[parts.length - 1] || path;
}

/** Times the followed turn: the snapshot says only that it runs. */
export function observeTurn(raw: RawAppSnapshot, memory: ClientMemory, now: number): void {
  const s = raw.session;
  if (!s) return;
  const open = memory.turns.get(s.id);
  if (s.running && !open) {
    const first = [...s.messages].reverse().find((m) => m.role === "user");
    memory.turns.set(s.id, { key: first?.id ?? "", started: now });
  } else if (!s.running && open) {
    memory.turns.delete(s.id);
    if (open.key) memory.durations.set(s.id, { ...memory.durations.get(s.id), [open.key]: now - open.started });
  }
}

export function mapSnapshot(raw: RawAppSnapshot, memory: ClientMemory, now = Date.now()): DesktopState {
  const wtByPath = new Map(raw.worktrees.map((w) => [w.path, w]));
  const facts: Record<string, WorkspaceFacts> = {};
  const folders: Record<string, { path: string; git: boolean }> = {};
  const projects: Project[] = [];
  const addProject = (id: string, path: string) => {
    if (folders[id]) return;
    folders[id] = { path, git: true };
    projects.push({ id, name: folderName(id) });
  };
  const active = raw.activeServer ?? { kind: "local" };
  const isRemote = active.kind === "paired";
  if (!isRemote) {
    if (raw.initialCwd) addProject(raw.initialCwd, raw.initialCwd);
    for (const path of memory.folders) addProject(path, path);
  }

  const workspace = (session: string, cwd: string, hubProject: string | null): string | null => {
    if (!cwd) return hubProject;
    const wt = wtByPath.get(cwd);
    facts[session] = {
      cwd,
      branch: wt?.branch ?? null,
      worktree: Boolean(wt && (/(^|\/)\.?worktrees\//.test(wt.path) || wt.branch?.startsWith("helyx/"))),
      dirty: wt?.dirty ?? 0,
    };
    const id = hubProject ?? cwd;
    addProject(id, cwd);
    return id;
  };

  const threads: Thread[] = raw.hasRecords
    ? raw.records.map((r) => ({
        session: r.session,
        title: r.title || r.prompt || r.session,
        project: workspace(r.session, r.cwd, r.project),
        parent: r.parent ? { session: r.parent.session, kind: r.parent.kind === "child" ? "child" : "thread" } : null,
        model: r.model,
        status: r.status,
        active_at: r.activeAt,
        inbox: {
          pinned: r.inbox.pinned,
          snoozed_until: r.inbox.snoozedUntil,
          settled_at: r.inbox.settledAt,
          archived_at: r.inbox.archivedAt,
          state: r.inbox.state,
          unread: r.inbox.unread,
        },
      }))
    : [
        ...raw.live.map(
          (l): Thread => ({
            session: l.id,
            title: l.id,
            project: workspace(l.id, l.cwd, null),
            parent: null,
            model: l.model,
            status: l.running ? "running" : "idle",
            active_at: Math.floor(now / 1000),
            inbox: {
              pinned: false,
              snoozed_until: null,
              settled_at: null,
              archived_at: null,
              state: l.running ? "working" : "active",
              unread: false,
            },
          }),
        ),
        ...raw.saved
          .filter((s) => !raw.live.some((l) => l.id === s.id))
          .map(
            (s): Thread => ({
              session: s.id,
              title: s.prompt || s.id,
              project: workspace(s.id, s.cwd, null),
              parent: null,
              model: s.model,
              status: "stopped",
              active_at: s.mtime,
              inbox: {
                pinned: false,
                snoozed_until: null,
                settled_at: null,
                archived_at: null,
                state: "active",
                unread: false,
              },
            }),
          ),
      ];

  let followed: SessionView | null = null;
  if (raw.session) {
    const id = raw.session.id;
    const asks: Ask[] = raw.session.asks.map((a) => ({
      ask_id: a.askId,
      call_id: a.callId,
      tool: a.tool,
      request: a.request,
    }));
    const usage =
      raw.session.usage.contextTokens != null && raw.session.usage.contextWindow != null
        ? {
            context_tokens: raw.session.usage.contextTokens,
            context_window: raw.session.usage.contextWindow,
          }
        : null;
    const open = memory.turns.get(id);
    const instance = raw.session.instanceId ?? null;
    const prev =
      memory.messages && memory.messages.session === id && memory.messages.instance === instance
        ? memory.messages
        : null;
    const byId = new Map<string, { raw: RawMessage; mapped: Message }>();
    let sameList = prev !== null && prev.list.length === raw.session.messages.length;
    const mappedMessages = raw.session.messages.map((m, i) => {
      const hit = prev?.byId.get(m.id);
      const mapped = hit && sameRawMessage(hit.raw, m) ? hit.mapped : mapMessage(m);
      if (sameList && prev!.list[i] !== mapped) sameList = false;
      byId.set(m.id, { raw: m, mapped });
      return mapped;
    });
    const messages = sameList && prev ? prev.list : mappedMessages;
    memory.messages = { session: id, instance, byId, list: messages };
    followed = {
      session: id,
      messages,
      turn: raw.session.running
        ? {
            id: "active",
            partial: raw.session.partial ? mapMessage(raw.session.partial) : null,
            elapsed_ms: open ? Math.max(0, now - open.started) : 0,
          }
        : null,
      asks,
      queue: {
        steers: raw.session.queue.steers,
        follow_ups: raw.session.queue.followUps,
      },
      model: raw.session.model,
      effort: memory.efforts.get(id) ?? null,
      modes: {
        permission: raw.session.permissionMode ?? "Unknown",
        interaction: raw.session.interactionMode ?? "Unknown",
        ...memory.modes.get(id),
      },
      usage,
      durations: memory.durations.get(id) ?? {},
    };
  } else {
    memory.messages = undefined;
  }

  return {
    server: mapConnection(raw.connection, raw.dataDir, isRemote),
    active_server: active,
    paired_servers: raw.pairedServers ?? [],
    providers: raw.providers.map(mapProvider),
    projects,
    threads,
    followed,
    workspaces: { threads: facts, projects: folders, initial: isRemote ? null : raw.initialCwd },
  };
}

const FOLDERS_KEY = "helyx:folders";

function loadFolders(): string[] {
  try {
    const raw = JSON.parse(localStorage.getItem(FOLDERS_KEY) ?? "[]") as unknown;
    return Array.isArray(raw) ? raw.filter((p): p is string => typeof p === "string") : [];
  } catch {
    return [];
  }
}

export function isTauri(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

/** The bridge over the commands and the events of `src-tauri`. */
export function createTauriBridge(): Bridge {
  const memory = createClientMemory(loadFolders());
  let latestRaw: RawAppSnapshot | null = null;
  const replies = new Map<number, RawReplyEntry>();
  const waiters: Array<(raw: RawAppSnapshot) => void> = [];
  const handlers = new Set<(state: DesktopState) => void>();

  // Single shared `helyx:state` listener for both `onState` handlers and `waitFor`
  // waiters, so a state event never triggers duplicate `get_snapshot` IPCs.
  let listenerUsers = 0;
  let stateUnlisten: (() => void) | null = null;
  let stateListenPromise: Promise<void> | null = null;

  // Coalesce concurrent `get_snapshot` IPC calls: at most one in flight, and
  // re-fetch once if another refresh is requested while in flight.
  let inFlight: Promise<RawAppSnapshot> | null = null;
  let again = false;

  function acquireStateListener(): { release: () => void; ready: Promise<void> } {
    listenerUsers++;
    let ready: Promise<void>;
    if (stateUnlisten) {
      ready = Promise.resolve();
    } else if (stateListenPromise) {
      ready = stateListenPromise;
    } else {
      stateListenPromise = listen<number>("helyx:state", (event) => {
        if (handlers.size === 0 && waiters.length === 0) return;
        const rev = typeof event.payload === "number" ? event.payload : null;
        if (rev !== null && latestRaw !== null && rev <= latestRaw.revision) return;
        void refresh().catch(() => {
          // ignore transient snapshot read errors
        });
      }).then(
        (off) => {
          stateListenPromise = null;
          if (listenerUsers === 0) {
            off();
          } else {
            stateUnlisten = off;
          }
        },
        (err) => {
          stateListenPromise = null;
          throw err;
        },
      );
      ready = stateListenPromise;
    }
    let released = false;
    const release = () => {
      if (released) return;
      released = true;
      listenerUsers = Math.max(0, listenerUsers - 1);
      if (listenerUsers === 0 && stateUnlisten) {
        const off = stateUnlisten;
        stateUnlisten = null;
        off();
      }
    };
    return { release, ready };
  }

  function emitHandlers(raw: RawAppSnapshot): void {
    if (handlers.size === 0) return;
    const state = mapSnapshot(raw, memory);
    handlers.forEach((h) => h(state));
  }

  /** Sends the last snapshot again, after a change of the client memory. */
  function emitLocal(): void {
    if (!latestRaw) return;
    emitHandlers(latestRaw);
  }

  function applyRaw(raw: RawAppSnapshot): RawAppSnapshot {
    if (latestRaw !== null && raw.revision < latestRaw.revision) {
      return latestRaw;
    }
    const newer = latestRaw === null || raw.revision > latestRaw.revision;
    const switched = latestRaw && JSON.stringify(latestRaw.activeServer) !== JSON.stringify(raw.activeServer);
    if (switched) replies.clear();
    // A confirmed set_mode is local to the current subscription. Never
    // carry it over a reconnect, server switch or session restart.
    if (switched || latestRaw?.connection !== raw.connection ||
        latestRaw?.session?.id !== raw.session?.id ||
        latestRaw?.session?.instanceId !== raw.session?.instanceId ||
        latestRaw?.session?.permissionMode !== raw.session?.permissionMode ||
        latestRaw?.session?.interactionMode !== raw.session?.interactionMode) {
      memory.modes.clear();
    }
    // A snapshot can arrive before invoke returns its send id.
    for (const reply of raw.replies) {
      replies.set(reply.send, reply);
      if (replies.size > 64) replies.delete(replies.keys().next().value!);
    }
    latestRaw = raw;
    observeTurn(raw, memory, Date.now());

    for (const fn of waiters.splice(0)) fn(raw);
    if (newer) emitHandlers(raw);
    return raw;
  }

  function refresh(): Promise<RawAppSnapshot> {
    if (inFlight) {
      again = true;
      return inFlight;
    }
    const p = (async () => {
      try {
        let latest: RawAppSnapshot;
        do {
          again = false;
          latest = applyRaw(await invoke<RawAppSnapshot>("get_snapshot"));
        } while (again);
        return latest;
      } finally {
        again = false;
        inFlight = null;
      }
    })();
    inFlight = p;
    return p;
  }

  function waitFor<T>(
    check: (raw: RawAppSnapshot) => T | undefined,
    timeoutMs: number | null = DEFAULT_WAIT_MS,
  ): Promise<T> {
    if (latestRaw) {
      const immediate = check(latestRaw);
      if (immediate !== undefined) return Promise.resolve(immediate);
    }
    return new Promise<T>((resolve, reject) => {
      const { release, ready } = acquireStateListener();
      ready.catch(() => {});
      const timer =
        timeoutMs === null
          ? null
          : setTimeout(() => {
              const index = waiters.indexOf(onSnap);
              if (index !== -1) waiters.splice(index, 1);
              release();
              reject(new Error("Timed out waiting for server reply"));
            }, timeoutMs);
      const onSnap = (raw: RawAppSnapshot) => {
        const hit = check(raw);
        if (hit !== undefined) {
          if (timer !== null) clearTimeout(timer);
          release();
          resolve(hit);
        } else {
          waiters.push(onSnap);
        }
      };
      waiters.push(onSnap);
      void refresh().catch(() => {});
    });
  }

  async function waitOutcome(send: number, timeoutMs: number | null = DEFAULT_WAIT_MS): Promise<void> {
    const out = await waitFor((raw) => {
      const hit = raw.outcomes.find((o) => o.send === send && o.state !== "pending");
      if (hit) return hit;
      if (timeoutMs === null && raw.connection !== "connected") {
        return { send, state: "failed" as const, reason: "Connection closed" };
      }
      return undefined;
    }, timeoutMs);
    if (out.state === "failed") {
      throw new Error(out.reason ?? "Request failed");
    }
  }

  async function waitReply<K extends RawReplyEntry["kind"]>(
    send: number,
    kind: K,
    timeoutMs = DEFAULT_WAIT_MS,
  ): Promise<Extract<RawReplyEntry, { kind: K }>> {
    const res = await waitFor(
      (raw) => {
        const out = raw.outcomes.find((o) => o.send === send && o.state === "failed");
        if (out) return { err: out.reason ?? "Request failed" } as const;
        const rep = replies.get(send);
        if (rep?.kind === kind) return { ok: rep as Extract<RawReplyEntry, { kind: K }> } as const;
        return undefined;
      },
      timeoutMs,
    );
    replies.delete(send);
    if ("err" in res) throw new Error(res.err);
    return res.ok;
  }

  return {
    preview: false,
    getSnapshot: async () => mapSnapshot(await refresh(), memory),
    onState: async (handler) => {
      handlers.add(handler);
      const { release, ready } = acquireStateListener();
      try {
        await ready;
      } catch (err) {
        handlers.delete(handler);
        release();
        throw err;
      }
      return () => {
        handlers.delete(handler);
        release();
      };
    },
    onMenu: (handler) =>
      listen<string>("helyx:menu", (e) => {
        const mapped = mapMenuId(e.payload);
        if (mapped) handler(mapped);
      }),
    followSession: (session) => invoke("follow_session", { sessionId: session }),
    startSession: async (r) => {
      const before = latestRaw?.followed ?? null;
      const isRemote = latestRaw?.activeServer?.kind === "paired";
      // The server needs a folder for the hands. On a local server a request
      // with none falls back to `helyx code [dir]` or the data folder; on a
      // paired remote server local paths do not exist, so never send them.
      const cwd = r.cwd ?? (isRemote ? "" : latestRaw?.initialCwd ?? latestRaw?.dataDir ?? ".");
      if (isRemote && !cwd) {
        throw new Error("Choose a project on the remote server first.");
      }
      const send = await invoke<number>("start_session", {
        cwd,
        model: r.model || null,
        worktree: Boolean(r.worktree),
        base: r.worktree?.base ?? null,
        permissionMode: r.modes?.permission ?? NEW_THREAD_PERMISSION,
        interactionMode: r.modes?.interaction ?? null,
        prompt: r.prompt || null,
        ...(r.effort ? { effort: r.effort } : {}),
      });
      await waitOutcome(send, null);
      const next = await waitFor((raw) =>
        raw.followed && raw.followed !== before ? raw.followed : undefined,
      );
      if (r.effort) memory.efforts.set(next, r.effort);
      return { session: next };
    },
    resumeSession: async (session) => {
      const send = await invoke<number>("resume_session", { sessionId: session });
      await waitOutcome(send, null);
    },
    sendMessage: async (session, text, delivery) => {
      const send = await invoke<number>("send_message", {
        sessionId: session,
        text,
        kind: delivery,
      });
      if (delivery === "aside") {
        const rep = await waitReply(send, "aside", OP_TIMEOUT_MS["session.aside"]);
        return { kind: "aside", answer: rep.text };
      }
      if (delivery === "handoff") {
        const rep = await waitReply(send, "handoff", OP_TIMEOUT_MS["session.handoff"]);
        return { kind: "handoff", prompt: rep.prompt, source_session: rep.sourceSession };
      }
      await waitOutcome(send);
      return { kind: "queued" };
    },
    answerAsk: async (session, askId, answer) => {
      let payload = answer;
      if (payload == null) {
        const ask = latestRaw?.session?.asks.find((a) => a.askId === askId);
        payload =
          ask?.request.kind === "approval" ? { decision: "deny" } : { cancelled: true };
      }
      const send = await invoke<number>("answer_ask", {
        sessionId: session,
        askId,
        answer: payload,
      });
      await waitOutcome(send);
    },
    abortTurn: async (session) => {
      const send = await invoke<number>("abort_turn", { sessionId: session });
      await waitOutcome(send, OP_TIMEOUT_MS.abort);
    },
    setModel: async (session, model, effort) => {
      // `effort` goes only when it is set: a server that does not know it ignores it.
      const send = await invoke<number>("set_model", {
        sessionId: session,
        model,
        ...(effort ? { effort } : {}),
      });
      if (effort) memory.efforts.set(session, effort);
      else memory.efforts.delete(session);
      await waitOutcome(send);
      emitLocal();
    },
    setMode: async (session, modes) => {
      const before = latestRaw?.session;
      const send = await invoke<number>("set_mode", {
        sessionId: session,
        permissionMode: modes.permission ?? null,
        interactionMode: modes.interaction ?? null,
      });
      await waitOutcome(send);
      if (latestRaw?.session?.id === session && latestRaw.session.instanceId === before?.instanceId) {
        memory.modes.set(session, { ...memory.modes.get(session), ...modes });
        emitLocal();
      }
    },
    organizeSession: async (session, action) => {
      const send = await invoke<number>("organize_session", {
        sessionId: session,
        action: action.action,
        snoozedUntil: action.action === "snooze" ? action.until : null,
      });
      await waitOutcome(send);
    },
    searchSessions: async (query) => {
      const send = await invoke<number>("search_sessions", { query, limit: 25 });
      const rep = await waitReply(send, "sessions_search");
      return rep.hits;
    },
    gitDiff: async (cwd, scope) => {
      const send = await invoke<number>("git_diff", { cwd, scope, base: null });
      const rep = await waitReply(send, "git_diff", OP_TIMEOUT_MS["git.diff"]);
      return { diff: rep.diff, truncated: rep.truncated, files: rep.files };
    },
    gitCommit: async (cwd, message, paths) => {
      if (!paths.length) throw new Error("No files selected");
      const send = await invoke<number>("git_commit", { cwd, message, paths });
      const rep = await waitReply(send, "git_commit", OP_TIMEOUT_MS["git.commit"]);
      return rep.sha;
    },
    gitPush: async (cwd) => {
      const send = await invoke<number>("git_push", { cwd });
      const rep = await waitReply(send, "git_push", OP_TIMEOUT_MS["git.push"]);
      return rep.output;
    },
    checkpointsList: async (session) => {
      const send = await invoke<number>("checkpoints_list", { sessionId: session });
      const rep = await waitReply(send, "checkpoints_list", OP_TIMEOUT_MS["checkpoints.list"]);
      return rep.checkpoints.map((c): Checkpoint => ({
        turn_id: c.turnId,
        ref_name: c.refName,
        sha: c.sha,
        created_at: c.createdAt,
      }));
    },
    checkpointsDiff: async (session, from, to) => {
      const send = await invoke<number>("checkpoints_diff", {
        sessionId: session,
        from,
        to: to ?? null,
      });
      const rep = await waitReply(send, "checkpoints_diff", OP_TIMEOUT_MS["checkpoints.diff"]);
      return { diff: rep.diff, truncated: rep.truncated };
    },
    checkpointsRestore: async (session, turnId) => {
      const send = await invoke<number>("checkpoints_restore", {
        sessionId: session,
        turnId,
      });
      await waitReply(send, "checkpoints_restore", OP_TIMEOUT_MS["checkpoints.restore"]);
    },
    pairCreate: async (name) => {
      const send = await invoke<number>("pair_create", { name });
      const rep = await waitReply(send, "pair_created");
      return { link: rep.link, expires_ms: rep.expiresMs };
    },
    pairList: async () => {
      const send = await invoke<number>("pair_list");
      const rep = await waitReply(send, "pair_list");
      return rep.peers.map((p): PairedPeer => ({ kind: p.kind, name: p.name, created_at: p.createdAt, connected: p.connected }));
    },
    pairRevoke: async (kind, name) => {
      const send = await invoke<number>("pair_revoke", { kind, name });
      await waitReply(send, "pair_revoked");
    },
    invoke: async <T,>(
      op: string,
      params: Record<string, unknown> = {},
      opts?: { timeoutMs?: number },
    ) => {
      let send: number;
      try {
        const paramsJson = JSON.stringify(params);
        if (typeof paramsJson !== "string") throw new Error("params must be a JSON object");
        send = await invoke<number>("invoke_op", { op, paramsJson });
      } catch (refused) {
        // The bridge refused the name or the params: nothing went.
        throw invokeError(refused instanceof Error ? refused.message : String(refused));
      }
      try {
        return (await waitReply(send, "custom", opts?.timeoutMs ?? 315_000)).result as T;
      } catch (failed) {
        throw invokeError(failed instanceof Error ? failed.message : String(failed));
      }
    },
    invokeOp: async (op, params = {}) => {
      const paramsJson = JSON.stringify(params);
      if (typeof paramsJson !== "string") {
        throw new Error("params must be a JSON object");
      }
      return invoke<number>("invoke_op", { op, paramsJson });
    },
    connectPair: (link) => invoke<PairedServer>("connect_pair", { link }),
    selectServer: (target) =>
      invoke("select_server", { kind: target.kind, name: target.kind === "paired" ? target.name : null }),
    removePairedServer: (name) => invoke("remove_paired_server", { name }),
    saveLargePaste: async (text) => {
      const saved = await invoke<{ path: string; bytes: number; reference: string }>(
        "save_large_paste",
        { text },
      );
      return saved.path;
    },
    openInFinder: (path) => invoke("open_in_finder", { path }),
    pickFolder: async (defaultPath) => {
      const picked = await open({
        directory: true,
        multiple: false,
        defaultPath: defaultPath ?? undefined,
      });
      return typeof picked === "string" ? picked : null;
    },
    addProject: async (path) => {
      if (!memory.folders.includes(path)) {
        memory.folders.push(path);
        try {
          localStorage.setItem(FOLDERS_KEY, JSON.stringify(memory.folders));
        } catch {
          // The folder stays for this run of the app.
        }
      }
      emitLocal();
      return { id: path, name: folderName(path) };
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
