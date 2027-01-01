// Pure Mobile declarative `Helyx.UI` discovery and product composition helpers
// (no React Native or Expo imports so Node tests run directly).

import type { ComponentType } from "react";
import { InvokeError } from "../../../shared/invoke";
import { parseUiScreensReply, type UiScreenMeta, type UiScreensReply } from "../../../shared/ui";
import type { Store } from "./store";
import type { Product, ScreenContribution, ShellContext } from "../shell/contributions";
import { mobileUiIcon } from "../shell/declarativeIcons";

const SCREENS_TIMEOUT_MS = 10_000;

export function buildDeclarativeMobileProduct(
  reply: UiScreensReply,
  makeComponent: (meta: UiScreenMeta) => ComponentType<{ ctx: ShellContext }>,
): Product | null {
  if (reply.screens.length === 0) return null;
  const screens: ScreenContribution[] = reply.screens.map((meta) => ({
    id: meta.id,
    title: meta.title,
    icon: mobileUiIcon(meta.icon),
    hidden: meta.hidden,
    badge: meta.badge !== undefined ? () => meta.badge! : undefined,
    component: makeComponent(meta),
  }));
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

/** Fetches `ui.screens` and degrades `unknown_op`/`unavailable` to `null`. */
export async function fetchDeclarativeScreens(store: Store): Promise<UiScreensReply | null | "transient_error"> {
  try {
    const raw = await store.bridge.invoke("ui.screens", {}, { timeoutMs: SCREENS_TIMEOUT_MS });
    return parseUiScreensReply(raw);
  } catch (err) {
    if (err instanceof InvokeError && (err.code === "unknown_op" || err.code === "unavailable")) {
      return null;
    }
    return "transient_error";
  }
}
