// Deep-link parsing and server resolution for Helyx Mobile:
// - `helyx://pair?link=...` -> pairing confirmation
// - `helyx://thread/<id>[?server=...]` -> open thread
// - `helyx://server/<name>[?screen=<screenId>]` -> switch directly to a paired app (iOS Shortcuts)

import { parsePairLink } from "./pairing";
import { findServerByQuery, sanitizeLabel, serverDisplayName, serverKeyOf, type ServerConfig, type Store } from "./store";

const MAX_URL_BYTES = 4_096;
const MAX_NAME_BYTES = 256;
const CONTROL_CHAR_RE = /[\u0000-\u001f\u007f]/;
const SCREEN_ID_RE = /^[A-Za-z0-9._-]{1,64}$/;

export type DeepLink =
  | { kind: "pair"; url: string }
  | { kind: "thread"; id: string; server?: string }
  | { kind: "server"; name: string; screen?: string };

/** Parses a `helyx://` deep link into a typed action, or `null` if unsupported/malformed. */
export function parseDeepLink(url: string): DeepLink | null {
  if (typeof url !== "string" || url.length === 0 || url.length > MAX_URL_BYTES) return null;
  if (url.startsWith("helyx://pair?")) {
    return { kind: "pair", url };
  }

  const threadMatch = /^helyx:\/\/thread\/([^/?#]+)(?:\?([^#]*))?(?:#.*)?$/.exec(url);
  if (threadMatch) {
    try {
      const id = decodeURIComponent(threadMatch[1]).trim();
      if (!id || CONTROL_CHAR_RE.test(id)) return null;
      const server = parseQueryParam(threadMatch[2] ?? "", "server");
      return server && server.length <= MAX_NAME_BYTES && !CONTROL_CHAR_RE.test(server)
        ? { kind: "thread", id, server }
        : { kind: "thread", id };
    } catch {
      return null;
    }
  }

  const serverMatch = /^helyx:\/\/server\/([^/?#]+)(?:\/)?(?:\?([^#]*))?(?:#.*)?$/.exec(url);
  if (serverMatch) {
    try {
      const name = decodeURIComponent(serverMatch[1]).trim();
      if (!name || name.length > MAX_NAME_BYTES || CONTROL_CHAR_RE.test(name)) return null;
      const rawScreen = parseQueryParam(serverMatch[2] ?? "", "screen");
      const screen = rawScreen && SCREEN_ID_RE.test(rawScreen) ? rawScreen : undefined;
      return screen ? { kind: "server", name, screen } : { kind: "server", name };
    } catch {
      return null;
    }
  }

  return null;
}

function parseQueryParam(query: string, targetKey: string): string | undefined {
  if (!query) return undefined;
  for (const part of query.split("&")) {
    const eq = part.indexOf("=");
    if (eq <= 0) continue;
    if (part.slice(0, eq) !== targetKey) continue;
    try {
      const value = decodeURIComponent(part.slice(eq + 1).replace(/\+/g, " ")).trim();
      if (value) return value;
    } catch {
      return undefined;
    }
  }
  return undefined;
}

/**
 * Resolves a `helyx://server/<name>` or `?server=` target against saved servers.
 */
export const findServerByDeepLink = findServerByQuery;

/** Builds a stable, copyable `helyx://server/...` Shortcut URL for a saved server. */
export function serverShortcutUrl(
  server: ServerConfig,
  allServers?: readonly ServerConfig[],
): string {
  const display = serverDisplayName(server);
  const key = serverKeyOf(server);
  const lower = display.toLowerCase();
  const hasExplicitLabel = Boolean(sanitizeLabel(server.label));
  const ambiguous =
    Array.isArray(allServers) &&
    allServers.filter((s) => serverDisplayName(s).toLowerCase() === lower).length > 1;
  const resolvesToSelf =
    !Array.isArray(allServers) ||
    (() => {
      const hit = findServerByQuery(allServers, display);
      return hit !== null && serverKeyOf(hit) === key;
    })();
  // Use canonical serverKey whenever the server has no explicit app label (peer names like "iphone"
  // can change on auto-label), display names collide, or the display name resolves to another server
  // (e.g. a label equal to another server's certificate pin).
  const target =
    (!hasExplicitLabel && server.kind === "paired" && server.pin) || ambiguous || !resolvesToSelf
      ? key
      : display;
  return `helyx://server/${encodeURIComponent(target)}`;
}

export type PendingNav =
  | { token: number; kind: "screen"; serverKey: string; screen: string }
  | { token: number; kind: "thread"; serverKey: string; id: string };

export interface DeepLinkUiHost {
  alert(title: string, message: string): void;
  confirmPair(opts: { body: string; destructive: boolean; onConfirm: () => void }): void;
  confirmUnscopedThread(opts: {
    activeDisplayName: string;
    onSwitchApp: () => void;
    onOpenHere: () => void;
  }): void;
}

export interface ConsumePendingNavEnv {
  showLauncher: boolean;
  isThreads: boolean;
  hasScreen: (id: string) => boolean;
  isThreadsNavReady: () => boolean;
  navigateThread: (id: string) => void;
}

export interface DeepLinkCoordinator {
  subscribe: (listener: () => void) => () => void;
  getPending: () => PendingNav | null;
  handleUrl: (rawUrl: string, opts?: { fromInitialLaunch?: boolean }) => void;
  flushQueued: () => void;
  consumePending: (env: ConsumePendingNavEnv) => boolean;
}

/**
 * Pure, observable coordinator for Mobile deep links (`helyx://pair`, `helyx://server`,
 * `helyx://thread`) and notification taps. Subscribed by `Root` via `useSyncExternalStore`
 * so warm links on an already-active server always trigger navigation, repeated taps use
 * monotonic tokens so cancelled switches never clear newer targets, cold launches reuse
 * `boot()`'s active connection, and unscoped alerts with 2+ servers require confirmation.
 */
export function createDeepLinkCoordinator(store: Store, ui: DeepLinkUiHost): DeepLinkCoordinator {
  let pending: PendingNav | null = null;
  let queuedUrl: { url: string; fromInitialLaunch: boolean } | null = null;
  let nextToken = 1;
  let latestSwitchToken = 0;
  const listeners = new Set<() => void>();

  const emit = () => {
    for (const l of listeners) l();
  };

  const setPending = (next: PendingNav | null) => {
    if (pending === next) return;
    pending = next;
    emit();
  };

  const clearPendingIfToken = (token: number) => {
    if (pending?.token === token) setPending(null);
  };

  const queueOrSwitchServer = (
    targetServer: ServerConfig,
    opts: { screen?: string; threadId?: string; fromInitialLaunch?: boolean },
  ) => {
    const key = serverKeyOf(targetServer);
    const token = ++nextToken;
    latestSwitchToken = token;
    const targetNav: PendingNav | null = opts.screen
      ? { token, kind: "screen", serverKey: key, screen: opts.screen }
      : opts.threadId
        ? { token, kind: "thread", serverKey: key, id: opts.threadId }
        : null;
    store.setAddServerOpen(false);
    if (store.isActiveAndReady(key) || (opts.fromInitialLaunch && store.isActiveOrConnecting(key))) {
      store.setLauncherOpen(false);
      setPending(targetNav);
      return;
    }
    // Switching servers or reconnecting a disconnected server: defer queuing `pending`
    // until `selectServer` finishes so the outgoing Canvas/NavigationContainer never
    // consumes the navigation target before remounting.
    setPending(null);
    void store.selectServer(key).then((ok) => {
      if (ok && latestSwitchToken === token) {
        setPending(targetNav);
      }
    });
  };

  const dispatchUrl = (rawUrl: string, opts?: { fromInitialLaunch?: boolean }) => {
    const link = parseDeepLink(rawUrl);
    if (!link) return;

    if (link.kind === "pair") {
      const parsed = parsePairLink(link.url);
      if (!parsed.ok) {
        ui.alert("Invalid pairing link", parsed.reason);
        return;
      }
      const existing = store.getState().servers;
      const matched = existing.find((s) => s.kind === "paired" && s.pin === parsed.value.pin);
      const target = `${matched ? serverDisplayName(matched) : parsed.value.name} (${parsed.value.host}:${parsed.value.port})`;
      const body = matched
        ? `Update saved pairing for ${target}?`
        : existing.length > 0
          ? `Add ${target} to your paired servers?`
          : `Pair this device with ${target}?`;
      ui.confirmPair({
        body,
        destructive: Boolean(matched),
        onConfirm: () => {
          void store.pair(link.url).then((ok) => {
            if (!ok && store.getState().phase === "ready") {
              ui.alert(
                "Invalid pairing link",
                store.getState().pairError ?? store.getState().connectError ?? "The pairing link is not valid.",
              );
            }
          });
        },
      });
      return;
    }

    if (link.kind === "server") {
      const currentState = store.getState();
      const match = findServerByDeepLink(currentState.servers, link.name);
      if (!match) {
        ui.alert("Server not found", `No paired server named "${link.name}" was found on this device.`);
        if (currentState.servers.length >= 2) store.setLauncherOpen(true);
        return;
      }
      queueOrSwitchServer(match, { screen: link.screen, fromInitialLaunch: opts?.fromInitialLaunch });
      return;
    }

    if (link.kind === "thread") {
      const currentState = store.getState();
      if (link.server) {
        const match = findServerByDeepLink(currentState.servers, link.server);
        if (!match) {
          ui.alert("Server not found", `No paired server named "${link.server}" was found on this device.`);
          return;
        }
        queueOrSwitchServer(match, { threadId: link.id, fromInitialLaunch: opts?.fromInitialLaunch });
        return;
      }
      // Unscoped thread link/notification: with multiple saved servers, never send
      // `follow(id)` to an arbitrary active server without explicit user confirmation.
      if (currentState.servers.length >= 2) {
        const active = currentState.server;
        if (!active) {
          store.setLauncherOpen(true);
          store.showToast("Select a server to view its threads.");
          return;
        }
        const activeKey = serverKeyOf(active);
        ui.confirmUnscopedThread({
          activeDisplayName: serverDisplayName(active),
          onSwitchApp: () => {
            store.setAddServerOpen(false);
            store.setLauncherOpen(true);
          },
          onOpenHere: () => {
            store.setAddServerOpen(false);
            store.setLauncherOpen(false);
            setPending({ token: ++nextToken, kind: "thread", serverKey: activeKey, id: link.id });
          },
        });
        return;
      }
      const sole = currentState.server ?? currentState.servers[0];
      if (!sole) return;
      store.setAddServerOpen(false);
      store.setLauncherOpen(false);
      setPending({ token: ++nextToken, kind: "thread", serverKey: serverKeyOf(sole), id: link.id });
    }
  };

  return {
    subscribe: (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    getPending: () => pending,
    handleUrl: (rawUrl, opts) => {
      if (store.getState().phase === "booting") {
        queuedUrl = { url: rawUrl, fromInitialLaunch: Boolean(opts?.fromInitialLaunch) };
      } else {
        dispatchUrl(rawUrl, opts);
      }
    },
    flushQueued: () => {
      if (store.getState().phase === "booting" || !queuedUrl) return;
      const next = queuedUrl;
      queuedUrl = null;
      dispatchUrl(next.url, { fromInitialLaunch: next.fromInitialLaunch });
    },
    consumePending: (env) => {
      const cur = pending;
      const state = store.getState();
      if (!cur || env.showLauncher || state.phase !== "ready" || !state.server) return false;
      if (!state.servers.some((s) => serverKeyOf(s) === cur.serverKey)) {
        clearPendingIfToken(cur.token);
        return false;
      }
      if (serverKeyOf(state.server) !== cur.serverKey) return false;

      if (cur.kind === "screen") {
        const nav = store.getShellNav();
        if (nav && env.hasScreen(cur.screen)) {
          clearPendingIfToken(cur.token);
          nav.openScreen(cur.screen);
          return true;
        }
        return false;
      }

      if (env.isThreads) {
        if (env.isThreadsNavReady()) {
          clearPendingIfToken(cur.token);
          void store.openThread(cur.id);
          env.navigateThread(cur.id);
          return true;
        }
        return false;
      }

      const nav = store.getShellNav();
      if (nav?.openThread) {
        clearPendingIfToken(cur.token);
        nav.openThread(cur.id);
        return true;
      }
      return false;
    },
  };
}
