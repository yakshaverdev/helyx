// The store of the app: one connection to one server, the snapshot that the
// views draw, and the few things that the phone itself keeps: the paired
// server and its routes (in the secure store), the composer drafts, the
// pending sends, the replies of the helper ops, and a 5 second undo. The
// server owns thread state; the store keeps no copy of it beyond the last
// snapshot and short optimistic marks. A product keeps its own state under
// `products` and hears of replies and resets through `onReplies` and
// `onReset`; the store knows no word of a product.
//
// This module imports React only. The native edges (the bridge, the secure
// store, timers) are injected, so the tests run it in Node.

import { createContext, useContext, useSyncExternalStore } from "react";
import {
  createChangesClient,
  type ChangesClient,
  type ChangesCursor,
  type ChangesEvent,
} from "../../../shared/changes";
import { parseSlashCommands, type SlashCommand } from "../../../shared/commands";
import type { ScreenParams, ScreenRoute } from "../../../shared/screenNav";
import { threadsOf, type Thread } from "./attention";
import { startSessionFrom, type Bridge } from "./bridge";
import { EMPTY_MODEL_MEMORY, parseModelMemory, togglePin, touchRecent, type ModelMemory } from "./models";
import { clearOtaServerState, migrateLegacyOtaScopes, PINNED_KEY, pinnedKeyFor, type HealthStatus } from "./ota";
import { parsePairLink } from "./pairing";
import type { KeyValue } from "./secureStorage";
import type { AskAnswer, Inbox, OrganizeAction, Route, SearchHit, Snapshot, StartRequest } from "./types";
import { EMPTY_SNAPSHOT } from "./types";

export const UNDO_MS = 5_000;
export const MAX_SAVED_SERVERS = 32;
const MAX_SERVERS_STORAGE_BYTES = 64 * 1024;
const HANDSHAKE_TIMEOUT_MS = 15_000;
const SWITCH_UNREGISTER_MS = 500;
const SERVER_KEY = "helyx.server";
const SERVERS_KEY = "helyx.servers";
const MODELS_KEY = "helyx.models";
const APPEARANCE_KEY = "helyx.appearance";

export type ServerConfig =
  | {
      kind: "paired";
      name: string;
      /** Server SPKI SHA-256 certificate pin (canonical identity; populated on new pairings and boot-migrated legacy entries). */
      pin?: string;
      /** Explicit native Keychain/Keystore slot id (`"<name>"` for migrated legacy entries; defaults to `"pin.<pin>"`). */
      storageId?: string;
      /** Pending legacy OTA signing-key scope retained only if boot OTA migration failed transiently. */
      legacyOtaScope?: string;
      /** Human-facing app/server label (user-provided or discovered from `ui.screens` title). */
      label?: string;
      routes: Route[];
      pairedAt: number;
      routesPersisted?: boolean;
    }
  | {
      kind: "local";
      name: string;
      legacyOtaScope?: string;
      label?: string;
      routes: Route[];
      token: string;
    };

/** Stable unique key for a saved server configuration (also used as canonical OTA signing-key scope). */
export function serverKeyOf(server: ServerConfig): string {
  if (server.kind === "paired") {
    return server.pin ? `paired:pin:${server.pin}` : `paired:${server.name}`;
  }
  const host = (server.routes[0]?.host ?? server.name).trim().toLowerCase();
  const port = server.routes[0]?.port ?? 0;
  return `local:${host}:${port}`;
}

/** Native Keychain/Keystore account suffix for a paired server (`storageId`, else `pin.<pin>`, else `<name>`). */
export function pairingStorageIdOf(server: Extract<ServerConfig, { kind: "paired" }>): string {
  return server.storageId ?? (server.pin ? `pin.${server.pin}` : server.name);
}

/** Sanitizes and truncates an app/server label by Unicode code points (strips lone UTF-16 surrogates). */
export function sanitizeLabel(label: string | undefined): string | undefined {
  if (typeof label !== "string") return undefined;
  const wellFormed = Array.from(label.trim())
    .filter((cp) => cp.length > 1 || cp.charCodeAt(0) < 0xd800 || cp.charCodeAt(0) > 0xdfff)
    .slice(0, 64)
    .join("")
    .trim();
  return wellFormed || undefined;
}

/** Human-facing display name for a server (prefers custom/discovered label over peer device name). */
export function serverDisplayName(server: ServerConfig): string {
  return sanitizeLabel(server.label) ?? sanitizeLabel(server.name) ?? server.name;
}

/**
 * Resolves a server query (from a `helyx://server/<name>` or `?server=` deep link).
 * Authenticated identities (`serverKeyOf`, certificate `pin`) always take priority over
 * mutable display labels so a label can never hijack a scoped notification or Shortcut.
 */
export function findServerByQuery(servers: readonly ServerConfig[], query: string): ServerConfig | null {
  const needle = query.trim();
  if (!needle) return null;
  const byIdentity = servers.find(
    (s) => serverKeyOf(s) === needle || (s.kind === "paired" && s.pin === needle),
  );
  if (byIdentity) return byIdentity;
  const exact = servers.find((s) => serverDisplayName(s) === needle);
  if (exact) return exact;
  const lower = needle.toLowerCase();
  const ci = servers.find((s) => serverDisplayName(s).toLowerCase() === lower);
  if (ci) return ci;
  return servers.find((s) => s.name === needle) ?? null;
}

export type Appearance = "system" | "light" | "dark";

export type Phase = "booting" | "unpaired" | "connecting" | "ready";

export interface PendingSend {
  send: number;
  session: string;
  text: string;
  op: "prompt" | "steer" | "followUp";
}

export interface ToastAction {
  label: string;
  onClick: () => void | Promise<void>;
}

export interface OpenChatOptions {
  prompt?: string;
  newThread?: boolean;
}

export interface ShellNav {
  openScreen: (id: string, params?: ScreenParams) => void;
  openChat: (opts?: OpenChatOptions) => void;
  openThread?: (id: string) => void;
  goBack?: () => void;
  canGoBack?: () => boolean;
  currentRoute?: () => ScreenRoute | null;
}

export interface Toast {
  id: number;
  text: string;
  /** The toast has an Undo button. */
  undo: boolean;
  /** Optional custom action button for product toasts. */
  action?: ToastAction;
}

/** What a reset ends: every request of the connection, or the view of the thread that was open. */
export type ResetScope = "connection" | "thread";

export interface AppState {
  phase: Phase;
  server: ServerConfig | null;
  /** All saved servers on this device (paired and local). */
  servers: ServerConfig[];
  /** True when showing the multi-app Home launcher (only when 2+ servers are saved). */
  launcherOpen: boolean;
  /** True when presenting the dismissible Add Server modal while already paired. */
  addServerOpen: boolean;
  /** Increments only when the configured server is switched, replaced, or forgotten (not on ordinary reconnect). */
  serverGen: number;
  /** Increments whenever the active workspace registers or clears its ShellNav callbacks. */
  shellNavVersion: number;
  /** The reason of the last failed connect, for the gate. */
  connectError: string | null;
  /** The reason of the last failed pairing attempt inside the Add Server modal. */
  pairError: string | null;
  snapshot: Snapshot;
  drafts: { [session: string]: string };
  pending: PendingSend[];
  /** Inbox marks sent and not yet confirmed, by session. */
  optimistic: { [session: string]: Partial<Inbox> };
  toast: Toast | null;
  /** The time of each turn that the phone saw, by the id of its prompt. */
  durations: { [promptId: string]: number };
  /** The start of the running turn of the followed session, in ms. */
  turnStartedAt: number | null;
  /** The state that each product keeps here, by the id of the product. The store does not read it. */
  products: { [id: string]: unknown };
  asideAnswer: string | null;
  handoff: { prompt: string; sourceSession: string } | null;
  searchHits: SearchHit[] | null;
  modelMemory: ModelMemory;
  appearance: Appearance;
  /** The effort that the phone last set for each session; the snapshot does not carry it. */
  efforts: { [session: string]: string | null };
  /** Discovered slash commands and skills for the active thread's folder and provider. */
  commands: SlashCommand[];
}

export interface StoreDeps {
  bridge: Bridge;
  storage: KeyValue;
  now?: () => number;
  setTimer?: (fn: () => void, ms: number) => unknown;
  clearTimer?: (timer: unknown) => void;
}

interface UndoEntry {
  run: () => void;
  timer: unknown;
}

const INVERSE: { [K in OrganizeAction["type"]]?: OrganizeAction } = {
  pin: { type: "unpin" },
  unpin: { type: "pin" },
  snooze: { type: "unsnooze" },
  settle: { type: "reopen" },
  archive: { type: "reopen" },
};

/** The inbox fields that an action changes, for the optimistic mark. */
export function inboxPatch(action: OrganizeAction, nowSeconds: number): Partial<Inbox> {
  switch (action.type) {
    case "pin":
      return { pinned: true };
    case "unpin":
      return { pinned: false };
    case "snooze":
      return { snoozedUntil: action.until };
    case "unsnooze":
      return { snoozedUntil: null };
    case "settle":
      return { settledAt: nowSeconds, state: "settled" };
    case "reopen":
      return { settledAt: null, archivedAt: null, state: "active" };
    case "archive":
      return { archivedAt: nowSeconds, state: "archived" };
    case "markRead":
      return { unread: false };
  }
}

/** The line of an error, for a toast. */
export const reason = (error: unknown) => (error instanceof Error ? error.message : typeof error === "string" ? error : "The request failed.");

