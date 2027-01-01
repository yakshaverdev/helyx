// Auto-discovers declarative `Helyx.UI` screens from `ui.screens` on Desktop.
// Calls `ui.screens` on connect and on every `"helyx.product"` change over the
// shared `ChangesClient`, treating `unknown_op` as "no declarative screens right now"
// while keeping the subscription alive for live reloads.

import { useEffect, useMemo, useState } from "react";
import type { ChangesClient } from "../../../shared/changes";
import { parseUiScreensReply, type UiScreensReply } from "../../../shared/ui";
import type { Bridge } from "../lib/bridge";
import { InvokeError } from "../lib/invoke";
import type { DesktopState } from "../lib/types";
import { desktopUiIcon } from "./declarativeIcons";
import { createDeclarativeScreenComponent } from "./DeclarativeScreen";
import type { Product, ScreenContribution } from "./regions";

const PRODUCT_TOPIC = "helyx.product";
const SCREENS_TIMEOUT_MS = 10_000;

export function buildDeclarativeDesktopProduct(reply: UiScreensReply): Product | null {
  if (reply.screens.length === 0) return null;
  const screens: ScreenContribution[] = reply.screens.map((meta) => ({
    id: meta.id,
    title: meta.title,
    icon: desktopUiIcon(meta.icon),
    hidden: meta.hidden,
    badge: meta.badge !== undefined ? () => meta.badge! : undefined,
    component: createDeclarativeScreenComponent(meta),
  }));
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

export function useDeclarativeUi(
  bridge: Bridge,
  enabled: boolean,
  changes: ChangesClient,
): Product | null {
  const [reply, setReply] = useState<UiScreensReply | null>(null);
  const [connKey, setConnKey] = useState<string | null>(null);

  useEffect(() => {
    if (!enabled) {
      setConnKey(null);
      setReply(null);
      return;
    }

    let live = true;
    const take = (state: DesktopState) => {
      if (!live) return;
      if (state.server.kind !== "connected") {
        setConnKey(null);
        return;
      }
      const next = `${state.server.remote ?? "local"}:${state.server.pin ?? ""}:${state.server_epoch ?? ""}`;
      setConnKey((prev) => (prev === next ? prev : next));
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
    if (!enabled || !connKey) {
      setReply(null);
      return;
    }

    let cancelled = false;
    let seq = 0;

    const loadScreens = async () => {
      const mySeq = ++seq;
      try {
        const raw = await bridge.invoke("ui.screens", {}, { timeoutMs: SCREENS_TIMEOUT_MS });
        if (cancelled || mySeq !== seq) return;
        setReply(parseUiScreensReply(raw));
      } catch (err) {
        if (cancelled || mySeq !== seq) return;
        // `unknown_op` / `unavailable` means no declarative UI right now; keep listening for reload.
        if (err instanceof InvokeError && (err.code === "unknown_op" || err.code === "unavailable")) {
          setReply(null);
        }
      }
    };

    const unsub = changes.subscribe([PRODUCT_TOPIC], () => {
      void loadScreens();
    });
    void loadScreens();

    return () => {
      cancelled = true;
      unsub();
    };
  }, [bridge, enabled, connKey, changes]);

  return useMemo(() => (reply ? buildDeclarativeDesktopProduct(reply) : null), [reply]);
}
