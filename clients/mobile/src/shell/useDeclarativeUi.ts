// React hook for auto-discovering declarative `Helyx.UI` screens on Mobile.
// Keeps the last discovered screens across brief same-server disconnects so
// CanvasRoot never drops tabs/back-stacks/drafts, and clears immediately when
// `serverGen` changes (server replacement or forget) or Safe Mode activates.

import { createElement, useEffect, useMemo, useRef, useState, type ComponentType } from "react";
import type { UiScreenMeta, UiScreensReply } from "../../../shared/ui";
import {
  buildDeclarativeMobileProduct,
  fetchDeclarativeScreens,
  mergeMobileProducts,
  startMobileDeclarativeDiscovery,
} from "../lib/declarativeUi";
import { serverKeyOf, type AppState, type Store } from "../lib/store";
import type { Product, ShellContext } from "./contributions";
import { MobileDeclarativeScreenView, type MobileWidgetRegistry } from "./DeclarativeScreen";
import { MobileWebSurfaceScreen } from "./WebSurfaceScreen";

export {
  buildDeclarativeMobileProduct,
  fetchDeclarativeScreens,
  mergeMobileProducts,
  startMobileDeclarativeDiscovery,
};

export function useDeclarativeUi(
  store: Store,
  state: AppState,
  enabled: boolean,
  widgets?: MobileWidgetRegistry,
): Product | null {
  const [entry, setEntry] = useState<{ serverGen: number; reply: UiScreensReply | null }>({
    serverGen: state.serverGen,
    reply: null,
  });
  const replyRef = useRef<UiScreensReply | null>(null);
  const lastServerGenRef = useRef<number>(state.serverGen);
  const componentCacheRef = useRef<Map<string, ComponentType<{ ctx: ShellContext }>>>(new Map());
  const metaByIdRef = useRef<Record<string, UiScreenMeta>>({});
  const widgetsRef = useRef<MobileWidgetRegistry | undefined>(widgets);
  widgetsRef.current = widgets;

  const connected = enabled && state.phase === "ready" && state.snapshot.connected;
  const epoch = state.snapshot.epoch;
  const serverGen = state.serverGen;

  // Clear cached screens ONLY when disabled (Safe Mode) or when switching/forgetting servers —
  // never on a brief same-server disconnect.
  useEffect(() => {
    if (!enabled || lastServerGenRef.current !== serverGen) {
      lastServerGenRef.current = serverGen;
      replyRef.current = null;
      componentCacheRef.current.clear();
      metaByIdRef.current = {};
      setEntry({ serverGen, reply: null });
    }
  }, [enabled, serverGen]);

  useEffect(() => {
    if (!connected) return;
    const gen = serverGen;
    return startMobileDeclarativeDiscovery(
      store,
      (next) => {
        replyRef.current = next;
        const map: Record<string, UiScreenMeta> = {};
        if (next) {
          for (const s of next.screens) map[s.id] = s;
        }
        metaByIdRef.current = map;
        setEntry({ serverGen: gen, reply: next });
        const currentServer = store.getState().server;
        if (next?.title && currentServer && store.getState().serverGen === gen) {
          void store.setServerLabel(serverKeyOf(currentServer), next.title, { onlyIfUnset: true });
        }
      },
      replyRef.current,
    );
  }, [store, connected, epoch, serverGen]);

  const activeReply = enabled && entry.serverGen === serverGen ? entry.reply : null;

  return useMemo(() => {
    if (!activeReply) return null;
    const map: Record<string, UiScreenMeta> = {};
    for (const s of activeReply.screens) map[s.id] = s;
    metaByIdRef.current = map;
    const lookupTopics = (id: string): readonly string[] => metaByIdRef.current[id]?.topics ?? [];
    return buildDeclarativeMobileProduct(
      activeReply,
      componentCacheRef.current,
      (screenId, meta) => {
        if (meta.renderer === "web") {
          return function MobileWebSurface({ ctx }: { ctx: ShellContext }) {
            const cur = metaByIdRef.current[screenId];
            return createElement(MobileWebSurfaceScreen, {
              screenId,
              title: cur?.title ?? screenId,
              rev: cur?.rev ?? null,
              ops: cur?.ops ?? [],
              topics: cur?.topics ?? [],
              chrome: cur?.chrome ?? "default",
              ctx,
            });
          };
        }
        return function MobileDeclarativeScreen({ ctx }: { ctx: ShellContext }) {
          return createElement(MobileDeclarativeScreenView, {
            screenId,
            initialTopics: lookupTopics(screenId),
            getScreenTopics: lookupTopics,
            widgets: widgetsRef.current,
            ctx,
          });
        };
      },
    );
  }, [activeReply]);
}