export class Store {
  private state: AppState;
  private listeners = new Set<() => void>();
  private deps: Required<StoreDeps>;
  private unsubscribe: (() => void) | null = null;
  private undoEntry: UndoEntry | null = null;
  private toastTimer: unknown = null;
  private toastId = 0;
  private shellNav: ShellNav | null = null;
  /** The optimistic mark of each organize send, cleared at its outcome. */
  private organizeSends = new Map<number, string>();
  private turnKey: string | null = null;
  private replyListeners = new Set<(snapshot: Snapshot) => void>();
  private resets = new Set<(scope: ResetScope) => void>();
  private turnEndListeners = new Set<(session: string) => void>();
  private commandsSend: number | null = null;
  private commandsKey: string | null = null;
  private commandsSeq = 0;
  private connectionGen = 0;
  private lifecycleQueue: Promise<void> = Promise.resolve();
  private lifecycleDepth = 0;
  private cancelGen = 0;
  private cancelWaiter: (() => void) | null = null;
  private acceptSnapshots = true;
  private tunnelDirty = false;
  private lastActiveKey: string | null = null;
  private draftsByServer = new Map<string, { [session: string]: string }>();
  private handshakeWaiter: ((snapshot: Snapshot) => void) | null = null;
  private commandsPendingIds = 0;
  private commandsSends = new Set<number>();
  private mobilePendingIds = 0;
  private mobileSends = new Set<number>();
  private earlyCommandReplies = new Map<number, string>();
  private earlyOutcomes = new Map<number, { type: "ok" } | { type: "failed"; reason: string }>();
  private readonly changes: ChangesClient;
  private lastChangesEpoch = 0;

  constructor(deps: StoreDeps) {
    this.deps = {
      now: () => Date.now(),
      setTimer: (fn, ms) => setTimeout(fn, ms),
      clearTimer: (t) => clearTimeout(t as ReturnType<typeof setTimeout>),
      ...deps,
    };
    this.changes = createChangesClient((op, params, opts) => this.deps.bridge.invoke(op, params, opts), {
      active: false,
    });
    this.state = {
      phase: "booting",
      server: null,
      servers: [],
      launcherOpen: false,
      addServerOpen: false,
      serverGen: 0,
      shellNavVersion: 0,
      connectError: null,
      pairError: null,
      snapshot: EMPTY_SNAPSHOT,
      drafts: {},
      pending: [],
      optimistic: {},
      toast: null,
      durations: {},
      turnStartedAt: null,
      products: {},
      asideAnswer: null,
      handoff: null,
      searchHits: null,
      modelMemory: EMPTY_MODEL_MEMORY,
      appearance: "system",
      efforts: {},
      commands: [],
    };
  }

  get bridge(): Bridge {
    return this.deps.bridge;
  }

  // The external store contract of React.

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  getState = (): AppState => this.state;

  /** Calls `listener` with the session when a turn of the followed session ends; gives the function that stops it. */
  onTurnEnd = (listener: (session: string) => void) => {
    this.turnEndListeners.add(listener);
    return () => this.turnEndListeners.delete(listener);
  };

  /** Calls `listener` with each snapshot, after the store took its own replies and before the views draw it. A product reads its replies and the outcomes of its sends here. */
  onReplies = (listener: (snapshot: Snapshot) => void) => {
    this.replyListeners.add(listener);
    return () => this.replyListeners.delete(listener);
  };

  /** Calls `listener` when a new connection starts and when a different thread opens, so a product drops what it asked for before. */
  onReset = (listener: (scope: ResetScope) => void) => {
    this.resets.add(listener);
    return () => this.resets.delete(listener);
  };

  /** Subscribes to one or more `Helyx.Changes` topics over the single shared `changes.wait` loop. */
  subscribeChanges = (topics: readonly string[], listener: (event: ChangesEvent) => void): (() => void) =>
    this.changes.subscribe(topics, listener);

  /** Captures the initial `changes.wait` cursor for the current connection (shares any in-flight snapshot). */
  ensureChangesCursor = (): Promise<ChangesCursor | null> => this.changes.ensureCursor();

  /** Returns the last captured `changes.wait` cursor, or `null` if none is cached yet. */
  getChangesCursor = (): ChangesCursor | null => this.changes.getCursor();

  /** Keeps the state of the product `id`; the views draw again. */
  setProductState(id: string, value: unknown): void {
    this.set({ products: { ...this.state.products, [id]: value } });
  }

  private set(patch: Partial<AppState>) {
    this.state = { ...this.state, ...patch };
    if (this.state.server) this.lastActiveKey = serverKeyOf(this.state.server);
    this.listeners.forEach((l) => l());
  }

  // Lifecycle — all server-list and tunnel transitions run sequentially through
  // `enqueueLifecycle`, so `this.state.servers` and `helyx.servers` never drift or race.
  // Only slow network waits (`waitForHandshake`, best-effort `unregisterPush`) are
  // preempted via `cancelGen` when a newer user action enters the queue.

  /**
   * Post-condition enforced whenever the latest preempting lifecycle operation finishes:
   * guarantees the app never stays stuck with `server: null` or `phase: "connecting"`
   * after an early return (e.g. double forget, select of a forgotten server, or cap error).
   */
  private async ensureSettled(myGen: number): Promise<void> {
    if (myGen !== this.cancelGen) return;
    const servers = this.state.servers;
    if (servers.length === 0) {
      if (this.state.phase !== "unpaired" || this.state.server !== null || !this.acceptSnapshots) {
        this.acceptSnapshots = true;
        this.reset("connection");
        this.set({
          phase: "unpaired",
          server: null,
          launcherOpen: false,
          addServerOpen: false,
          serverGen: this.state.serverGen + 1,
          ...clearedServerSessionState(),
        });
      }
      return;
    }
    const activeValid =
      this.state.server !== null && servers.some((s) => serverKeyOf(s) === serverKeyOf(this.state.server!));
    if (!activeValid || this.state.phase === "connecting" || !this.acceptSnapshots || this.tunnelDirty) {
      const remembered = this.lastActiveKey
        ? servers.find((s) => serverKeyOf(s) === this.lastActiveKey) ?? null
        : null;
      const target = activeValid ? this.state.server! : (remembered ?? servers[0]);
      await this.connectTarget(target, {
        servers,
        launcherOpen: servers.length >= 2 && !activeValid && !remembered,
        bumpServerGen: !activeValid,
        initialError: this.state.connectError,
        preservePairError: this.state.pairError,
        myGen,
      });
    }
  }

  private enqueueLifecycle<T>(
    run: (myGen: number) => Promise<T>,
    opts?: { preempt?: boolean },
  ): Promise<T> {
    if (opts?.preempt) {
      this.cancelGen += 1;
      this.cancelWaiter?.();
    }
    const myGen = this.cancelGen;
    this.lifecycleDepth += 1;
    const execute = async (): Promise<T> => {
      try {
        const result = await run(myGen);
        if (opts?.preempt) await this.ensureSettled(myGen);
        return result;
      } finally {
        this.lifecycleDepth -= 1;
      }
    };
    const next = this.lifecycleQueue.then(execute, execute);
    this.lifecycleQueue = next.then(
      () => undefined,
      () => undefined,
    );
    return next;
  }

  /**
   * Authoritatively writes `helyx.servers` (including an explicit empty list when
   * `servers.length === 0` so a legacy `helyx.server` key can never resurrect old state).
   */
  private async saveServers(
    servers: ServerConfig[],
    active: ServerConfig | null,
    opts?: { clearLegacy?: boolean },
  ): Promise<boolean> {
    try {
      const payload: SavedServers = {
        version: 1,
        activeKey: active ? serverKeyOf(active) : null,
        servers,
      };
      const encoded = JSON.stringify(payload);
      if (encoded.length > MAX_SERVERS_STORAGE_BYTES) return false;
      await this.deps.storage.set(SERVERS_KEY, encoded);
    } catch {
      return false;
    }
    if (opts?.clearLegacy || servers.length === 0) {
      await this.deps.storage.set(SERVER_KEY, "").catch(() => {});
    }
    return true;
  }

