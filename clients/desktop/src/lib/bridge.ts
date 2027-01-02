// Desktop bridge over `clients/shared/wire/` (`WireClient` + thin `Tunnel`).
// Both the Tauri v2 desktop app (over Tauri `Channel<TunnelEvent>`) and
// browser preview / tests (`mock.ts` over `FakeTunnel`) run the same
// `createWireBridge` protocol implementation.

import { Channel, invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { open } from "@tauri-apps/plugin-dialog";
import { normalizeDiffBlock } from "../../../shared/diff";
import { providerBilling } from "../../../shared/models";
import {
  DEADLINES_MS,
  HIDDEN_PROVIDER,
  STREAM_OPS,
  WireClient,
  WireError,
  deadlineMs,
  isPlainObject,
  type JsonObject,
  type KnownOp,
  type LiveSession,
  type SavedSession,
  type SessionFoldState,
  type Tunnel,
  type TunnelEvent,
  type TunnelStatus,
  type WireClientSnapshot,
  type WireMessage,
  type WireProvider,
  type WireReply,
} from "../../../shared/wire";
import { invokeError } from "./invoke";
import { createMockBridge } from "./mock";
import type {
  ActiveServer,
  Ask,
  ContentBlock,
  Delivery,
  DesktopState,
  MenuId,
  Message,
  ModelInfo,
  OrganizeAction,
  PairLink,
  PairedPeer,
  PairedServer,
  Project,
  Provider,
  SearchHit,
  SendResult,
  ServerStatus,
  ServerTarget,
  SessionView,
  StartRequest,
  Thread,
  ToolProgress,
  UiBlock,
} from "./types";

export type Unlisten = () => void;

export interface HostInfo {
  dataDir: string;
  initialCwd: string | null;
  activeServer: ActiveServer;
  pairedServers: PairedServer[];
  safeBoot?: boolean;
}

export interface HostAdapter {
  readonly preview: boolean;
  getHostInfo(): Promise<HostInfo>;
  onHostInfo?(handler: (info: HostInfo) => void): Promise<Unlisten> | Unlisten;
  onMenu(handler: (id: MenuId) => void): Promise<Unlisten>;
  connectPair(link: string): Promise<PairedServer>;
  selectServer(target: ServerTarget): Promise<void>;
  removePairedServer(name: string): Promise<void>;
  saveLargePaste(text: string): Promise<string>;
  openInFinder(path: string): Promise<void>;
  openExternalUrl?(url: string): Promise<void>;
  pickFolder(defaultPath?: string | null): Promise<string | null>;
  pickFiles(): Promise<string[]>;
}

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
  /** Opens a validated external `https:`, `http:`, or `mailto:` URL in the OS handler. */
  openExternalUrl?(url: string): Promise<void>;
  pickFolder(defaultPath?: string | null): Promise<string | null>;
  /** Keeps a folder as a project of this client, and gives back its project. */
  addProject(path: string): Promise<Project>;
  /** The native file picker, for attaching files to the composer. */
  pickFiles(): Promise<string[]>;
}

const MENU_MAP: Record<string, MenuId> = {
  "app.settings": "settings",
  "app.providers": "providers",
  "app.pair": "pairing",
  "app.restore": "restore",
  "file.new_thread": "new_thread",
  "file.open_project": "open_project",
  "file.attach": "attach",
  "edit.stash_draft": "stash",
  "edit.search_threads": "command_palette",
  "view.toggle_sidebar": "toggle_sidebar",
  "view.group_inbox": "group_inbox",
  "view.group_project": "group_projects",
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
  "help.shortcuts": "shortcuts",
};

export const OP_TIMEOUT_MARGIN_MS = 15_000;

/** Wait timeouts for wire ops whose server deadline exceeds 15 s (`bounds.json` + 15 s margin). */
export const OP_TIMEOUT_MS = {
  abort: DEADLINES_MS.abort + OP_TIMEOUT_MARGIN_MS,
  stop: DEADLINES_MS.stop + OP_TIMEOUT_MARGIN_MS,
  "session.aside": DEADLINES_MS["session.aside"] + OP_TIMEOUT_MARGIN_MS,
  "session.handoff": DEADLINES_MS["session.handoff"] + OP_TIMEOUT_MARGIN_MS,
} as const;

const NEW_THREAD_PERMISSION = "auto_accept_edits";
const FOLDERS_KEY = "helyx:folders";
const CUSTOM_OP_RE = /^[A-Za-z0-9._-]{1,128}$/;

