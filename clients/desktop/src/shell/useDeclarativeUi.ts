// Auto-discovers declarative `Helyx.UI` screens from `ui.screens` on Desktop
// using the single-owner `startDeclarativeUiDiscovery` runner, preserving stable
// screen component identity across `helyx.product` reloads.

import { createElement, useEffect, useMemo, useRef, useState, type ComponentType } from "react";
import type { ChangesClient } from "../../../shared/changes";
import {
  startDeclarativeUiDiscovery,
  type UiScreenMeta,
  type UiScreensReply,
} from "../../../shared/ui";
import type { Bridge } from "../lib/bridge";
import type { DesktopState } from "../lib/types";
import { desktopUiIcon } from "./declarativeIcons";
import { DeclarativeScreenView } from "./DeclarativeScreen";
import type { Product, ScreenContribution, ShellApi } from "./regions";
import { WebSurfaceScreen } from "./WebSurfaceScreen";

export function buildDeclarativeDesktopProduct(
  reply: UiScreensReply,
  componentCache: Map<string, ComponentType<{ api: ShellApi }>>,
  metaByIdRef: { current: Record<string, UiScreenMeta> },
): Product | null {
  if (reply.screens.length === 0) return null;

  const lookupTopics = (id: string): readonly string[] => metaByIdRef.current[id]?.topics ?? [];

  const screens: ScreenContribution[] = reply.screens.map((meta) => {
    const renderer = meta.renderer === "web" ? "web" : "declarative";
    const cacheKey = `${meta.id}:${renderer}`;
    let Comp = componentCache.get(cacheKey);
    if (!Comp) {
      const screenId = meta.id;
      if (renderer === "web") {
        Comp = function DesktopWebSurface({ api }: { api: ShellApi }) {
          const cur = metaByIdRef.current[screenId];
          return createElement(WebSurfaceScreen, {
            screenId,
            title: cur?.title ?? screenId,
            rev: cur?.rev ?? null,
            ops: cur?.ops ?? [],
            topics: cur?.topics ?? [],
            chrome: cur?.chrome ?? "default",
            api,
          });
        };
      } else {
        Comp = function DeclarativeScreen({ api }: { api: ShellApi }) {
          return createElement(DeclarativeScreenView, {
            screenId,
            initialTopics: lookupTopics(screenId),
            getScreenTopics: lookupTopics,
            api,
          });
        };
      }
      componentCache.set(cacheKey, Comp);
    }
    return {
      id: meta.id,
      title: meta.title,
      icon: desktopUiIcon(meta.icon),
      hidden: meta.hidden,
      badge: meta.badge !== undefined ? () => meta.badge! : undefined,
      component: Comp,
    };
  });

  return {
    id: "helyx.ui",
    name: reply.title,
    workspace: reply.workspace,
    chat: reply.chat,
    screens,
  };
}

/**
 * Composes custom Desktop products with a discovered declarative `Helyx.UI` product.
 * Custom screens win on ID collision so products can progressively mix custom and declarative screens.
 */
export function mergeDesktopProducts(customProducts: Product[], declarative: Product | null): Product[] {
  if (!declarative) return customProducts;
  if (customProducts.length === 0) return [declarative];
  const customScreenIds = new Set(customProducts.flatMap((p) => (p.screens ?? []).map((s) => s.id)));
  const extraScreens = (declarative.screens ?? []).filter((s) => !customScreenIds.has(s.id));
  if (extraScreens.length === 0) return customProducts;
  return [...customProducts, { ...declarative, screens: extraScreens }];
}

function activeServerKeyOf(state: DesktopState): string {
  if (state.active_server.kind === "paired") {
    return `paired:${state.active_server.name}:${state.active_server.address}:${state.active_server.pin ?? ""}`;
  }
  return `local:${state.data_dir ?? ""}`;
}

/**
 * Ensures the connected tunnel identity matches `state.active_server` before enabling
 * declarative screens, preventing Server A's drafts from submitting to Server B if the
 * tunnel connects ahead of a host `active_server` update.
 */