  /** Reads saved servers and preferences, runs one-shot legacy migrations, and connects the active server. */
  async boot(opts?: { skipLauncher?: boolean; initialServerQuery?: string }): Promise<void> {
    this.listen();
    await this.enqueueLifecycle(async (myGen) => {
      const [serversRaw, legacyServerRaw, models, appearance] = await Promise.all([
        this.deps.storage.get(SERVERS_KEY),
        this.deps.storage.get(SERVER_KEY),
        this.deps.storage.get(MODELS_KEY),
        this.deps.storage.get(APPEARANCE_KEY),
      ]);
      if (myGen !== this.cancelGen) return;
      this.set({
        modelMemory: parseModelMemory(models),
        appearance: appearance === "light" || appearance === "dark" ? appearance : "system",
      });
      const loaded = loadSavedServers(serversRaw, legacyServerRaw);
      if (loaded.servers.length === 0) {
        this.set({ phase: "unpaired", server: null, servers: [], launcherOpen: false });
        return;
      }

      // One-shot upgrade: populate `pin` + explicit `storageId` on legacy pinless paired entries
      // (so every paired server shares one uniform identity for push scoping, switching, and re-pairing)
      // and sanitize any persisted labels.
      let migratedEntries = loaded.migratedLegacy;
      const otaMigrations: Array<{ index: number; oldScope: string; newScope: string; explicit: boolean }> = [];
      const servers: ServerConfig[] = [];
      let activeKey = loaded.activeKey;

      for (const entry of loaded.servers) {
        const idx = servers.length;
        const oldKey = serverKeyOf(entry);
        const cleanLabel = sanitizeLabel(entry.label);
        let next: ServerConfig = cleanLabel !== entry.label
          ? (cleanLabel ? { ...entry, label: cleanLabel } : (({ label: _l, ...rest }) => rest)(entry) as ServerConfig)
          : entry;
        if (cleanLabel !== entry.label) migratedEntries = true;

        if (next.kind === "paired" && !next.pin && this.deps.bridge.pairingPin) {
          const nativePin = await this.deps.bridge.pairingPin(pairingStorageIdOf(next)).catch(() => null);
          if (nativePin) {
            next = { ...next, pin: nativePin, storageId: next.storageId ?? next.name };
            migratedEntries = true;
            const newKey = serverKeyOf(next);
            if (activeKey === oldKey) activeKey = newKey;
            otaMigrations.push({ index: idx, oldScope: oldKey, newScope: newKey, explicit: true });
          }
        } else if (next.legacyOtaScope && next.legacyOtaScope !== serverKeyOf(next)) {
          otaMigrations.push({ index: idx, oldScope: next.legacyOtaScope, newScope: serverKeyOf(next), explicit: true });
        } else if (next.kind === "local" && loaded.migratedLegacy) {
          const oldScope = `local:${next.name}`;
          otaMigrations.push({ index: idx, oldScope, newScope: serverKeyOf(next), explicit: false });
        }
        servers.push(next);
      }
      if (myGen !== this.cancelGen) return;

      const hasExplicitMigration = otaMigrations.some((m) => m.explicit);
      const otaOk = await migrateLegacyOtaScopes(
        this.deps.storage,
        otaMigrations.map(({ oldScope, newScope }) => ({ oldScope, newScope })),
        { force: hasExplicitMigration },
      );
      if (myGen !== this.cancelGen) return;

      if (otaOk) {
        for (let i = 0; i < servers.length; i += 1) {
          if (servers[i].legacyOtaScope) {
            const { legacyOtaScope: _drop, ...clean } = servers[i];
            servers[i] = clean as ServerConfig;
            migratedEntries = true;
          }
        }
      } else {
        // Retain the exact legacy OTA scope on only the affected servers so the next boot
        // retries migration and OtaController fails closed without transferring pins to new servers.
        for (const m of otaMigrations) {
          if (m.oldScope !== m.newScope && servers[m.index].legacyOtaScope !== m.oldScope) {
            servers[m.index] = { ...servers[m.index], legacyOtaScope: m.oldScope };
            migratedEntries = true;
          }
        }
      }

      const queryMatch = opts?.initialServerQuery
        ? findServerByQuery(servers, opts.initialServerQuery)
        : null;
      const active =
        queryMatch ??
        (activeKey ? servers.find((s) => serverKeyOf(s) === activeKey) : null) ??
        servers[0];
      const launcherOpen = servers.length >= 2 && !opts?.skipLauncher && !queryMatch;
      this.set({ servers });
      if (migratedEntries || queryMatch) {
        await this.saveServers(servers, active, { clearLegacy: loaded.migratedLegacy });
        if (myGen !== this.cancelGen) return;
      }
      await this.connectTarget(active, { servers, launcherOpen, myGen });
    }, { preempt: true });
  }

  private listen() {
    if (this.unsubscribe) return;
    this.unsubscribe = this.deps.bridge.addSnapshotListener((s) => this.onSnapshot(s));
  }

  /** Opens or closes the multi-app Home launcher (only meaningful when 2+ servers are saved). */
  setLauncherOpen(open: boolean): void {
    const next = open && this.state.servers.length >= 2;
    if (this.state.launcherOpen !== next) this.set({ launcherOpen: next });
  }

  /** Opens or closes the dismissible Add Server modal (clears only transient pairing errors, never active server errors). */
  setAddServerOpen(open: boolean): void {
    if (open) {
      if (!this.state.addServerOpen || this.state.pairError !== null) {
        this.set({ addServerOpen: true, pairError: null });
      }
    } else if (this.state.addServerOpen || this.state.pairError !== null) {
      this.set({ addServerOpen: false, pairError: null });
    }
  }

  /** Clears a transient connection/pairing error banner. */
  clearConnectError(): void {
    if (this.state.connectError !== null || this.state.pairError !== null) {
      this.set({ connectError: null, pairError: null });
    }
  }

  /** Updates a server's human-facing display label (used for auto-labeling from `ui.screens` title or user rename). */
  async setServerLabel(key: string, rawLabel: string, opts?: { onlyIfUnset?: boolean }): Promise<void> {
    const clean = sanitizeLabel(rawLabel);
    if (!clean) return;
    await this.enqueueLifecycle(async () => {
      const idx = this.state.servers.findIndex((s) => serverKeyOf(s) === key);
      if (idx < 0) return;
      const existing = this.state.servers[idx];
      if (opts?.onlyIfUnset && sanitizeLabel(existing.label)) return;
      if (existing.label === clean) return;
      const updated: ServerConfig = { ...existing, label: clean };
      const nextServers = this.state.servers.map((s, i) => (i === idx ? updated : s));
      const nextActive =
        this.state.server !== null && serverKeyOf(this.state.server) === key
          ? updated
          : this.state.server;
      if (await this.saveServers(nextServers, nextActive)) {
        this.set({ servers: nextServers, server: nextActive });
      }
    });
  }

  /** Tells each product of a reset. A new connection counts its sends again: no request of the connection before is open. */
  private reset(scope: ResetScope) {
    this.commandsSend = null;
    this.commandsKey = null;
    this.commandsSeq += 1;
    this.earlyCommandReplies.clear();
    if (scope === "connection") {
      this.tunnelDirty = false;
      this.connectionGen += 1;
      this.lastChangesEpoch = 0;
      this.changes.setActive(false);
      this.organizeSends.clear();
      this.turnKey = null;
      this.commandsSends.clear();
      this.mobileSends.clear();
      this.earlyOutcomes.clear();
      if (this.toastTimer !== null) {
        this.deps.clearTimer(this.toastTimer);
        this.toastTimer = null;
      }
      if (this.undoEntry) {
        this.deps.clearTimer(this.undoEntry.timer);
        this.undoEntry = null;
      }
      if (this.state.toast !== null) this.state = { ...this.state, toast: null };
    }
    if (this.state.commands.length > 0) this.state = { ...this.state, commands: [] };
    this.resets.forEach((l) => l(scope));
  }

  private saveActiveDrafts() {
    if (!this.state.server) return;
    const key = serverKeyOf(this.state.server);
    if (Object.keys(this.state.drafts).length > 0) {
      this.draftsByServer.set(key, { ...this.state.drafts });
    } else {
      this.draftsByServer.delete(key);
    }
  }

  private restoreDraftsFor(server: ServerConfig | null): { [session: string]: string } {
    if (!server) return {};
    const saved = this.draftsByServer.get(serverKeyOf(server));
    return saved ? { ...saved } : {};
  }

  private async unregisterPushBestEffort(timeoutMs: number, myGen: number): Promise<boolean> {
    if (!this.state.snapshot.connected || myGen !== this.cancelGen) return true;
    const deviceId = await this.deps.storage.get("helyx.push.device").catch(() => null);
    if (!deviceId || myGen !== this.cancelGen) return true;
    this.tunnelDirty = true;
    const outcome = await this.awaitSend(() => this.deps.bridge.pushUnregister(deviceId), timeoutMs, myGen);
    return outcome.ok;
  }

  private waitForHandshake(myGen: number, timeoutMs = HANDSHAKE_TIMEOUT_MS): Promise<{ ok: true } | { ok: false; reason: string }> {
    if (myGen !== this.cancelGen) return Promise.resolve({ ok: false, reason: "cancelled" });
    if (this.state.snapshot.connected) return Promise.resolve({ ok: true });
    if (this.state.snapshot.terminalError) {
      return Promise.resolve({ ok: false, reason: this.state.snapshot.terminalError });
    }
    return new Promise((resolve) => {
      let done = false;
      const finish = (result: { ok: true } | { ok: false; reason: string }) => {
        if (done) return;
        done = true;
        if (this.handshakeWaiter === onSnap) this.handshakeWaiter = null;
        if (this.cancelWaiter === onCancel) this.cancelWaiter = null;
        this.deps.clearTimer(timer);
        resolve(result);
      };
      const onCancel = () => {
        if (myGen !== this.cancelGen) finish({ ok: false, reason: "cancelled" });
      };
      const onSnap = (snapshot: Snapshot) => {
        if (myGen !== this.cancelGen) {
          finish({ ok: false, reason: "cancelled" });
        } else if (snapshot.connected) {
          finish({ ok: true });
        } else if (snapshot.terminalError) {
          finish({ ok: false, reason: snapshot.terminalError });
        }
      };
      this.handshakeWaiter = onSnap;
      this.cancelWaiter = onCancel;
      const timer = this.deps.setTimer(() => finish({ ok: false, reason: "Timed out connecting to server." }), timeoutMs);
    });
  }

  private async clearServerOtaKeys(
    target: ServerConfig,
    remaining: readonly ServerConfig[],
    clearLegacyGlobal: boolean,
  ): Promise<void> {
    await this.deps.storage.set(pinnedKeyFor(serverKeyOf(target)), "").catch(() => {});
    if (target.legacyOtaScope) {
      await this.deps.storage.set(pinnedKeyFor(target.legacyOtaScope), "").catch(() => {});
    }
    const legacyScope = `${target.kind}:${target.name}`;
    const stillShared = remaining.some((s) => `${s.kind}:${s.name}` === legacyScope);
    if (!stillShared) {
      await this.deps.storage.set(pinnedKeyFor(legacyScope), "").catch(() => {});
    }
    if (clearLegacyGlobal) {
      await this.deps.storage.set(PINNED_KEY, "").catch(() => {});
    }
  }