function normalizeInteractionMode(mode: string): string {
  return mode === "build" ? "default" : mode;
}

function sameActiveServer(a: ActiveServer, b: ActiveServer): boolean {
  if (a.kind !== b.kind) return false;
  if (a.kind === "local") return true;
  return b.kind === "paired" && a.name === b.name && a.address === b.address && (a.pin ?? "") === (b.pin ?? "");
}

/** Normalizes `[ipv6]:port` and `ipv6:port` into one canonical string for comparison. */
function normalizeRemoteAddr(addr: string): string {
  return addr.replace(/^\[([^\]]+)\]:(\d+)$/, "$1:$2");
}

export function mapMenuId(raw: string): MenuId | null {
  return MENU_MAP[raw] ?? null;
}

/** Client-local memory not owned by the wire protocol. */
export interface ClientMemory {
  modes: Map<string, Record<string, string>>;
  efforts: Map<string, string>;
  folders: string[];
  turns: Map<string, { key: string; started: number }>;
  durations: Map<string, Record<string, number>>;
  messages?: {
    session: string;
    instance: string | null;
    byId: Map<string, { raw: WireMessage; mapped: Message }>;
    list: Message[];
  };
}

export function createClientMemory(folders: string[] = []): ClientMemory {
  return { modes: new Map(), efforts: new Map(), folders, turns: new Map(), durations: new Map() };
}

export interface WireBridgeViewInput {
  wire: WireClientSnapshot;
  host: HostInfo;
  hasRecords: boolean;
  providers: readonly WireProvider[];
  live: readonly LiveSession[];
  saved: readonly SavedSession[];
  followedId: string | null;
}

function folderName(path: string): string {
  const parts = path.replace(/\/+$/, "").split("/");
  return parts[parts.length - 1] || path;
}

function mapTunnelStatus(status: TunnelStatus, dataDir: string, isRemote: boolean): ServerStatus {
  switch (status.kind) {
    case "starting":
      return { kind: "starting" };
    case "connected":
      return {
        kind: "connected",
        remote: status.remote,
        ...(status.pin ? { pin: status.pin } : {}),
        ...(status.extensions.length > 0 ? { extensions: status.extensions } : {}),
      };
    case "reconnecting":
      return { kind: "reconnecting" };
    case "refused":
      return {
        kind: "error",
        reason: `the server speaks protocol ${status.server_protocol}: update the app`,
        log_path: isRemote ? null : `${dataDir}/server.log`,
      };
    case "closed":
      return {
        kind: "error",
        reason: status.code ? `connection closed (${status.code})` : "the connection ended",
        log_path: isRemote ? null : `${dataDir}/server.log`,
      };
    case "error":
      return {
        kind: "error",
        reason: status.reason,
        log_path: status.log_path !== undefined ? status.log_path : isRemote ? null : `${dataDir}/server.log`,
      };
  }
}

function mapUiBlock(raw: JsonObject): UiBlock {
  if (raw.kind === "diff") {
    return normalizeDiffBlock(raw);
  }
  return raw as unknown as UiBlock;
}

function mapWireMessage(m: WireMessage): Message {
  const content: ContentBlock[] = [];
  for (const b of m.content) {
    if (
      b.type === "text" ||
      b.type === "thinking" ||
      b.type === "tool_call" ||
      b.type === "data" ||
      b.type === "image" ||
      b.type === "file_ref"
    ) {
      content.push(b);
    } else {
      content.push({ type: "text", text: `[${b.kind}]` });
    }
  }
  return {
    id: m.id,
    role: m.role,
    content,
    tool_call_id: m.tool_call_id ?? undefined,
    tool_name: m.tool_name ?? undefined,
    is_error: m.is_error || undefined,
    ui_blocks: m.ui_blocks.length > 0 ? m.ui_blocks.map(mapUiBlock) : undefined,
  };
}

function mapProvider(p: WireProvider): Provider {
  const billingByModel = new Map<string, string>();
  let modelInfo: Record<string, ModelInfo> | undefined;
  if (p.model_info.length > 0) {
    modelInfo = {};
    for (const info of p.model_info) {
      billingByModel.set(info.id, info.billing);
      modelInfo[info.id] = {
        name: info.display_name,
        context_window: info.context_window ?? undefined,
        efforts: info.effort_levels.length > 0 ? info.effort_levels : undefined,
        default_effort: info.default_effort ?? undefined,
        legacy: info.legacy,
      };
    }
  }
  const billing =
    billingByModel.size > 0
      ? providerBilling(p.models, (m) => billingByModel.get(m), p.harness)
      : undefined;
  return {
    id: p.id,
    harness: p.harness,
    available: p.available,
    models: p.models,
    model_info: modelInfo,
    billing,
    ...(p.reason ? { reason: p.reason } : {}),
  };
}

