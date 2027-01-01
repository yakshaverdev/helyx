// The regions that a product fills on the phone. The shell is product
// neutral: it knows a region and draws each contribution in it. A region with
// no contribution draws nothing. With an empty registry (the bare shell, and
// safe mode) the thread list shows `Working` and `Idle`, and a thread shows
// no pill, no strip, and no footer facts.

import { createContext, useContext, type ComponentType } from "react";
import type { PluginDescriptor } from "../../../shared/pluginConfig";
import type { ScreenParamValue, ScreenParams, ScreenRoute } from "../../../shared/screenNav";
import type { Grouping, Thread } from "../lib/attention";
import type { AppState, OpenChatOptions, ShellNav, Store, ToastAction } from "../lib/store";
import type { TurnSummary } from "../lib/transcript";
import type { BlockView, StartRequest } from "../lib/types";
import type { IconName } from "./Icon";
import type { MenuItem } from "./ui";

export type { OpenChatOptions, ScreenParamValue, ScreenParams, ScreenRoute, ShellNav, ToastAction };

/** Layout workspace of the mobile shell: `"canvas"` (default blank/screens) or `"threads"` (opt-in thread inbox). */
export type WorkspaceMode = "canvas" | "threads";

/** A top-level or nested detail screen contributed by a mobile product. */
export interface ScreenContribution {
  id: string;
  title: string;
  icon?: IconName;
  /** Hidden detail/auxiliary screens stay out of the tab bar and open via `openScreen(id, params)`. */
  hidden?: boolean;
  badge?: (ctx: ShellContext) => string | number | null;
  component: ComponentType<{ ctx: ShellContext }>;
}

/** What a contribution reads and invokes: store, state, active thread, and shell chrome primitives. */
export interface ShellContext {
  store: Store;
  state: AppState;
  thread: Thread | null;
  toast: (message: string, action?: ToastAction) => void;
  openScreen: (id: string, params?: ScreenParams) => void;
  goBack: () => void;
  canGoBack: boolean;
  route: ScreenRoute | null;
  openChat: (opts?: OpenChatOptions) => void;
}

/** Builds a ShellContext wired to `store` and active shell navigation callbacks. */
export function createShellContext(
  store: Store,
  state: AppState,
  thread: Thread | null,
  nav?: Partial<ShellNav>,
): ShellContext {
  const activeNav = nav ?? store.getShellNav() ?? undefined;
  return {
    store,
    state,
    thread,
    toast: (message, action) => store.showToast(message, action ?? false),
    openScreen: (id, params) => {
      const fn = nav?.openScreen ?? store.getShellNav()?.openScreen;
      if (params !== undefined) fn?.(id, params);
      else fn?.(id);
    },
    goBack: () => (nav?.goBack ?? store.getShellNav()?.goBack)?.(),
    canGoBack: (activeNav?.canGoBack ?? store.getShellNav()?.canGoBack)?.() ?? false,
    route: (activeNav?.currentRoute ?? store.getShellNav()?.currentRoute)?.() ?? null,
    openChat: (opts) => (nav?.openChat ?? store.getShellNav()?.openChat)?.(opts),
  };
}

/** A pill in the bar of a thread that opens a sheet of the product. */
export interface InspectorContribution {
  id: string;
  /** The text of the pill, or null to draw no pill. */
  pill: (ctx: ShellContext) => string | null;
  /** The sheet. `focus` is the hint of a footer fact that opened it. */
  Sheet: ComponentType<{ ctx: ShellContext; visible: boolean; onClose: () => void; focus: string | null }>;
}

/** One fact of a turn footer, after `Turn 1 · 42s`. */
export interface TurnFact {
  key: string;
  text: string;
  /** Opens the inspector `id` with a focus hint. */
  opens?: { inspector: string; focus: string };
  /** A menu of the fact, with one sentence for each row. */
  menu?: { title: string; items: MenuItem[] };
}

/** The extra fields of the New thread sheet, as opaque values. */
export interface StartContribution {
  initial: (ctx: ShellContext, cwd: string) => { [key: string]: string };
  Fields: ComponentType<{ ctx: ShellContext; cwd: string; values: { [key: string]: string }; onChange: (values: { [key: string]: string }) => void }>;
  apply: (values: { [key: string]: string }, request: StartRequest) => StartRequest;
}