  /** Disconnects any existing tunnel and connects `server` (called strictly inside `enqueueLifecycle`). */
  private async connectTarget(
    server: ServerConfig,
    opts: {
      servers?: ServerConfig[];
      launcherOpen?: boolean;
      bumpServerGen?: boolean;
      initialError?: string | null;
      preservePairError?: string | null;
      myGen: number;
    },
  ): Promise<boolean> {
    const servers = opts.servers ?? this.state.servers;
    const launcherOpen = opts.launcherOpen ?? this.state.launcherOpen;
    this.tunnelDirty = true;
    this.acceptSnapshots = false;
    await this.deps.bridge.disconnect().catch(() => {});
    if (opts.myGen !== this.cancelGen) {
      this.acceptSnapshots = true;
      return false;
    }
    if (this.state.server && serverKeyOf(this.state.server) === serverKeyOf(server)) {
      this.saveActiveDrafts();
    }
    this.reset("connection");
    this.set({
      phase: "connecting",
      server,
      servers,
      ...(opts.bumpServerGen ? { serverGen: this.state.serverGen + 1 } : {}),
      launcherOpen,
      addServerOpen: false,
      connectError: opts.initialError ?? null,
      ...(opts.preservePairError !== undefined ? { pairError: opts.preservePairError } : { pairError: null }),
      ...clearedServerSessionState(),
      drafts: this.restoreDraftsFor(server),
    });
    const [first, ...fallbacks] = server.routes;
    this.acceptSnapshots = true;
    try {
      // New pairings persist routes in native State; only legacy configs without `routesPersisted` pass UI routes.
      if (server.kind === "paired") {
        await this.deps.bridge.connectPaired(pairingStorageIdOf(server), server.routesPersisted ? [] : fallbacks);
      } else {
        await this.deps.bridge.connectLocal(first.host, first.port, server.token, fallbacks);
      }
      if (opts.myGen !== this.cancelGen) return false;
      this.set({ phase: "ready", server, connectError: opts.initialError ?? null });
      this.syncChanges(this.state.snapshot);
      return true;
    } catch (error) {
      if (opts.myGen !== this.cancelGen) return false;
      this.set({ phase: "ready", server, connectError: opts.initialError ?? reason(error) });
      return false;
    }
  }

  /** Returns true when `key` is the currently active, connected, healthy server with no lifecycle op in flight. */
  isActiveAndReady(key: string): boolean {
    return (
      this.lifecycleDepth === 0 &&
      !this.tunnelDirty &&
      this.state.server !== null &&
      serverKeyOf(this.state.server) === key &&
      this.state.phase === "ready" &&
      this.state.snapshot.connected &&
      this.state.connectError === null
    );
  }

  /** Returns true when `key` is already active and either connected or completing its initial handshake. */
  isActiveOrConnecting(key: string): boolean {
    if (this.state.server === null || serverKeyOf(this.state.server) !== key) return false;
    if (this.state.connectError !== null) return false;
    if (this.state.phase === "connecting") return true;
    if (this.state.phase === "ready") {
      return (
        this.state.snapshot.connected ||
        this.state.snapshot.line === "" ||
        this.state.snapshot.line === "starting" ||
        this.state.snapshot.line === "connecting"
      );
    }
    return false;
  }

  /** Switches the active connection to a saved server by key, closing the Home launcher. */
  async selectServer(key: string): Promise<boolean> {
    this.listen();
    if (this.isActiveAndReady(key)) {
      if (this.state.launcherOpen) this.set({ launcherOpen: false });
      return true;
    }
    return this.enqueueLifecycle(async (myGen) => {
      if (myGen !== this.cancelGen) return false;
      const target = this.state.servers.find((s) => serverKeyOf(s) === key);
      if (!target) return false;
      // Re-check readiness inside the queue so a non-connection write (e.g. setServerLabel)
      // never triggers an unnecessary disconnect/reconnect when tapping the already-connected server,
      // while a preempted switch that already sent pushUnregister or closed the tunnel DOES reconnect.
      if (
        !this.tunnelDirty &&
        this.state.server !== null &&
        serverKeyOf(this.state.server) === key &&
        this.state.phase === "ready" &&
        this.state.snapshot.connected &&
        this.state.connectError === null
      ) {
        if (this.state.launcherOpen) this.set({ launcherOpen: false });
        return true;
      }
      const prev = this.state.server;
      const switchingAway = prev !== null && serverKeyOf(prev) !== key;
      if (switchingAway) {
        await this.unregisterPushBestEffort(SWITCH_UNREGISTER_MS, myGen);
        if (myGen !== this.cancelGen) return false;
      }
      // Disconnect and suppress snapshots BEFORE persisting so stale frames from the old
      // server never leak into the target server while waiting on storage.
      this.tunnelDirty = true;
      this.acceptSnapshots = false;
      await this.deps.bridge.disconnect().catch(() => {});
      if (myGen !== this.cancelGen) {
        this.acceptSnapshots = true;
        return false;
      }
      // Capture latest drafts right before resetting so text typed during push unregister is never lost.
      if (prev) this.saveActiveDrafts();
      this.reset("connection");
      this.set({
        phase: "connecting",
        server: target,
        serverGen: this.state.serverGen + 1,
        launcherOpen: false,
        addServerOpen: false,
        connectError: null,
        pairError: null,
        ...clearedServerSessionState(),
        drafts: this.restoreDraftsFor(target),
      });
      const persisted = await this.saveServers(this.state.servers, target);
      if (myGen !== this.cancelGen) {
        this.acceptSnapshots = true;
        return false;
      }
      if (!persisted) {
        const storageErr = "Could not save active server selection.";
        if (prev && this.state.servers.some((s) => serverKeyOf(s) === serverKeyOf(prev))) {
          await this.connectTarget(prev, { launcherOpen: false, initialError: storageErr, myGen });
        } else {
          this.acceptSnapshots = true;
          this.set({ phase: "ready", connectError: storageErr });
        }
        return false;
      }
      const [first, ...fallbacks] = target.routes;
      this.acceptSnapshots = true;
      try {
        if (target.kind === "paired") {
          await this.deps.bridge.connectPaired(pairingStorageIdOf(target), target.routesPersisted ? [] : fallbacks);
        } else {
          await this.deps.bridge.connectLocal(first.host, first.port, target.token, fallbacks);
        }
        if (myGen !== this.cancelGen) return false;
        this.set({ phase: "ready", server: target, connectError: null });
        this.syncChanges(this.state.snapshot);
        return true;
      } catch (error) {
        if (myGen !== this.cancelGen) return false;
        this.set({ phase: "ready", server: target, connectError: reason(error) });
        return false;
      }
    }, { preempt: true });
  }

  /** Pairs with the server of a link (a raw link or a `helyx://pair?link=` URL), plus optional extra routes and app label. */
  async pair(text: string, extraRoutes: Route[] = [], label?: string): Promise<boolean> {
    this.listen();
    const parsed = parsePairLink(text);
    if (!parsed.ok) {
      this.set({ connectError: parsed.reason, pairError: parsed.reason });
      return false;
    }
    // Validate link via Rust before touching the lifecycle queue so an invalid link
    // never interrupts an in-flight switch, and a newer switch during validation cancels pairing.
    const genBeforeValidate = this.cancelGen;
    let validatedName: string;
    try {
      validatedName = await this.deps.bridge.pairingName(parsed.value.link);
    } catch (error) {
      if (this.cancelGen !== genBeforeValidate) return false;
      const errMsg = reason(error);
      this.set({ connectError: errMsg, pairError: errMsg });
      return false;
    }
    if (this.cancelGen !== genBeforeValidate) return false;

    const pin = parsed.value.pin;
    const routes = dedupeRoutes([{ host: parsed.value.host, port: parsed.value.port }, ...parsed.value.routes, ...extraRoutes]).slice(0, 9);
    const userFallbacks = dedupeRoutes(extraRoutes).slice(0, 8);
    const cleanLabel = sanitizeLabel(label);

    return this.enqueueLifecycle(async (myGen) => {
      if (myGen !== this.cancelGen) return false;
      const existingByPin = this.state.servers.find(
        (s): s is Extract<ServerConfig, { kind: "paired" }> => s.kind === "paired" && s.pin === pin,
      );
      // Fallback for un-migrated pinless legacy entry if boot didn't have pairingPin yet.
      let existingLegacy: Extract<ServerConfig, { kind: "paired" }> | undefined;
      if (!existingByPin && this.deps.bridge.pairingPin) {
        const candidate = this.state.servers.find(
          (s): s is Extract<ServerConfig, { kind: "paired" }> =>
            s.kind === "paired" && !s.pin && s.name === validatedName,
        );
        if (candidate) {
          const savedPin = await this.deps.bridge.pairingPin(pairingStorageIdOf(candidate)).catch(() => null);
          if (myGen !== this.cancelGen) return false;
          if (savedPin === pin) existingLegacy = candidate;
        }
      }
      const existing = existingByPin ?? existingLegacy;
      if (!existing && this.state.servers.length >= MAX_SAVED_SERVERS) {
        const errMsg = `Maximum of ${MAX_SAVED_SERVERS} saved servers reached. Forget an unused server first.`;
        this.set({ connectError: errMsg, pairError: errMsg });
        return false;
      }

      const prev = this.state.server;
      if (prev) {
        await this.unregisterPushBestEffort(SWITCH_UNREGISTER_MS, myGen);
        if (myGen !== this.cancelGen) return false;
      }
      this.tunnelDirty = true;
      this.acceptSnapshots = false;
      await this.deps.bridge.disconnect().catch(() => {});
      if (myGen !== this.cancelGen) {
        this.acceptSnapshots = true;
        return false;
      }
      if (prev) this.saveActiveDrafts();

      this.reset("connection");
      this.set({
        phase: "connecting",
        server: null,
        serverGen: this.state.serverGen + 1,
        launcherOpen: false,
        connectError: null,
        pairError: null,
        ...clearedServerSessionState(),
      });
      this.acceptSnapshots = true;

      try {
        const name = await this.deps.bridge.connectPair(parsed.value.link, userFallbacks);
        const handshake = await this.waitForHandshake(myGen);
        if (!handshake.ok) {
          if (myGen !== this.cancelGen) return false;
          throw new Error(handshake.reason);
        }

        const preservedLabel = cleanLabel ?? sanitizeLabel(existing?.label);
        const builtServer: ServerConfig = {
          kind: "paired",
          name,
          pin,
          ...(preservedLabel ? { label: preservedLabel } : {}),
          routes,
          pairedAt: Math.floor(this.deps.now() / 1000),
          routesPersisted: true,
        };
        const existingKey = existing ? serverKeyOf(existing) : null;
        const baseList = existingKey
          ? this.state.servers.filter((s) => serverKeyOf(s) !== existingKey)
          : this.state.servers;
        const nextServers = upsertServer(baseList, builtServer);
        const stillCurrent = myGen === this.cancelGen;
        const persisted = await this.saveServers(nextServers, stillCurrent ? builtServer : this.state.server);
        if (!persisted) {
          if (myGen !== this.cancelGen) return false;
          throw new Error("Could not save paired server to secure storage.");
        }

        // Only delete old OTA keys & legacy native slot AFTER durable persistence succeeded.
        await this.clearServerOtaKeys(builtServer, baseList, Boolean(existing));
        if (existing && nextServers.length === 1) {
          await clearOtaServerState(this.deps.storage);
        }
        if (existing && pairingStorageIdOf(existing) !== `pin.${pin}`) {
          await this.deps.bridge.forgetPairing(pairingStorageIdOf(existing)).catch(() => {});
        }

        if (myGen !== this.cancelGen) {
          // Single-use pairing token was spent and persisted; retain in list without clobbering queued switch.
          this.set({ servers: nextServers });
          return false;
        }
        this.set({
          phase: "ready",
          server: builtServer,
          servers: nextServers,
          launcherOpen: false,
          addServerOpen: false,
          connectError: null,
          pairError: null,
          drafts: this.restoreDraftsFor(builtServer),
        });
        this.syncChanges(this.state.snapshot);
        return true;
      } catch (error) {
        if (myGen !== this.cancelGen) return false;
        const errMsg = reason(error);
        this.tunnelDirty = true;
        this.acceptSnapshots = false;
        await this.deps.bridge.disconnect().catch(() => {});
        if (myGen !== this.cancelGen) {
          this.acceptSnapshots = true;
          return false;
        }
        const liveServers = this.state.servers;
        if (prev && liveServers.some((s) => serverKeyOf(s) === serverKeyOf(prev))) {
          await this.connectTarget(prev, {
            servers: liveServers,
            launcherOpen: false,
            initialError: errMsg,
            preservePairError: errMsg,
            myGen,
          });
        } else if (liveServers.length > 0) {
          this.acceptSnapshots = true;
          this.set({
            phase: "ready",
            server: null,
            servers: liveServers,
            launcherOpen: liveServers.length >= 2,
            connectError: errMsg,
            pairError: errMsg,
          });
        } else {
          this.acceptSnapshots = true;
          this.set({
            phase: "unpaired",
            server: null,
            servers: [],
            launcherOpen: false,
            connectError: errMsg,
            pairError: errMsg,
          });
        }
        return false;
      }
    }, { preempt: true });
  }