/** Tracks start/end timing of the followed turn in `memory`. */
export function observeWireTurn(sessionId: string | null, state: SessionFoldState | null, memory: ClientMemory, now: number): void {
  if (!sessionId || !state) return;
  const open = memory.turns.get(sessionId);
  if (state.running && !open) {
    const first = [...state.messages].reverse().find((m) => m.role === "user");
    memory.turns.set(sessionId, { key: first?.id ?? "", started: now });
  } else if (!state.running && open) {
    memory.turns.delete(sessionId);
    if (open.key) {
      memory.durations.set(sessionId, { ...memory.durations.get(sessionId), [open.key]: now - open.started });
    }
  }
}

/** Pure projection from `WireClient` + host metadata into Desktop's `DesktopState`. */
export function mapWireState(input: WireBridgeViewInput, memory: ClientMemory, now = Date.now()): DesktopState {
  const { wire, host, hasRecords, providers, live, saved, followedId } = input;
  const folders: Record<string, string> = {};
  const projects: Project[] = [];
  const addProject = (id: string, path: string) => {
    if (folders[id]) return;
    folders[id] = path;
    projects.push({ id, name: folderName(id) });
  };

  const active = host.activeServer;
  const isRemote =
    active.kind === "paired" || (wire.status.kind === "connected" && wire.status.remote !== null);
  if (!isRemote) {
    if (host.initialCwd) addProject(host.initialCwd, host.initialCwd);
    for (const path of memory.folders) addProject(path, path);
  }

  const projectOf = (cwd: string | null, hubProject: string | null): string | null => {
    if (!cwd) return hubProject;
    const id = hubProject ?? cwd;
    addProject(id, cwd);
    return id;
  };

  const threads: Thread[] = hasRecords
    ? wire.records.rows.map((r) => ({
        session: r.session,
        title: r.title || r.prompt || r.session,
        project: projectOf(r.cwd, r.project),
        cwd: r.cwd,
        parent: r.parent ? { session: r.parent.session, kind: r.parent.kind } : null,
        model: r.model,
        status: r.status,
        active_at: r.active_at,
        inbox: {
          pinned: r.inbox.pinned,
          snoozed_until: r.inbox.snoozed_until,
          settled_at: r.inbox.settled_at,
          archived_at: r.inbox.archived_at,
          state: r.inbox.state,
          unread: r.inbox.unread,
        },
      }))
    : [
        ...live.map(
          (l): Thread => ({
            session: l.id,
            title: l.id,
            project: projectOf(l.cwd, null),
            cwd: l.cwd,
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
        ...saved
          .filter((s) => !live.some((l) => l.id === s.id))
          .map(
            (s): Thread => ({
              session: s.id,
              title: s.prompt || s.id,
              project: projectOf(s.cwd, null),
              cwd: s.cwd,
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
  const foldState = followedId ? wire.sessions.get(followedId) ?? null : null;
  if (followedId && foldState && foldState.instance_id !== null) {
    const asks: Ask[] = foldState.asks.map((a) => ({
      ask_id: a.ask_id,
      call_id: a.call_id,
      tool: a.tool,
      request: mapUiBlock(a.request),
    }));
    const ctx = foldState.context;
    const contextTokens = ctx && ctx.tokens !== null ? ctx.tokens + Math.floor(ctx.bytes / 4) : null;
    const usage =
      contextTokens !== null && ctx?.window != null
        ? { context_tokens: contextTokens, context_window: ctx.window }
        : null;

    // Preserve mapped Message object identity across renders when WireMessage refs are unchanged.
    const prev =
      memory.messages && memory.messages.session === followedId && memory.messages.instance === foldState.instance_id
        ? memory.messages
        : null;
    const byId = new Map<string, { raw: WireMessage; mapped: Message }>();
    let sameList = prev !== null && prev.list.length === foldState.messages.length;
    const mappedMessages = foldState.messages.map((m, i) => {
      const hit = prev?.byId.get(m.id);
      const mapped = hit && hit.raw === m ? hit.mapped : mapWireMessage(m);
      if (sameList && prev!.list[i] !== mapped) sameList = false;
      byId.set(m.id, { raw: m, mapped });
      return mapped;
    });
    const messages = sameList && prev ? prev.list : mappedMessages;
    memory.messages = { session: followedId, instance: foldState.instance_id, byId, list: messages };

    const progressEntries = Object.entries(foldState.tool_progress);
    const tool_progress =
      progressEntries.length > 0
        ? Object.fromEntries(
            progressEntries.map(([id, p]): [string, ToolProgress] => [
              id,
              {
                call_id: p.call_id,
                tool: p.tool,
                ...(p.parent_call_id !== null ? { parent_call_id: p.parent_call_id } : {}),
                ...(p.text !== null ? { text: p.text } : {}),
                ...(p.ui_blocks.length > 0 ? { ui_blocks: p.ui_blocks.map(mapUiBlock) } : {}),
              },
            ]),
          )
        : undefined;

    const open = memory.turns.get(followedId);
    followed = {
      session: followedId,
      messages,
      turn: foldState.running
        ? {
            id: "active",
            partial: foldState.partial ? mapWireMessage(foldState.partial) : null,
            elapsed_ms: open ? Math.max(0, now - open.started) : 0,
          }
        : null,
      asks,
      ...(tool_progress ? { tool_progress } : {}),
      queue: {
        steers: foldState.queue.steers,
        follow_ups: foldState.queue.follow_ups,
      },
      model: foldState.model,
      effort: memory.efforts.get(followedId) ?? null,
      modes: {
        permission: foldState.permission_mode ?? "Unknown",
        interaction: foldState.interaction_mode ?? "Unknown",
        ...memory.modes.get(followedId),
      },
      usage,
      durations: memory.durations.get(followedId) ?? {},
    };
  } else {
    memory.messages = undefined;
  }

  return {
    server: mapTunnelStatus(wire.status, host.dataDir, isRemote),
    server_epoch: wire.epoch,
    active_server: active,
    paired_servers: host.pairedServers,
    data_dir: host.dataDir || undefined,
    providers: providers.filter((p) => p.id !== HIDDEN_PROVIDER).map(mapProvider),
    projects,
    threads,
    followed,
    folders,
    initial_project: isRemote ? null : host.initialCwd,
    ...(host.safeBoot ? { safe_boot: true } : {}),
  };
}

function loadFolders(): string[] {
  try {
    const raw = JSON.parse(localStorage.getItem(FOLDERS_KEY) ?? "[]") as unknown;
    return Array.isArray(raw) ? raw.filter((p): p is string => typeof p === "string") : [];
  } catch {
    return [];
  }
}

function formatWireError(err: unknown): Error {
  if (err instanceof WireError) {
    return new Error(`${err.code}: ${err.message}`);
  }
  return err instanceof Error ? err : new Error(String(err));
}

/**
 * Full Desktop `Bridge` backed by `WireClient` over any `Tunnel` (Tauri `Channel`
 * in production, `FakeTunnel` in preview mode and tests).
 */
export function createWireBridge(
  tunnel: Tunnel,
  host: HostAdapter,
  initialHost: HostInfo = { dataDir: "", initialCwd: null, activeServer: { kind: "local" }, pairedServers: [] },
): Bridge {
  const memory = createClientMemory(host.preview ? [] : loadFolders());
  const handlers = new Set<(state: DesktopState) => void>();

  let hostInfo: HostInfo = initialHost;
  let deferredLocalHost: HostInfo | null = null;
  let hostLoaded = false;
  let hasRecords = false;
  let providers: WireProvider[] = [];
  let live: LiveSession[] = [];
  let saved: SavedSession[] = [];
  let followedId: string | null = null;
  let followSeq = 0;
  let lastConnectedEpoch = 0;
  let hostSyncedEpoch = 0;
  let lastFollowedInstance: string | null = null;
  let lastPermMode: string | null = null;
  let lastInterMode: string | null = null;
  let followError: { session: string; message: string } | null = null;
  let nextInvokeSend = 1;

  const client = new WireClient(tunnel, {
    onReconcileFailed: (session, op, code, text) => {
      if (op === "records.subscribe" && code === "unknown_op") {
        hasRecords = false;
        void fetchLiveFallback();
      } else if (op === "subscribe" && session && session === followedId) {
        followError = { session, message: text || code };
        emit();
      }
    },
  });

  function typedRequest<T extends WireReply = WireReply>(op: KnownOp, params: JsonObject = {}): Promise<T> {
    const dl = deadlineMs(op);
    return dl === null
      ? client.request<T>(op, params)
      : client.request<T>(op, params, { timeoutMs: dl + OP_TIMEOUT_MARGIN_MS });
  }

  function snapshotNow(): DesktopState {
    const wire = client.getSnapshot();
    const fold = followedId ? wire.sessions.get(followedId) ?? null : null;
    observeWireTurn(followedId, fold, memory, Date.now());
    return {
      ...mapWireState(
        {
          wire,
          host: hostInfo,
          hasRecords,
          providers,
          live,
          saved,
          followedId,
        },
        memory,
      ),
      follow_error: followError,
    };
  }

  function emit(): void {
    if (handlers.size === 0) return;
    const state = snapshotNow();
    for (const h of [...handlers]) h(state);
  }

  async function fetchLiveFallback(): Promise<void> {
    const epoch = client.getSnapshot().epoch;
    try {
      const reply = await typedRequest("sessions.live");
      if (client.getSnapshot().epoch !== epoch || reply.kind !== "sessions_live") return;
      live = reply.sessions;
      emit();
    } catch {
      // ignore transient startup errors
    }
  }

  async function bootstrapEpoch(epoch: number): Promise<void> {
    const provP = typedRequest("providers.list");
    const savedP = typedRequest("sessions.saved", { limit: 256 });
    client.subscribeRecords();
    const [provRes, savedRes] = await Promise.allSettled([provP, savedP]);
    if (client.getSnapshot().epoch !== epoch) return;
    let changed = false;
    if (provRes.status === "fulfilled" && provRes.value.kind === "providers") {
      providers = provRes.value.providers;
      changed = true;
    }
    if (savedRes.status === "fulfilled" && savedRes.value.kind === "sessions_saved") {
      saved = savedRes.value.items;
      changed = true;
    }
    if (changed) emit();
  }

  /** Clears server-specific lists on server switches (`starting` / `activeServer` change). */
  function clearServerCaches(): void {
    hasRecords = false;
    providers = [];
    live = [];
    saved = [];
    memory.modes.clear();
  }

  function clearFollowedSession(): void {
    followError = null;
    if (!followedId) return;
    followSeq++;
    const prev = followedId;
    followedId = null;
    client.unsubscribe(prev);
    client.forget(prev);
  }

  function syncFromWire(): void {
    const snap = client.getSnapshot();
    if (followError && followedId && client.isSubscribed(followedId)) {
      followError = null;
    }
    if (deferredLocalHost && (snap.status.kind !== "connected" || snap.status.remote === null)) {
      hostInfo = deferredLocalHost;
      deferredLocalHost = null;
      hostSyncedEpoch = snap.epoch;
    }
    if (snap.recordsLive && snap.status.kind === "connected") {
      hasRecords = true;
    }

    const fold = followedId ? snap.sessions.get(followedId) ?? null : null;
    if (
      snap.status.kind !== "connected" ||
      fold?.instance_id !== lastFollowedInstance ||
      fold?.permission_mode !== lastPermMode ||
      fold?.interaction_mode !== lastInterMode
    ) {
      memory.modes.clear();
    }
    lastFollowedInstance = fold?.instance_id ?? null;
    lastPermMode = fold?.permission_mode ?? null;
    lastInterMode = fold?.interaction_mode ?? null;

    if (snap.status.kind === "starting") {
      clearServerCaches();
      clearFollowedSession();
    } else if (snap.status.kind === "connected" && snap.epoch !== lastConnectedEpoch) {
      // On reconnect to the same server, preserve threads and providers until
      // the new epoch's replies replace them.
      lastConnectedEpoch = snap.epoch;
      void bootstrapEpoch(snap.epoch);
    }
    emit();
  }

  client.subscribeStore(syncFromWire);

  // If tunnel already replayed `connected` during `new WireClient(tunnel)`, bootstrap immediately.
  if (client.getSnapshot().status.kind === "connected") {
    syncFromWire();
  }

  function statusMatchesTarget(status: TunnelStatus, active: ActiveServer): boolean {
    if (status.kind !== "connected") return false;
    return active.kind === "local"
      ? status.remote === null
      : status.remote !== null && normalizeRemoteAddr(status.remote) === normalizeRemoteAddr(active.address);
  }

  function applyHostInfo(info: HostInfo): void {
    const switched = !sameActiveServer(hostInfo.activeServer, info.activeServer);
    const snap = client.getSnapshot();
    // If the host switched back to Local while the old remote tunnel is still
    // connected, defer exposing `active_server: local` until the remote connection
    // ends (`starting` / `connected(remote: null)`), so the UI does not remount
    // the Local frame while the remote guard still hides `initial_project`.
    if (
      switched &&
      info.activeServer.kind === "local" &&
      snap.status.kind === "connected" &&
      snap.status.remote !== null
    ) {
      hostLoaded = true;
      deferredLocalHost = info;
      followSeq++;
      clearServerCaches();
      clearFollowedSession();
      emit();
      return;
    }
    deferredLocalHost = null;
    // If a delayed host refresh arrives AFTER the new server's tunnel epoch has
    // already connected and started bootstrapping, keep the new epoch's caches.
    const alreadyOnNewEpoch =
      snap.epoch > hostSyncedEpoch && statusMatchesTarget(snap.status, info.activeServer);
    hostInfo = info;
    hostLoaded = true;
    hostSyncedEpoch = snap.epoch;
    if (switched) {
      followSeq++;
      if (!alreadyOnNewEpoch) {
        clearServerCaches();
      }
      clearFollowedSession();
    }
    emit();
  }

  if (host.onHostInfo) {
    void Promise.resolve(host.onHostInfo(applyHostInfo)).catch(() => {});
  }

  async function ensureHostInfo(): Promise<void> {
    if (hostLoaded) return;
    hostInfo = await host.getHostInfo();
    hostLoaded = true;
  }

  async function refreshHostInfo(): Promise<void> {
    applyHostInfo(await host.getHostInfo());
  }

  function isSessionStopped(session: string): boolean {
    const rec = client.getRecords().rows.find((r) => r.session === session);
    if (rec) return rec.status === "stopped";
    return saved.some((s) => s.id === session) && !live.some((l) => l.id === session);
  }

  function followInternal(session: string): void {
    followSeq++;
    followError = null;
    if (followedId && followedId !== session) {
      client.unsubscribe(followedId);
    }
    followedId = session;
    client.subscribe(session);
    emit();
  }

  return {
    preview: host.preview,
    getSnapshot: async () => {
      await ensureHostInfo();
      return snapshotNow();
    },
    onState: async (handler) => {
      await ensureHostInfo();
      handlers.add(handler);
      handler(snapshotNow());
      return () => {
        handlers.delete(handler);
      };
    },
    onMenu: (handler) => host.onMenu(handler),

    followSession: async (session) => {
      const seq = ++followSeq;
      try {
        if (isSessionStopped(session)) {
          await typedRequest("resume", { id: session });
          if (seq !== followSeq) return;
        }
        followInternal(session);
      } catch (err) {
        throw formatWireError(err);
      }
    },

    startSession: async (r: StartRequest) => {
      try {
        const params: JsonObject = {};
        if (r.cwd?.trim()) params.cwd = r.cwd;
        if (r.model) params.model = r.model;
        if (r.extra) {
          for (const [k, v] of Object.entries(r.extra)) {
            if (v !== undefined && !(k in params)) params[k] = v as JsonObject[string];
          }
        }
        params.permission_mode = r.modes?.permission ?? NEW_THREAD_PERMISSION;
        if (r.modes?.interaction) {
          params.interaction_mode = normalizeInteractionMode(r.modes.interaction);
        }
        if (r.effort) params.effort = r.effort;

        const reply = await typedRequest("start", params);
        if (reply.kind !== "session") {
          throw new Error("unexpected start reply");
        }
        const session = reply.session;
        if (r.effort) memory.efforts.set(session, r.effort);
        followInternal(session);
        if (r.prompt?.trim()) {
          await typedRequest("prompt", { session, text: r.prompt });
        }
        return { session };
      } catch (err) {
        throw formatWireError(err);
      }
    },

    resumeSession: async (session) => {
      try {
        await typedRequest("resume", { id: session });
      } catch (err) {
        throw formatWireError(err);
      }
    },

    sendMessage: async (session, text, delivery: Delivery): Promise<SendResult> => {
      try {
        if (delivery === "aside") {
          const rep = await typedRequest("session.aside", { session, text });
          if (rep.kind !== "aside") throw new Error("unexpected aside reply");
          return { kind: "aside", answer: rep.text };
        }
        if (delivery === "handoff") {
          const params: JsonObject = { session };
          const goal = text.trim();
          if (goal) params.goal = goal;
          const rep = await typedRequest("session.handoff", params);
          if (rep.kind !== "handoff") throw new Error("unexpected handoff reply");
          return { kind: "handoff", prompt: rep.prompt, source_session: rep.source_session };
        }
        await typedRequest(delivery, { session, text });
        return { kind: "queued" };
      } catch (err) {
        throw formatWireError(err);
      }
    },

    answerAsk: async (session, askId, answer) => {
      try {
        let payload = answer;
        if (payload == null) {
          const ask = client.getSession(session)?.asks.find((a) => a.ask_id === askId);
          payload = ask?.request.kind === "approval" ? { decision: "deny" } : { cancelled: true };
        }
        await typedRequest("answer", { session, ask_id: askId, answer: payload as JsonObject });
      } catch (err) {
        throw formatWireError(err);
      }
    },

    abortTurn: async (session) => {
      try {
        await typedRequest("abort", { session });
      } catch (err) {
        throw formatWireError(err);
      }
    },

    setModel: async (session, model, effort) => {
      try {
        const params: JsonObject = { session, model };
        if (effort) params.effort = effort;
        await typedRequest("set_model", params);
        if (effort) memory.efforts.set(session, effort);
        else memory.efforts.delete(session);
        emit();
      } catch (err) {
        throw formatWireError(err);
      }
    },

    setMode: async (session, modes) => {
      const params: JsonObject = { session };
      const normalized: Record<string, string> = {};
      if (modes.permission) {
        params.permission_mode = modes.permission;
        normalized.permission = modes.permission;
      }
      if (modes.interaction) {
        const mode = normalizeInteractionMode(modes.interaction);
        params.interaction_mode = mode;
        normalized.interaction = mode;
      }
      if (!params.permission_mode && !params.interaction_mode) {
        throw new Error("set_mode needs a permission mode or an interaction mode");
      }
      const beforeInstance = client.getSession(session)?.instance_id ?? null;
      try {
        await typedRequest("set_mode", params);
      } catch (err) {
        throw formatWireError(err);
      }
      if (followedId === session && client.getSession(session)?.instance_id === beforeInstance) {
        memory.modes.set(session, { ...memory.modes.get(session), ...normalized });
        emit();
      }
    },

    organizeSession: async (session, action: OrganizeAction) => {
      try {
        const params: JsonObject = { session, action: action.action };
        if (action.action === "snooze") params.snoozed_until = action.until;
        await typedRequest("session.organize", params);
      } catch (err) {
        throw formatWireError(err);
      }
    },

    searchSessions: async (query) => {
      try {
        const rep = await typedRequest("sessions.search", { query, limit: 25 });
        return rep.kind === "sessions_search" ? rep.items : [];
      } catch (err) {
        throw formatWireError(err);
      }
    },

    pairCreate: async (name) => {
      try {
        const rep = await typedRequest("pair.create", { kind: "client", name });
        if (rep.kind !== "pair_created") throw new Error("unexpected pair.create reply");
        return { link: rep.link, expires_ms: rep.expires_ms };
      } catch (err) {
        throw formatWireError(err);
      }
    },

    pairList: async () => {
      try {
        const rep = await typedRequest("pair.list");
        return rep.kind === "pair_list" ? rep.peers : [];
      } catch (err) {
        throw formatWireError(err);
      }
    },

    pairRevoke: async (kind, name) => {
      try {
        await typedRequest("pair.revoke", { kind, name });
      } catch (err) {
        throw formatWireError(err);
      }
    },

    invoke: async <T,>(
      op: string,
      params: Record<string, unknown> = {},
      opts?: { timeoutMs?: number },
    ) => {
      try {
        return (await client.customRequest(op, params as JsonObject, opts)) as T;
      } catch (err) {
        if (err instanceof WireError) {
          throw invokeError(`${err.code}: ${err.message}`);
        }
        throw invokeError(err instanceof Error ? err.message : String(err));
      }
    },

    invokeOp: async (op, params = {}) => {
      if (!CUSTOM_OP_RE.test(op)) {
        throw new Error("the op must be 1 to 128 bytes of letters, 0-9, '.', '_', and '-'");
      }
      if (STREAM_OPS.has(op)) {
        throw new Error("a subscription does not go as a custom op");
      }
      if (!isPlainObject(params)) {
        throw new Error("the params are not a JSON object");
      }
      // Validate JSON serializability upfront (e.g. rejects BigInt / cycles) before firing.
      JSON.stringify(params);
      const send = nextInvokeSend++;
      client.customRequest(op, params as JsonObject).catch(() => {});
      return send;
    },

    connectPair: async (link) => {
      const paired = await host.connectPair(link);
      await refreshHostInfo();
      return paired;
    },

    selectServer: async (target) => {
      await host.selectServer(target);
      await refreshHostInfo();
    },

    removePairedServer: async (name) => {
      await host.removePairedServer(name);
      await refreshHostInfo();
    },

    saveLargePaste: (text) => host.saveLargePaste(text),
    openInFinder: (path) => host.openInFinder(path),
    ...(host.openExternalUrl ? { openExternalUrl: (url: string) => host.openExternalUrl!(url) } : {}),
    pickFolder: (defaultPath) => host.pickFolder(defaultPath),
    addProject: async (path) => {
      if (!memory.folders.includes(path)) {
        memory.folders.push(path);
        if (!host.preview) {
          try {
            localStorage.setItem(FOLDERS_KEY, JSON.stringify(memory.folders));
          } catch {
            // The folder stays for this run of the app.
          }
        }
      }
      emit();
      return { id: path, name: folderName(path) };
    },
    pickFiles: () => host.pickFiles(),
  };
}

export function isTauri(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

/** Desktop `Bridge` over Tauri v2's thin `Channel<TunnelEvent>` transport. */
export function createTauriBridge(): Bridge {
  let hostReady: Promise<HostInfo | null> | null = null;
  let activeListener: ((event: TunnelEvent) => void) | null = null;

  const tunnel: Tunnel = {
    onEvent(listener) {
      let active = true;
      activeListener = listener;
      const channel = new Channel<TunnelEvent>();
      channel.onmessage = (event) => {
        if (active) listener(event);
      };
      hostReady = invoke<HostInfo>("tunnel_attach", { onEvent: channel }).then(
        (info) => {
          hostReady = null;
          return info;
        },
        (err: unknown) => {
          hostReady = null;
          const reason = err instanceof Error ? err.message : String(err);
          if (active) {
            listener({ kind: "status", epoch: 1, status: { kind: "error", reason } });
          }
          return null;
        },
      );
      return () => {
        active = false;
        if (activeListener === listener) activeListener = null;
      };
    },
    send(epoch, frames) {
      void invoke("tunnel_send", { epoch, frames }).catch((err: unknown) => {
        const reason = err instanceof Error ? err.message : String(err);
        activeListener?.({ kind: "status", epoch, status: { kind: "error", reason } });
      });
    },
    breakConnection(epoch, reason) {
      void invoke("tunnel_break", { epoch, reason }).catch(() => {});
    },
  };

  const host: HostAdapter = {
    preview: false,
    getHostInfo: async () => {
      if (hostReady) {
        const info = await hostReady;
        if (info) return info;
      }
      return invoke<HostInfo>("get_host_info");
    },
    onHostInfo: (handler) => listen<HostInfo>("helyx:host", (e) => handler(e.payload)),
    onMenu: (handler) =>
      listen<string>("helyx:menu", (e) => {
        const mapped = mapMenuId(e.payload);
        if (mapped) handler(mapped);
      }),
    connectPair: (link) => invoke<PairedServer>("connect_pair", { link }),
    selectServer: (target) =>
      invoke("select_server", { kind: target.kind, name: target.kind === "paired" ? target.name : null }),
    removePairedServer: (name) => invoke("remove_paired_server", { name }),
    saveLargePaste: async (text) =>
      (await invoke<{ path: string; bytes: number; reference: string }>("save_large_paste", { text })).path,
    openInFinder: (path) => invoke("open_in_finder", { path }),
    openExternalUrl: (url) => invoke("open_external_url", { url }),
    pickFolder: async (defaultPath) => {
      const picked = await open({ directory: true, multiple: false, defaultPath: defaultPath ?? undefined });
      return typeof picked === "string" ? picked : null;
    },
    pickFiles: async () => {
      const picked = await open({ multiple: true });
      return Array.isArray(picked) ? picked : picked ? [picked] : [];
    },
  };

  return createWireBridge(tunnel, host);
}

export function createBridge(): Bridge {
  return isTauri() ? createTauriBridge() : createMockBridge();
}