export interface Product {
  id: string;
  /** The word of the wordmark: `Helyx` `Code`. */
  word: string;
  /** `"canvas"` (default) renders screens directly with progressive tabs; `"threads"` opts into the thread inbox stack. */
  workspace?: WorkspaceMode;
  /** Toggleable agent chat button in canvas mode (default `true`; set `false` to opt out). Safe mode always keeps chat available. */
  chat?: boolean;
  /** First-class full-screen views. 0–1 screens show no tab bar; 2–4 show bottom tabs; 5+ show 4 tabs + More. */
  screens?: ScreenContribution[];
  /** Declarative plugins rendered automatically in Settings → Plugins. */
  plugins?: PluginDescriptor[];
  /** Groups the open threads in place of `Working` and `Idle`. */
  grouping?: Grouping;
  /** The second line of a row, for a facet that differs from the default of its group. */
  rowFacet?: (thread: Thread, state: AppState) => string | null;
  /** Called when a thread opens, to ask for what the product shows. */
  onOpenThread?: (ctx: ShellContext) => void;
  /** Called when a turn of the followed thread ends, to ask again for what the turn changed. */
  onTurnEnd?: (ctx: ShellContext) => void;
  inspector?: InspectorContribution[];
  turnFacts?: (turn: TurnSummary, ctx: ShellContext) => TurnFact[];
  /** The quiet row under the composer. */
  ContextStrip?: ComponentType<{ ctx: ShellContext }>;
  start?: StartContribution;
  /** Views of UI blocks by their `type`, in place of their fallback text. */
  blockViews?: { [type: string]: ComponentType<{ block: BlockView }> };
  /** The last group of the Settings sheet. */
  Settings?: ComponentType<{ ctx: ShellContext }>;
}

const ProductsContext = createContext<Product[]>([]);

export const ProductsProvider = ProductsContext.Provider;

export function useProducts(): Product[] {
  return useContext(ProductsContext);
}

/**
 * Tells each product when a turn of the followed thread ends. Gives the
 * function that stops it. With no product, nothing is asked.
 */
export function followTurnEnds(store: Store, products: Product[]): () => void {
  return store.onTurnEnd((session) => {
    const ctx = createShellContext(store, store.getState(), store.threads().find((t) => t.id === session) ?? null);
    products.forEach((p) => p.onTurnEnd?.(ctx));
  });
}

/** The first grouping of the registry, or null for the bare shell. */
export function groupingOf(products: Product[]): Grouping | null {
  return products.find((p) => p.grouping)?.grouping ?? null;
}

export function inspectorsOf(products: Product[]): InspectorContribution[] {
  return products.flatMap((p) => p.inspector ?? []);
}

export function blockViewOf(products: Product[], type: string): ComponentType<{ block: BlockView }> | null {
  for (const p of products) {
    const view = p.blockViews?.[type];
    if (view) return view;
  }
  return null;
}

/** First-class screens contributed by products. */
export function screensOf(products: Product[]): ScreenContribution[] {
  return products.flatMap((p) => p.screens ?? []);
}

/** Workspace mode: `"threads"` only when a product explicitly opts in; otherwise `"canvas"`. */
export function workspaceOf(products: Product[]): WorkspaceMode {
  return products.some((p) => p.workspace === "threads") ? "threads" : "canvas";
}

/** Whether the toggleable canvas chat sheet is enabled (default `true` unless opted out). */
export function chatEnabledOf(products: Product[]): boolean {
  return products.every((p) => p.chat !== false);
}

/** Declarative plugins contributed by products. */
export function pluginsOf(products: Product[]): PluginDescriptor[] {
  return products.flatMap((p) => p.plugins ?? []);
}

const MAX_PRIMARY_TABS = 4;

/** Splits visible screens into bottom-tab destinations (2–4) and overflow items for "More" (5+). */
export function partitionMobileScreens(screens: ScreenContribution[]): {
  showTabs: boolean;
  tabs: ScreenContribution[];
  overflow: ScreenContribution[];
} {
  const visible = screens.filter((s) => !s.hidden);
  if (visible.length < 2) return { showTabs: false, tabs: [], overflow: [] };
  if (visible.length <= MAX_PRIMARY_TABS) return { showTabs: true, tabs: visible, overflow: [] };
  return {
    showTabs: true,
    tabs: visible.slice(0, MAX_PRIMARY_TABS),
    overflow: visible.slice(MAX_PRIMARY_TABS),
  };
}