  /** The fallback of the gate: a local server address and its token. */
  async connectLocal(address: string, port: number, token: string, fallbacks: Route[] = [], label?: string): Promise<boolean> {
    this.listen();
    const trimmedAddress = address.trim();
    const trimmedToken = token.trim();
    const predictedKey = `local:${trimmedAddress.toLowerCase()}:${port}`;
    const cleanLabel = sanitizeLabel(label);

    return this.enqueueLifecycle(async (myGen) => {
      if (myGen !== this.cancelGen) return false;
      const existing = this.state.servers.find((s) => serverKeyOf(s) === predictedKey);
      if (!existing && this.state.servers.length >= MAX_SAVED_SERVERS) {
        const errMsg = `Maximum of ${MAX_SAVED_SERVERS} saved servers reached. Forget an unused server first.`;
        this.set({ connectError: errMsg, pairError: errMsg });
        return false;
      }
      const prev = this.state.server;
      if (prev) {
        await this.unregisterPushBestEffort(SWITCH_UNREGISTER_MS, myGen);
        if (myGen !== this.cancelGen) return false;
      }
      this.tunnelDirty = true;
      this.acceptSnapshots = false;
      await this.deps.bridge.disconnect().catch(() => {});
      if (myGen !== this.cancelGen) {
        this.acceptSnapshots = true;
        return false;
      }
      if (prev) this.saveActiveDrafts();

      this.reset("connection");
      this.set({
        phase: "connecting",
        server: null,
        serverGen: this.state.serverGen + 1,
        launcherOpen: false,
        connectError: null,
        pairError: null,
        ...clearedServerSessionState(),
      });
      this.acceptSnapshots = true;

      try {
        await this.deps.bridge.connectLocal(trimmedAddress, port, trimmedToken, fallbacks);
        const handshake = await this.waitForHandshake(myGen);
        if (!handshake.ok) {
          if (myGen !== this.cancelGen) return false;
          throw new Error(handshake.reason);
        }

        const preservedLabel = cleanLabel ?? sanitizeLabel(existing?.label);
        const builtServer: ServerConfig = {
          kind: "local",
          name: trimmedAddress,
          ...(preservedLabel ? { label: preservedLabel } : {}),
          routes: [{ host: trimmedAddress, port }, ...fallbacks],
          token: trimmedToken,
        };
        const baseList = this.state.servers;
        const nextServers = upsertServer(baseList, builtServer);
        const stillCurrent = myGen === this.cancelGen;
        const persisted = await this.saveServers(nextServers, stillCurrent ? builtServer : this.state.server);
        if (!persisted) {
          if (myGen !== this.cancelGen) return false;
          throw new Error("Could not save server to secure storage.");
        }
        await this.clearServerOtaKeys(builtServer, baseList, Boolean(existing));
        if (existing && nextServers.length === 1) {
          await clearOtaServerState(this.deps.storage);
        }
        if (myGen !== this.cancelGen) {
          this.set({ servers: nextServers });
          return false;
        }
        this.set({
          phase: "ready",
          server: builtServer,
          servers: nextServers,
          launcherOpen: false,
          addServerOpen: false,
          connectError: null,
          pairError: null,
          drafts: this.restoreDraftsFor(builtServer),
        });
        this.syncChanges(this.state.snapshot);
        return true;
      } catch (error) {
        if (myGen !== this.cancelGen) return false;
        const errMsg = reason(error);
        this.tunnelDirty = true;
        this.acceptSnapshots = false;
        await this.deps.bridge.disconnect().catch(() => {});
        if (myGen !== this.cancelGen) {
          this.acceptSnapshots = true;
          return false;
        }
        const liveServers = this.state.servers;
        if (prev && liveServers.some((s) => serverKeyOf(s) === serverKeyOf(prev))) {
          await this.connectTarget(prev, {
            servers: liveServers,
            launcherOpen: false,
            initialError: errMsg,
            preservePairError: errMsg,
            myGen,
          });
        } else if (liveServers.length > 0) {
          this.acceptSnapshots = true;
          this.set({
            phase: "ready",
            server: null,
            servers: liveServers,
            launcherOpen: liveServers.length >= 2,
            connectError: errMsg,
            pairError: errMsg,
          });
        } else {
          this.acceptSnapshots = true;
          this.set({
            phase: "unpaired",
            server: null,
            servers: [],
            launcherOpen: false,
            connectError: errMsg,
            pairError: errMsg,
          });
        }
        return false;
      }
    }, { preempt: true });
  }

  /** Forgets the active server (switches to another saved server if any remain, or shows the gate). */
  async forget(): Promise<void> {
    const active = this.state.server;
    if (!active) return;
    await this.forgetServer(serverKeyOf(active));
  }

  /** Forgets a specific saved server by key; persists removal before deleting credentials. */
  async forgetServer(key: string): Promise<void> {
    const isCurrentlyActive = this.state.server !== null && serverKeyOf(this.state.server) === key;
    await this.enqueueLifecycle(async (myGen) => {
      const target = this.state.servers.find((s) => serverKeyOf(s) === key);
      if (!target) return;
      const isActive = this.state.server !== null && serverKeyOf(this.state.server) === key;

      if (!isActive) {
        const remaining = this.state.servers.filter((s) => serverKeyOf(s) !== key);
        const persisted = await this.saveServers(remaining, this.state.server);
        if (!persisted) {
          this.showToast("Could not remove server from secure storage.");
          return;
        }
        this.draftsByServer.delete(key);
        this.set({
          servers: remaining,
          launcherOpen: remaining.length >= 2 ? this.state.launcherOpen : false,
        });
        if (target.kind === "paired") {
          await this.deps.bridge.forgetPairing(pairingStorageIdOf(target)).catch(() => {});
        }
        await this.clearServerOtaKeys(target, remaining, false);
        const deviceId = await this.deps.storage.get("helyx.push.device").catch(() => null);
        if (deviceId) {
          this.showToast("Removed server. Revoke this device on that server to stop its alerts.");
        }
        return;
      }

      const deviceId = await this.deps.storage.get("helyx.push.device").catch(() => null);
      let unregisterFailed = false;
      if (deviceId && myGen === this.cancelGen) {
        this.tunnelDirty = true;
        const outcome = await this.awaitSend(() => this.deps.bridge.pushUnregister(deviceId), 3_000, myGen);
        if (!outcome.ok) unregisterFailed = true;
      }
      this.saveActiveDrafts();
      this.tunnelDirty = true;
      this.acceptSnapshots = false;
      await this.deps.bridge.disconnect().catch(() => {});

      const remaining = this.state.servers.filter((s) => serverKeyOf(s) !== key);
      const next = remaining[0] ?? null;
      const persisted = await this.saveServers(remaining, next);
      if (!persisted) {
        if (myGen === this.cancelGen) {
          await this.connectTarget(target, {
            servers: this.state.servers,
            launcherOpen: false,
            initialError: "Could not remove server from secure storage.",
            myGen,
          });
        } else {
          this.acceptSnapshots = true;
        }
        return;
      }

      // Publish the durable removal immediately and clear stale session state from the removed server
      // so a queued switch/forget can never observe or resurrect the forgotten server or its records.
      this.draftsByServer.delete(key);
      this.reset("connection");
      this.set({
        servers: remaining,
        server: null,
        launcherOpen: remaining.length >= 2 ? this.state.launcherOpen : false,
        ...clearedServerSessionState(),
      });
      if (target.kind === "paired") {
        await this.deps.bridge.forgetPairing(pairingStorageIdOf(target)).catch(() => {});
      }
      await this.clearServerOtaKeys(target, remaining, remaining.length === 0);
      if (remaining.length === 0) {
        await clearOtaServerState(this.deps.storage);
      }

      if (myGen !== this.cancelGen) {
        // A newer switch/pair/forget is queued next in `lifecycleQueue`; its `ensureSettled` will settle state.
        this.acceptSnapshots = true;
        return;
      }

      if (remaining.length === 0) {
        this.acceptSnapshots = true;
        this.set({
          phase: "unpaired",
          server: null,
          servers: [],
          launcherOpen: false,
          addServerOpen: false,
          serverGen: this.state.serverGen + 1,
          connectError: unregisterFailed
            ? "Signed out locally, but could not unregister push notifications on the server."
            : null,
          pairError: null,
        });
        return;
      }

      const openLauncher = remaining.length >= 2;
      await this.connectTarget(next!, {
        servers: remaining,
        launcherOpen: openLauncher,
        bumpServerGen: true,
        myGen,
      });
      if (unregisterFailed && myGen === this.cancelGen) {
        this.showToast("Removed server locally, but could not unregister push notifications on it.");
      }
    }, { preempt: isCurrentlyActive });
  }