function tunnelMatchesActiveServer(state: DesktopState): boolean {
  if (state.server.kind !== "connected") return false;
  if (state.active_server.kind === "local") {
    return state.server.remote === null && !state.server.pin;
  }
  if (state.server.remote === null) return false;
  if (state.active_server.pin && state.server.pin && state.active_server.pin !== state.server.pin) {
    return false;
  }
  return true;
}

export function useDeclarativeUi(
  bridge: Bridge,
  enabled: boolean,
  changes: ChangesClient,
): Product | null {
  const [entry, setEntry] = useState<{ serverKey: string; reply: UiScreensReply | null } | null>(
    null,
  );
  const [activeServerKey, setActiveServerKey] = useState<string | null>(null);
  const [conn, setConn] = useState<{ serverKey: string; epochKey: string } | null>(null);
  const lastServerKeyRef = useRef<string | null>(null);
  const lastConnectedPinRef = useRef<string | null>(null);
  const replyRef = useRef<UiScreensReply | null>(null);
  const componentCacheRef = useRef<Map<string, ComponentType<{ api: ShellApi }>>>(new Map());
  const metaByIdRef = useRef<Record<string, UiScreenMeta>>({});

  useEffect(() => {
    if (!enabled) {
      setConn(null);
      setActiveServerKey(null);
      setEntry(null);
      replyRef.current = null;
      lastServerKeyRef.current = null;
      lastConnectedPinRef.current = null;
      componentCacheRef.current.clear();
      metaByIdRef.current = {};
      return;
    }

    let live = true;
    const clearCached = () => {
      replyRef.current = null;
      componentCacheRef.current.clear();
      metaByIdRef.current = {};
      setEntry(null);
    };

    const take = (state: DesktopState) => {
      if (!live) return;
      const serverKey = activeServerKeyOf(state);
      const serverChanged =
        lastServerKeyRef.current !== null && lastServerKeyRef.current !== serverKey;
      lastServerKeyRef.current = serverKey;
      setActiveServerKey(serverKey);
      if (serverChanged) {
        lastConnectedPinRef.current = null;
        clearCached();
      }

      if (state.server.kind !== "connected") {
        setConn(null);
        return;
      }
      const pinChanged =
        lastConnectedPinRef.current !== null &&
        Boolean(state.server.pin) &&
        lastConnectedPinRef.current !== state.server.pin;
      if (!tunnelMatchesActiveServer(state) || pinChanged) {
        lastConnectedPinRef.current = null;
        clearCached();
        setConn(null);
        return;
      }
      if (state.server.pin) lastConnectedPinRef.current = state.server.pin;
      const epochKey = `${serverKey}:${state.server.remote ?? ""}:${state.server.pin ?? ""}:${state.server_epoch ?? ""}`;
      setConn((prev) => (prev && prev.epochKey === epochKey ? prev : { serverKey, epochKey }));
    };

    let off: (() => void) | null = null;
    bridge.getSnapshot().then(take, () => {});
    bridge.onState(take).then(
      (unlisten) => {
        if (live) off = unlisten;
        else unlisten();
      },
      () => {},
    );

    return () => {
      live = false;
      off?.();
    };
  }, [bridge, enabled]);

  useEffect(() => {
    if (!enabled || !conn) return;

    const serverKey = conn.serverKey;
    return startDeclarativeUiDiscovery({
      invoke: (op, params, opts) => bridge.invoke(op, params, opts),
      changes,
      initialReply: replyRef.current,
      onReply: (next) => {
        replyRef.current = next;
        const map: Record<string, UiScreenMeta> = {};
        if (next) {
          for (const s of next.screens) map[s.id] = s;
        }
        metaByIdRef.current = map;
        setEntry({ serverKey, reply: next });
      },
    });
  }, [bridge, enabled, conn, changes]);

  const activeReply =
    enabled && entry && activeServerKey !== null && entry.serverKey === activeServerKey
      ? entry.reply
      : null;

  return useMemo(() => {
    if (!activeReply) return null;
    const map: Record<string, UiScreenMeta> = {};
    for (const s of activeReply.screens) map[s.id] = s;
    metaByIdRef.current = map;
    return buildDeclarativeDesktopProduct(activeReply, componentCacheRef.current, metaByIdRef);
  }, [activeReply]);
}
