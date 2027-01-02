// Pure Mobile declarative `Helyx.UI` discovery and product composition helpers
// (no React Native or Expo imports so Node tests run directly).

import type { ComponentType } from "react";
import { InvokeError } from "../../../shared/invoke";
import {
  parseUiScreensReply,
  startDeclarativeUiDiscovery,
  type UiScreenMeta,
  type UiScreensReply,
} from "../../../shared/ui";
import type { Store } from "./store";
import type { Product, ScreenContribution, ShellContext } from "../shell/contributions";
import { mobileUiIcon } from "../shell/declarativeIcons";

const SCREENS_TIMEOUT_MS = 10_000;

export function buildDeclarativeMobileProduct(
  reply: UiScreensReply,
  componentCache: Map<string, ComponentType<{ ctx: ShellContext }>>,
  makeComponent: (screenId: string, meta: UiScreenMeta) => ComponentType<{ ctx: ShellContext }>,
): Product | null {
  if (reply.screens.length === 0) return null;
  const screens: ScreenContribution[] = reply.screens.map((meta) => {
    const renderer = meta.renderer === "web" ? "web" : "declarative";
    const cacheKey = `${meta.id}:${renderer}`;
    let Comp = componentCache.get(cacheKey);
    if (!Comp) {
      Comp = makeComponent(meta.id, meta);
      componentCache.set(cacheKey, Comp);
    }
    return {
      id: meta.id,
      title: meta.title,
      icon: mobileUiIcon(meta.icon),
      hidden: meta.hidden,
      badge: meta.badge !== undefined ? () => meta.badge! : undefined,
      component: Comp,
    };
  });
  return {
    id: "helyx.ui",
    word: reply.title,
    workspace: reply.workspace,
    chat: reply.chat,
    screens,
  };
}

/**
 * Composes bundled Mobile products with a discovered declarative `Helyx.UI` product.
 * Bundled screens win on ID collision so custom and declarative screens can coexist cleanly.
 */
export function mergeMobileProducts(baseProducts: Product[], declarative: Product | null): Product[] {
  if (!declarative) return baseProducts;
  if (baseProducts.length === 0) return [declarative];
  const baseScreenIds = new Set(baseProducts.flatMap((p) => (p.screens ?? []).map((s) => s.id)));
  const extraScreens = (declarative.screens ?? []).filter((s) => !baseScreenIds.has(s.id));
  if (extraScreens.length === 0) return baseProducts;
  return [...baseProducts, { ...declarative, screens: extraScreens }];
}

/** Starts Mobile declarative discovery over `Store`'s shared `ChangesClient`. */
export function startMobileDeclarativeDiscovery(
  store: Store,
  onReply: (reply: UiScreensReply | null) => void,
  initialReply?: UiScreensReply | null,
): () => void {
  return startDeclarativeUiDiscovery({
    invoke: (op, params, opts) => store.bridge.invoke(op, params, opts),
    changes: {
      subscribe: store.subscribeChanges,
      ensureCursor: store.ensureChangesCursor,
      getCursor: store.getChangesCursor,
    },
    initialReply,
    onReply,
    timeoutMs: SCREENS_TIMEOUT_MS,
  });
}

/** Fetches `ui.screens` once and degrades `unknown_op` to `null` (treats `unavailable` as transient). */
export async function fetchDeclarativeScreens(store: Store): Promise<UiScreensReply | null | "transient_error"> {
  try {
    const raw = await store.bridge.invoke("ui.screens", {}, { timeoutMs: SCREENS_TIMEOUT_MS });
    return parseUiScreensReply(raw);
  } catch (err) {
    if (err instanceof InvokeError && err.code === "unknown_op") {
      return null;
    }
    return "transient_error";
  }
}

export type { UiScreenMeta };