  /** Sends a request and resolves at the outcome of its send, or with a failure after `timeoutMs`. */
  awaitSend(
    request: () => Promise<number>,
    timeoutMs: number,
    cancelAtGen?: number,
  ): Promise<{ ok: true } | { ok: false; reason: string }> {
    const startConnGen = this.connectionGen;
    if (cancelAtGen !== undefined && cancelAtGen !== this.cancelGen) {
      return Promise.resolve({ ok: false, reason: "cancelled" });
    }
    return new Promise((resolve) => {
      let send: number | undefined;
      let done = false;
      const early: Snapshot[] = [];
      const finish = (result: { ok: true } | { ok: false; reason: string }) => {
        if (done) return;
        done = true;
        stop();
        if (this.cancelWaiter === onCancel) this.cancelWaiter = null;
        this.deps.clearTimer(timer);
        resolve(result);
      };
      const onCancel = () => {
        if (cancelAtGen !== undefined && cancelAtGen !== this.cancelGen) {
          finish({ ok: false, reason: "cancelled" });
        }
      };
      if (cancelAtGen !== undefined) this.cancelWaiter = onCancel;
      const check = (snapshot: Snapshot) => {
        if (this.connectionGen !== startConnGen) {
          finish({ ok: false, reason: "Connection changed." });
          return;
        }
        if (send === undefined) {
          early.push(snapshot);
          if (early.length > 16) early.shift();
          return;
        }
        const outcome = snapshot.outcomes.find((o) => o.send === send && o.outcome.type !== "pending")?.outcome;
        if (outcome?.type === "ok") finish({ ok: true });
        else if (outcome?.type === "failed") finish({ ok: false, reason: outcome.reason });
      };
      const stop = this.subscribe(() => check(this.state.snapshot));
      const timer = this.deps.setTimer(() => finish({ ok: false, reason: "Request timed out." }), timeoutMs);
      request().then(
        (id) => {
          if (this.connectionGen !== startConnGen) {
            finish({ ok: false, reason: "Connection changed." });
            return;
          }
          send = id;
          early.forEach(check);
          early.length = 0;
        },
        (e) => finish({ ok: false, reason: reason(e) }),
      );
    });
  }

  /** The app came to the foreground: a socket that a suspend killed connects again. */
  appStateChanged(appState: string): void {
    if (appState !== "active" || !this.state.server) return;
    this.deps.bridge.becameActive().catch(() => {});
  }

  async registerPush(device: string, token: string, platform: string): Promise<void> {
    await this.deps.bridge.pushRegister(device, token, platform);
  }

  // Snapshots.

  private syncChanges(snapshot: Snapshot) {
    if (this.state.phase !== "ready" || !snapshot.connected) {
      if (this.lastChangesEpoch !== 0) {
        this.lastChangesEpoch = 0;
        this.changes.setActive(false);
      }
    } else if (this.lastChangesEpoch === 0) {
      this.lastChangesEpoch = snapshot.epoch || 1;
      this.changes.setActive(true);
    } else if (snapshot.epoch !== 0 && snapshot.epoch !== this.lastChangesEpoch) {
      this.lastChangesEpoch = snapshot.epoch;
      this.changes.reset();
    }
  }

  private onSnapshot(snapshot: Snapshot) {
    if (!this.acceptSnapshots) return;
    this.syncChanges(snapshot);
    const patch: Partial<AppState> = { snapshot };
    let pending = this.state.pending;
    let drafts = this.state.drafts;
    let optimistic = this.state.optimistic;
    for (const { send, outcome } of snapshot.outcomes) {
      const session = this.organizeSends.get(send);
      if (session !== undefined && outcome.type !== "pending") {
        this.organizeSends.delete(send);
        const { [session]: _, ...rest } = optimistic;
        optimistic = rest;
        if (outcome.type === "failed") this.showToast(outcome.reason, false);
      }
      const sent = pending.find((p) => p.send === send);
      if (!sent) {
        if (this.commandsSends.has(send)) {
          if (outcome.type !== "pending") {
            this.commandsSends.delete(send);
            if (outcome.type === "failed" && send === this.commandsSend) this.commandsSend = null;
          }
          continue;
        }
        if (this.mobileSends.has(send)) {
          if (outcome.type !== "pending") this.mobileSends.delete(send);
          continue;
        }
        if (session === undefined && outcome.type !== "pending") {
          if (this.commandsPendingIds > 0 || this.mobilePendingIds > 0) {
            this.earlyOutcomes.set(send, outcome);
            if (this.earlyOutcomes.size > 32) {
              const oldest = this.earlyOutcomes.keys().next().value;
              if (oldest !== undefined) this.earlyOutcomes.delete(oldest);
            }
          } else if (outcome.type === "failed") {
            this.showToast(outcome.reason, false);
          }
        }
        continue;
      }
      if (outcome.type === "pending") continue;
      pending = pending.filter((p) => p.send !== send);
      if (outcome.type === "failed") {
        drafts = { ...drafts, [sent.session]: joinDraft(sent.text, drafts[sent.session]) };
        this.showToast(`Not sent: ${outcome.reason}`, false);
      }
    }
    patch.pending = pending;
    patch.drafts = drafts;
    patch.optimistic = optimistic;
    this.applyReplies(snapshot, patch);
    this.replyListeners.forEach((l) => l(snapshot));
    const ended = this.trackTurn(snapshot, patch);
    this.set(patch);
    this.handshakeWaiter?.(snapshot);
    if (ended) this.turnEndListeners.forEach((l) => l(ended));
  }

  private applyReplies(snapshot: Snapshot, patch: Partial<AppState>) {
    for (const reply of snapshot.replies) {
      switch (reply.type) {
        case "aside":
          patch.asideAnswer = reply.text;
          break;
        case "handoff":
          patch.handoff = { prompt: reply.prompt, sourceSession: reply.sourceSession };
          break;
        case "sessionsSearch":
          patch.searchHits = reply.hits;
          break;
        case "custom":
          if (reply.op === "commands.list") {
            if (reply.send === this.commandsSend) {
              patch.commands = parseCommandsJson(reply.json);
            } else if (this.commandsPendingIds > 0) {
              this.earlyCommandReplies.set(reply.send, reply.json);
              if (this.earlyCommandReplies.size > 8) {
                const oldest = this.earlyCommandReplies.keys().next().value;
                if (oldest !== undefined) this.earlyCommandReplies.delete(oldest);
              }
            }
          }
          break;
      }
    }
  }

  /** Times the turn of the followed session, from the snapshot that starts it to the one that ends it. Gives the session of a turn that ended now. */
  private trackTurn(snapshot: Snapshot, patch: Partial<AppState>): string | null {
    const session = snapshot.session;
    const running = !!session?.running;
    if (running && this.state.turnStartedAt === null) {
      const rows = session!.rows;
      for (let i = rows.length - 1; i >= 0; i--) {
        const row = rows[i];
        if (row.type === "message" && row.message.role === "user") {
          this.turnKey = row.message.id;
          break;
        }
      }
      patch.turnStartedAt = this.deps.now();
    } else if (!running && this.state.turnStartedAt !== null) {
      if (this.turnKey) patch.durations = { ...this.state.durations, [this.turnKey]: this.deps.now() - this.state.turnStartedAt };
      patch.turnStartedAt = null;
      this.turnKey = null;
      return snapshot.followed;
    }
    return null;
  }

  // Threads.

  /** The threads of the snapshot with the optimistic marks applied. */
  threads(): Thread[] {
    const { optimistic } = this.state;
    return threadsOf(this.state.snapshot).map((t) => (optimistic[t.id] ? { ...t, inbox: { ...t.inbox, ...optimistic[t.id] } } : t));
  }

  async openThread(id: string): Promise<void> {
    if (this.state.snapshot.followed !== id) {
      this.reset("thread");
      this.set({ turnStartedAt: null, asideAnswer: null });
      this.turnKey = null;
    }
    await this.deps.bridge.follow(id).catch((e) => this.showToast(reason(e), false));
    const thread = this.threads().find((t) => t.id === id);
    if (thread?.inbox.unread) this.deps.bridge.organizeSession(id, { type: "markRead", seq: null }).catch(() => {});
  }

  async startThread(request: StartRequest): Promise<number | null> {
    try {
      const send = await startSessionFrom(this.deps.bridge, request);
      if (request.model) this.rememberModel(request.model);
      return send;
    } catch (error) {
      this.showToast(reason(error), false);
      return null;
    }
  }

  /** Sends the first prompt of a new thread, once the server follows it. */
  async afterStart(session: string, request: StartRequest): Promise<void> {
    if (request.prompt.trim()) await this.send(session, request.prompt, false);
  }

  /** Resolves with the session ID created by a specific `start` send ID; null on failure, timeout, or connection/server change. */
  waitForStarted(send: number, timeoutMs = 10_000): Promise<string | null> {
    const startConnGen = this.connectionGen;
    const startGen = this.state.serverGen;
    const matchIn = (snap: Snapshot): { done: true; session: string | null } | { done: false } => {
      for (const reply of snap.replies) {
        if (reply.type === "started" && reply.send === send) {
          return { done: true, session: reply.session };
        }
      }
      const failed = snap.outcomes.find((o) => o.send === send && o.outcome.type === "failed");
      if (failed) return { done: true, session: null };
      return { done: false };
    };
    const immediate = matchIn(this.state.snapshot);
    if (immediate.done) return Promise.resolve(immediate.session);
    return new Promise((resolve) => {
      let done = false;
      const finish = (id: string | null) => {
        if (done) return;
        done = true;
        stop();
        this.deps.clearTimer(timer);
        resolve(id);
      };
      const stop = this.subscribe(() => {
        if (this.connectionGen !== startConnGen || this.state.serverGen !== startGen) {
          finish(null);
          return;
        }
        const hit = matchIn(this.state.snapshot);
        if (hit.done) finish(hit.session);
      });
      const timer = this.deps.setTimer(() => finish(null), timeoutMs);
    });
  }

  // The composer.

  setDraft(session: string, text: string): void {
    this.set({ drafts: { ...this.state.drafts, [session]: text } });
  }

  /**
   * Sends the text of the composer: a prompt, a steer while a turn runs, or
   * a follow-up when `queue` is set. The draft clears at once and comes back
   * when the send fails.
   */
  async send(session: string, text: string, queue: boolean): Promise<number | null> {
    const body = text.trim();
    if (!body) return null;
    const running = this.state.snapshot.followed === session && !!this.state.snapshot.session?.running;
    const op: PendingSend["op"] = running ? (queue ? "followUp" : "steer") : "prompt";
    this.set({ drafts: { ...this.state.drafts, [session]: "" } });
    try {
      const send = await this.deps.bridge[op](session, body);
      this.set({ pending: [...this.state.pending, { send, session, text: body, op }] });
      return send;
    } catch (error) {
      this.set({ drafts: { ...this.state.drafts, [session]: joinDraft(body, this.state.drafts[session]) } });
      this.showToast(`Not sent: ${reason(error)}`, false);
      return null;
    }
  }

  async abort(session: string): Promise<void> {
    await this.deps.bridge.abort(session).catch((e) => this.showToast(reason(e), false));
  }

  async answer(session: string, askId: string, answer: AskAnswer): Promise<boolean> {
    try {
      await this.deps.bridge.answer(session, askId, answer);
      return true;
    } catch (error) {
      this.showToast(reason(error), false);
      return false;
    }
  }

  async setModel(session: string, model: string, effort: string | null): Promise<void> {
    this.rememberModel(model);
    this.set({ efforts: { ...this.state.efforts, [session]: effort } });
    await this.deps.bridge.setModelWithEffort(session, model, effort).catch((e) => this.showToast(reason(e), false));
  }

  async compact(session: string): Promise<void> {
    await this.deps.bridge.compact(session, "").catch((e) => this.showToast(reason(e), false));
  }

  async aside(session: string, question: string): Promise<void> {
    this.set({ asideAnswer: null });
    await this.deps.bridge.aside(session, question, null).catch((e) => this.showToast(reason(e), false));
  }

  async handoff(session: string, goal: string | null): Promise<void> {
    await this.deps.bridge.handoff(session, goal, null).catch((e) => this.showToast(reason(e), false));
  }

  /** Opens the New thread sheet with a prompt, as a handoff does. */
  draftNewThread(prompt: string): void {
    this.set({ handoff: { prompt, sourceSession: "" } });
  }

  clearHandoff(): void {
    this.set({ handoff: null });
  }

  async search(query: string): Promise<void> {
    if (!query.trim()) {
      this.set({ searchHits: null });
      return;
    }
    await this.deps.bridge.searchSessions(query, null, 20).catch(() => {});
  }

  /** Runs a product's background send whose failure should not show a global error toast. */
  async silentSend(run: () => Promise<number>): Promise<number> {
    this.mobilePendingIds += 1;
    try {
      const id = await run();
      this.earlyOutcomes.delete(id);
      this.mobileSends.add(id);
      return id;
    } finally {
      this.mobilePendingIds = Math.max(0, this.mobilePendingIds - 1);
      this.flushEarlyOutcomes();
    }
  }

  /** Fetches slash commands and skills for `(cwd, provider)`; older servers fail silently. */
  async loadCommands(cwd: string | null, provider: string | null): Promise<void> {
    if (this.state.phase !== "ready") return;
    const key = `${cwd ?? ""}\0${provider ?? ""}`;
    if (this.commandsKey !== key) {
      this.commandsKey = key;
      this.commandsSend = null;
      if (this.state.commands.length > 0) this.set({ commands: [] });
    }
    const conn = this.connectionGen;
    const req = ++this.commandsSeq;
    const params: { cwd?: string; provider?: string } = {};
    if (cwd) params.cwd = cwd;
    if (provider) params.provider = provider;
    this.commandsPendingIds += 1;
    try {
      const send = await this.deps.bridge.invokeOp("commands.list", JSON.stringify(params));
      if (conn !== this.connectionGen) return;
      const settled = this.earlyOutcomes.get(send);
      if (settled !== undefined) this.earlyOutcomes.delete(send);
      else this.commandsSends.add(send);
      const early = this.earlyCommandReplies.get(send);
      if (early !== undefined) this.earlyCommandReplies.delete(send);
      if (req !== this.commandsSeq || settled?.type === "failed") return;
      this.commandsSend = send;
      if (early !== undefined) this.set({ commands: parseCommandsJson(early) });
    } catch {
      // Older server or disconnected transport: keep empty list without toasting.
    } finally {
      this.commandsPendingIds = Math.max(0, this.commandsPendingIds - 1);
      this.flushEarlyOutcomes();
    }
  }

  /**
   * Sends a `mobile.manifest` or `mobile.health` request over the authenticated
   * WebSocket (`mobile_ota` extension) and resolves with the parsed manifest or
   * void for health reports.
   */
  mobileRequest(
    platform: string,
    health?: { version: string; status: HealthStatus; reason?: string },
  ): Promise<unknown> {
    const startKey = this.state.server ? serverKeyOf(this.state.server) : null;
    const conn = this.connectionGen;
    const op = health ? "mobile.health" : "mobile.manifest";
    const params = health
      ? { version: health.version, status: health.status, ...(health.reason ? { reason: health.reason } : {}) }
      : { platform };

    return new Promise((resolve, reject) => {
      let send: number | undefined;
      let done = false;
      const early: Snapshot[] = [];
      const finish = (err?: string, value?: unknown) => {
        if (done) return;
        done = true;
        // Keep `send` in `mobileSends` until its terminal outcome arrives (or
        // the connection resets) so a late failure after the 12s timeout never
        // pops a spurious toast.
        stop();
        this.deps.clearTimer(timer);
        if (err) reject(new Error(err));
        else resolve(value);
      };
      const check = (snapshot: Snapshot) => {
        const curKey = this.state.server ? serverKeyOf(this.state.server) : null;
        if (startKey !== curKey || conn !== this.connectionGen) return finish("The server changed.");
        if (send === undefined) {
          early.push(snapshot);
          if (early.length > 16) early.shift();
          return;
        }
        const outcome = snapshot.outcomes.find((o) => o.send === send && o.outcome.type !== "pending")?.outcome;
        if (outcome?.type === "failed") return finish(outcome.reason);
        if (health && outcome?.type === "ok") return finish();
        for (const reply of snapshot.replies) {
          if (reply.type === "custom" && reply.op === "mobile.manifest" && reply.send === send) {
            try {
              return finish(undefined, JSON.parse(reply.json));
            } catch {
              return finish("Invalid mobile manifest.");
            }
          }
        }
      };
      const stop = this.subscribe(() => check(this.state.snapshot));
      const timer = this.deps.setTimer(() => finish("Mobile request timed out."), 12_000);
      this.mobilePendingIds += 1;
      this.deps.bridge
        .invokeOp(op, JSON.stringify(params))
        .then(
          (id) => {
            this.mobilePendingIds = Math.max(0, this.mobilePendingIds - 1);
            if (!done) {
              send = id;
              const earlyOutcome = this.earlyOutcomes.get(id);
              if (earlyOutcome !== undefined) this.earlyOutcomes.delete(id);
              else this.mobileSends.add(id);
              early.forEach(check);
              early.length = 0;
              if (!done && earlyOutcome?.type === "failed") finish(earlyOutcome.reason);
              else if (!done && health && earlyOutcome?.type === "ok") finish();
            }
            this.flushEarlyOutcomes();
          },
          (e) => {
            this.mobilePendingIds = Math.max(0, this.mobilePendingIds - 1);
            this.flushEarlyOutcomes();
            finish(reason(e));
          },
        );
    });
  }

  private flushEarlyOutcomes() {
    if (this.commandsPendingIds === 0 && this.mobilePendingIds === 0 && this.earlyOutcomes.size > 0) {
      const leftover = [...this.earlyOutcomes.values()];
      this.earlyOutcomes.clear();
      for (const outcome of leftover) {
        if (outcome.type === "failed") this.showToast(outcome.reason, false);
      }
    }
  }

  // Triage, with undo.

  /** Pins, snoozes, settles, or archives a thread; shows the Undo toast for 5 seconds. */
  async organize(session: string, action: OrganizeAction, label: string): Promise<void> {
    const nowSeconds = Math.floor(this.deps.now() / 1000);
    this.set({ optimistic: { ...this.state.optimistic, [session]: { ...this.state.optimistic[session], ...inboxPatch(action, nowSeconds) } } });
    try {
      const send = await this.deps.bridge.organizeSession(session, action);
      this.organizeSends.set(send, session);
    } catch (error) {
      const { [session]: _, ...rest } = this.state.optimistic;
      this.set({ optimistic: rest });
      this.showToast(reason(error), false);
      return;
    }
    const inverse = INVERSE[action.type];
    if (inverse) this.offerUndo(label, () => void this.organizeQuietly(session, inverse));
  }

  private async organizeQuietly(session: string, action: OrganizeAction) {
    const nowSeconds = Math.floor(this.deps.now() / 1000);
    this.set({ optimistic: { ...this.state.optimistic, [session]: { ...this.state.optimistic[session], ...inboxPatch(action, nowSeconds) } } });
    try {
      const send = await this.deps.bridge.organizeSession(session, action);
      this.organizeSends.set(send, session);
    } catch (error) {
      const { [session]: _, ...rest } = this.state.optimistic;
      this.set({ optimistic: rest });
      this.showToast(reason(error), false);
    }
  }

  /** Shows `label` with an Undo button for 5 seconds; `run` is the undo. */
  offerUndo(label: string, run: () => void) {
    if (this.undoEntry) this.deps.clearTimer(this.undoEntry.timer);
    const timer = this.deps.setTimer(() => {
      this.undoEntry = null;
      if (this.state.toast?.undo) this.set({ toast: null });
    }, UNDO_MS);
    this.undoEntry = { run, timer };
    this.showToast(label, true);
  }

  /** Runs the undo of the toast, while it shows. */
  undo(): boolean {
    const entry = this.undoEntry;
    if (!entry) return false;
    this.deps.clearTimer(entry.timer);
    this.undoEntry = null;
    this.set({ toast: null });
    entry.run();
    return true;
  }

  /** Shows a line for 5 seconds; accepts `true` for internal undo or a `ToastAction` button. */
  showToast(text: string, actionOrUndo: boolean | ToastAction = false) {
    if (this.toastTimer !== null) this.deps.clearTimer(this.toastTimer);
    this.toastTimer = null;
    const undo = actionOrUndo === true;
    const action = typeof actionOrUndo === "object" && actionOrUndo !== null ? actionOrUndo : undefined;
    const toast: Toast = { id: ++this.toastId, text, undo, action };
    if (!undo) {
      this.toastTimer = this.deps.setTimer(() => {
        this.toastTimer = null;
        if (this.state.toast?.id === toast.id) this.set({ toast: null });
      }, UNDO_MS);
    }
    this.state = { ...this.state, toast };
    this.listeners.forEach((l) => l());
  }

  /** Runs a toast's custom action once and dismisses the toast. */
  runToastAction(id: number): boolean {
    const current = this.state.toast;
    if (!current || current.id !== id || !current.action) return false;
    const action = current.action;
    if (this.toastTimer !== null) {
      this.deps.clearTimer(this.toastTimer);
      this.toastTimer = null;
    }
    this.set({ toast: null });
    Promise.resolve()
      .then(() => action.onClick())
      .catch((error) => this.showToast(reason(error), false));
    return true;
  }

  dismissToast(): void {
    if (this.toastTimer !== null) {
      this.deps.clearTimer(this.toastTimer);
      this.toastTimer = null;
    }
    this.set({ toast: null });
  }

  /** Registers active shell navigation callbacks so every ShellContext (including turn-end hooks and sheets) can navigate. */
  setShellNav(nav: ShellNav | null): void {
    if (this.shellNav === nav) return;
    this.shellNav = nav;
    this.set({ shellNavVersion: this.state.shellNavVersion + 1 });
  }

  getShellNav(): ShellNav | null {
    return this.shellNav;
  }

  // Preferences.

  rememberModel(ref: string): void {
    this.saveModels(touchRecent(this.state.modelMemory, ref));
  }

  togglePinnedModel(ref: string): void {
    this.saveModels(togglePin(this.state.modelMemory, ref));
  }

  private saveModels(memory: ModelMemory) {
    this.set({ modelMemory: memory });
    this.deps.storage.set(MODELS_KEY, JSON.stringify(memory)).catch(() => {});
  }

  setAppearance(appearance: Appearance): void {
    this.set({ appearance });
    this.deps.storage.set(APPEARANCE_KEY, appearance).catch(() => {});
  }
}

function parseCommandsJson(json: string): SlashCommand[] {
  try {
    const parsed = JSON.parse(json) as { commands?: unknown };
    return parseSlashCommands(parsed?.commands);
  } catch {
    return [];
  }
}

function joinDraft(a: string, b: string | undefined, separator = "\n"): string {
  if (!b) return a;
  if (!a) return b;
  return `${a}${separator}${b}`;
}

export function dedupeRoutes(routes: Route[]): Route[] {
  const seen = new Set<string>();
  const out: Route[] = [];
  for (const r of routes) {
    const host = r.host.trim().toLowerCase();
    if (!host) continue;
    const key = `${host}:${r.port}`;
    if (seen.has(key)) continue;
    seen.add(key);
    out.push({ host, port: r.port });
  }
  return out;
}

interface SavedServers {
  version: 1;
  activeKey: string | null;
  servers: ServerConfig[];
}

function clearedServerSessionState(): Pick<
  AppState,
  | "snapshot"
  | "drafts"
  | "pending"
  | "optimistic"
  | "durations"
  | "turnStartedAt"
  | "asideAnswer"
  | "handoff"
  | "searchHits"
  | "efforts"
  | "commands"
> {
  return {
    snapshot: EMPTY_SNAPSHOT,
    drafts: {},
    pending: [],
    optimistic: {},
    durations: {},
    turnStartedAt: null,
    asideAnswer: null,
    handoff: null,
    searchHits: null,
    efforts: {},
    commands: [],
  };
}

function upsertServer(servers: readonly ServerConfig[], next: ServerConfig): ServerConfig[] {
  const key = serverKeyOf(next);
  const idx = servers.findIndex((s) => serverKeyOf(s) === key);
  if (idx >= 0) {
    return servers.map((s, i) => (i === idx ? next : s));
  }
  return [...servers, next].slice(0, MAX_SAVED_SERVERS);
}

function isValidServerConfig(value: unknown): value is ServerConfig {
  if (!value || typeof value !== "object") return false;
  const v = value as Partial<ServerConfig>;
  if ((v.kind !== "paired" && v.kind !== "local") || typeof v.name !== "string" || !v.name.trim()) return false;
  if (v.label !== undefined && typeof v.label !== "string") return false;
  if (v.legacyOtaScope !== undefined && typeof v.legacyOtaScope !== "string") return false;
  if (v.kind === "paired") {
    const p = v as { pin?: unknown; storageId?: unknown };
    if (p.pin !== undefined && typeof p.pin !== "string") return false;
    if (p.storageId !== undefined && typeof p.storageId !== "string") return false;
  }
  if (!Array.isArray(v.routes) || v.routes.length === 0) return false;
  if (v.kind === "local" && typeof (v as { token?: unknown }).token !== "string") return false;
  return v.routes.every(
    (r) =>
      r &&
      typeof r === "object" &&
      typeof r.host === "string" &&
      r.host.trim().length > 0 &&
      typeof r.port === "number" &&
      Number.isInteger(r.port) &&
      r.port >= 0 &&
      r.port <= 65_535,
  );
}

function parseServer(text: string | null): ServerConfig | null {
  if (!text) return null;
  try {
    const value: unknown = JSON.parse(text);
    return isValidServerConfig(value) ? value : null;
  } catch {
    return null;
  }
}

function loadSavedServers(
  serversRaw: string | null,
  legacyRaw: string | null,
): { servers: ServerConfig[]; activeKey: string | null; migratedLegacy: boolean } {
  // Versioned `helyx.servers` is authoritative whenever it parses as a valid list
  // (including an explicit empty list `[]`), so a stale `helyx.server` key can never
  // resurrect a forgotten server on restart.
  if (serversRaw) {
    try {
      const parsed = JSON.parse(serversRaw) as Partial<SavedServers>;
      if (Array.isArray(parsed?.servers)) {
        const seen = new Set<string>();
        const servers: ServerConfig[] = [];
        for (const entry of parsed.servers) {
          if (!isValidServerConfig(entry)) continue;
          const key = serverKeyOf(entry);
          if (seen.has(key)) continue;
          seen.add(key);
          servers.push(entry);
          if (servers.length >= MAX_SAVED_SERVERS) break;
        }
        const activeKey = typeof parsed.activeKey === "string" ? parsed.activeKey : null;
        return { servers, activeKey, migratedLegacy: false };
      }
    } catch {
      // Fall through to legacy single-server key.
    }
  }
  const legacy = parseServer(legacyRaw);
  if (legacy) {
    return { servers: [legacy], activeKey: serverKeyOf(legacy), migratedLegacy: true };
  }
  return { servers: [], activeKey: null, migratedLegacy: false };
}

// React.

const StoreContext = createContext<Store | null>(null);

export const StoreProvider = StoreContext.Provider;

export function useStore(): Store {
  const store = useContext(StoreContext);
  if (!store) throw new Error("useStore needs a StoreProvider");
  return store;
}

/** The state of the store; the view draws again on each change. */
export function useAppState(): AppState {
  const store = useStore();
  return useSyncExternalStore(store.subscribe, store.getState);
}
