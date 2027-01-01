// The six named regions of the shell (`DESIGN.md`). A product
// fills a region with contributions, and the shell draws each one. A region
// with no contribution draws nothing. A contribution that fails draws
// nothing, and the shell goes on.
// A contribution is data first. Only a Stage view and an Inspector detail
// can carry a component of the product.
// Version 2 adds places inside
// the six regions, and no region: a pick can share the chip of a second pick,
// a mode can show as a segmented control or in the foot of the model popover,
// an Inspector summary can carry the body of its card, an Inspector
// contribution can end the footer line of a turn with a control, and a product
// can name the head of the thread groups and the heading of the new-thread stage.

import type { ComponentType, ReactNode } from "react";
import type { ChangesEvent } from "../../../shared/changes";
import type { PluginDescriptor } from "../../../shared/pluginConfig";
import type { ScreenParamValue, ScreenParams, ScreenRoute } from "../../../shared/screenNav";
import type { Bridge } from "../lib/bridge";
import type { Cite } from "../lib/cites";
import type { TurnView } from "../lib/turns";
import type { DesktopState, MenuId, SessionView, StartRequest, Thread, UiBlock } from "../lib/types";
import type { IconName } from "./icons";

export type { ChangesEvent, ScreenParamValue, ScreenParams, ScreenRoute };

export const REGIONS = ["screens", "stageView", "threadFacets", "contextStrip", "inspector", "settings", "commands"] as const;
export type Region = (typeof REGIONS)[number];

/** Layout workspace of the shell: `"canvas"` (blank/screens-first default) or `"threads"` (opt-in thread inbox). */
export type WorkspaceMode = "canvas" | "threads";

/** Action button offered alongside a toast message. */
export interface ToastAction {
  label: string;
  onClick: () => void | Promise<void>;
  /** Optional shortcut hint rendered after the label (e.g. `"⌘Z"`). */
  shortcut?: string;
}

/** Options for opening the shell's agent chat panel. */
export interface OpenChatOptions {
  /** Pre-fill the chat composer with this prompt. */
  prompt?: string;
  /** Start a fresh thread instead of reopening the active one. */
  newThread?: boolean;
}

/** A top-level or pushed detail screen contributed by a product. */
export interface ScreenContribution {
  id: string;
  title: string;
  icon?: IconName;
  /** Hidden detail/auxiliary screens stay out of the sidebar/tab bar and open via `openScreen(id, params)`. */
  hidden?: boolean;
  badge?: (api: ShellApi) => string | number | null;
  component: ComponentType<{ api: ShellApi }>;
}

/** What the shell gives to each contribution. */
export interface ShellApi {
  bridge: Bridge;
  state: DesktopState;
  /** The current thread. Null on the new-thread stage. */
  thread: Thread | null;
  view: SessionView | null;
  /** The turns of the current thread. */
  turns: TurnView[];
  /** A preference by its key: the stored value, else the default of its settings row. */
  pref: <T>(key: string) => T;
  setPref: (key: string, value: unknown) => void;
  /** Puts a cite in the composer. */
  cite: (cite: Cite) => void;
  /** The refs of the cites that the composer holds now. */
  cited: ReadonlySet<string>;
  /** Shows a transient status toast with an optional action button. */
  toast: (message: string, action?: ToastAction) => void;
  /** Navigates to a contributed screen by `id` (with optional params) in canvas mode. */
  openScreen: (id: string, params?: ScreenParams) => void;
  /** Pops the active screen's per-tab back stack in canvas mode. */
  goBack: () => void;
  /** True when the active tab has at least one pushed screen to pop. */
  canGoBack: boolean;
  /** Current `{ screen, params }` route of the active canvas tab, or null when no screen is active. */
  route: ScreenRoute | null;
  /** Subscribes to one or more `Helyx.Changes` topics over the shell's shared `changes.wait` loop. */
  subscribeChanges: (topics: readonly string[], listener: (event: ChangesEvent) => void) => () => void;
  /** Opens the agent chat panel (or focuses chat in threads mode), optionally seeding a prompt. */
  openChat: (opts?: OpenChatOptions) => void;
  /** Opens the detail of an Inspector contribution in the pane. */
  openInspector: (id: string, arg?: unknown) => void;
  /**
   * Opens the new-thread stage. `values` set Context strip items by key. The
   * shell gives the key `project` when a thread starts from a project group.
   */
  newThread: (values?: Record<string, string>) => void;
  /** Sets a Context strip value of the new-thread stage. */
  setStripValue: (key: string, value: string) => void;
  openSettings: (page?: string) => void;
  run: (command: string) => void;
}

// --- Stage view ---

export interface StageViewContribution {
  id: string;
  title: string;
  icon: IconName;
  count?: (api: ShellApi) => number | null;
  component: ComponentType<{ api: ShellApi }>;
}

// --- Thread facets ---

/** A typed fact of a thread. The Context strip of a thread shows it as text. */
export interface ThreadFacet {
  key: string;
  label: string;
  icon?: IconName;
  /** The value is code or a path: it shows in the mono font. */
  mono?: boolean;
  value: (thread: Thread, state: DesktopState) => string | null;
  /**
   * The default of a project group. A thread row shows the facet on a second
   * line only when its value differs from this default. A facet with no
   * `groupDefault` never shows in a row.
   */
  groupDefault?: (project: string | null, api: Pick<ShellApi, "state" | "pref">) => string | null;
  /** The facet shows in a thread row only, and not in the target strip of a thread. */
  rowOnly?: boolean;
}

// --- Context strip ---

export interface StripContext {
  state: DesktopState;
  values: Record<string, string>;
  pref: ShellApi["pref"];
}

export interface StripOption {
  value: string;
  label: string;
  detail?: string;
}

export interface ModeOption {
  id: string;
  label: string;
  detail: string;
  /** The risk is on the person: the trigger shows in the your-move ink. */
  elevated?: boolean;
}

interface StripBase {
  key: string;
  label: string;
  icon?: IconName;
  mono?: boolean;
  /** Folds the values of the new-thread stage into the start request. */
  apply?: (values: Record<string, string>, request: StartRequest, ctx: StripContext) => StartRequest;
}

/** A picker before the first prompt. */
export interface StripPick extends StripBase {
  kind: "pick";
  options: (ctx: StripContext) => StripOption[];
  initial: (ctx: StripContext) => string | null;
  /** A command at the foot of the menu, as `Add project`. */
  action?: { label: string; icon: IconName; command: string };
  /**
   * The key of a second pick. This pick then has no chip of its own: its
   * options are a second part of the menu of that pick, and its value shows
   * after the value of that pick.
   */
  within?: string;
  /** Why the pick is off now, as a sentence for its tooltip. Null: the pick is on. */
  off?: (ctx: StripContext) => string | null;
}

/** A two-state fact before the first prompt. Its values are `on` and `off`. */
export interface StripToggle extends StripBase {
  kind: "toggle";
  initial: (ctx: StripContext) => "on" | "off";
}

/**
 * A mode that a session declares, as its access mode. The trigger shows
 * before the first prompt and in a thread. A session with no value for the
 * key shows no trigger.
 */
export interface StripMode extends StripBase {
  kind: "mode";
  options: ModeOption[];
  initial: (ctx: StripContext) => string;
  /** ⇧Tab moves this mode to its next option. */
  cycle?: boolean;
  /**
   * Where the mode shows. `menu`, the default: a trigger in the target strip.
   * `segmented`: all options side by side in the target strip. `foot`: a
   * trigger in the foot of the model popover. An elevated value of a `foot`
   * mode also shows in the bar of the composer, so it is never hidden.
   */
  show?: "menu" | "segmented" | "foot";
}

export type StripContribution = StripPick | StripToggle | StripMode;

// --- Inspector ---

/** The body of an Inspector card, as data. The shell draws it. */
export type CardBody =
  | { kind: "facts"; facts: { label: string; value: string; mono?: boolean }[] }
  | { kind: "files"; files: { path: string; added: number | null; removed: number | null }[]; more?: number; action?: string }
  | { kind: "steps"; items: ChecklistItem[] }
  | { kind: "lines"; lines: { text: string; state?: string; live?: boolean; mono?: boolean }[] };

export interface InspectorSummary {
  text?: string;
  added?: number;
  removed?: number;
  /** The agent writes this now: the head of the card shows the ring. */
  live?: boolean;
  /** What the card shows under its head. None: the card is its head only. */
  card?: CardBody;
}

export interface ChecklistItem {
  text: string;
  state: "done" | "current" | "open";
}

export interface Sheet {
  title: string;
  body?: string;
  state?: string;
  live?: boolean;
}

/** A detail that the shell draws from data. */
export type DetailSchema =
  | { kind: "checklist"; items: (api: ShellApi) => ChecklistItem[] }
  | { kind: "log"; text: (api: ShellApi) => string; live?: (api: ShellApi) => boolean; stop?: { label: string; command: string } }
  | { kind: "sheets"; sheets: (api: ShellApi) => Sheet[]; empty: string };

export interface InspectorDetailProps {
  api: ShellApi;
  arg: unknown;
}

/** What a contribution draws at the end of the footer line of one finished turn. Null draws nothing. */
export type TurnFoot = (turn: TurnView) => ReactNode;

export interface InspectorContribution {
  id: string;
  label: string;
  icon: IconName;
  /** A hook: the summary of the card. Null draws no card. */
  useSummary?: (api: ShellApi) => InspectorSummary | null;
  /** The title of the pane, when it differs from the label. */
  title?: (arg: unknown) => string;
  subtitle?: (arg: unknown) => string | null;
  /** The detail that opens in the pane. None: the card opens nothing. */
  detail?: DetailSchema | ComponentType<InspectorDetailProps>;
  /** What changed in a turn, in the words of the product. It opens the detail. */
  turnFact?: (turn: TurnView, api: ShellApi) => { text: string; arg?: unknown } | null;
  /**
   * A hook that runs once for the current thread, and not once for each turn.
   * It holds what the turns share, as one list from the server, and gives the
   * control of each turn after the facts. A value that does not change keeps
   * its identity, so the shell draws again only when the control changes.
   */
  useTurnFoot?: (api: ShellApi) => TurnFoot;
  /** A file path in prose opens this detail, with the path as its argument. */
  opensPaths?: boolean;
  /** The kinds of UI block that this contribution shows. The transcript does not draw them a second time. */
  showsBlocks?: UiBlock["kind"][];
}

// --- Settings ---

export type SettingsControl =
  | { kind: "switch"; key: string; default: boolean }
  | { kind: "select"; key: string; default: string; options: StripOption[] | ((api: Pick<ShellApi, "state">) => StripOption[]) }
  | { kind: "segmented"; key: string; default: string; options: StripOption[] }
  | { kind: "swatches"; key: string; default: string; options: StripOption[] }
  | { kind: "text"; key: string; default: string; placeholder?: string }
  | { kind: "key"; keys: string }
  | { kind: "button"; label: string; command: string };

/** One title, one sentence, one control. */
export interface SettingsRow {
  title: string;
  sentence: string;
  control: SettingsControl;
}

export interface SettingsPage {
  id: string;
  name: string;
  icon?: IconName;
  lede: string;
  rows: SettingsRow[];
}

// --- Commands ---

export interface CommandContribution {
  id: string;
  title: string;
  /** As `⇧⌘N`. The shell matches the key and shows the text. */
  shortcut?: string;
  icon?: IconName;
  /** False hides the command. */
  when?: (api: ShellApi) => boolean;
  run: (api: ShellApi) => void;
  /** The native menu items that run this command. */
  menu?: MenuId[];
  /** Shows as a quiet link under the composer of the new-thread stage, with this text. */
  quickLink?: string;
}

// --- The thread groups of the sidebar ---

/** The head that a product gives to the thread groups of the sidebar, as `Projects`. */
export interface GroupSection {
  label: string;
  /** The command that adds a group. While no group exists, it shows as a dashed row with `hint` under it. */
  add?: { label: string; hint: string; command: string };
}

// --- Product and registry ---

export interface Product {
  id: string;
  name: string;
  /** `"canvas"` (default) renders screens directly with progressive chrome; `"threads"` opts into the thread inbox workspace. */
  workspace?: WorkspaceMode;
  /** Toggleable agent chat panel in canvas mode (default `true`; set `false` to opt out). Safe mode always keeps chat available. */
  chat?: boolean;
  /** First-class full-window screens of the product. 0–1 screens show no sidebar; 2+ show progressive navigation. */
  screens?: ScreenContribution[];
  /** Declarative plugins bundled or declared by the product, rendered in Settings → Plugins. */
  plugins?: PluginDescriptor[];
  stageView?: StageViewContribution[];
  threadFacets?: ThreadFacet[];
  contextStrip?: StripContribution[];
  inspector?: InspectorContribution[];
  /** The pages of one settings group, with the name of the product. */
  settings?: SettingsPage[];
  commands?: CommandContribution[];
  /** The head of the thread groups in the sidebar. */
  threadGroups?: GroupSection;
  /** The heading of the new-thread stage, as a question. */
  heading?: string;
  /** Optional background sync for product-owned extension state. Call `notify` when derived facets or strip options change. */
  useSync?: (bridge: Bridge, state: DesktopState, notify: () => void) => void;
}

export interface SettingsGroup {
  name: string;
  pages: SettingsPage[];
}

export interface CommandGroup {
  name: string;
  commands: CommandContribution[];
}

export interface Registry {
  screens: ScreenContribution[];
  workspace: WorkspaceMode;
  chat: boolean;
  plugins: PluginDescriptor[];
  stageView: StageViewContribution[];
  threadFacets: ThreadFacet[];
  contextStrip: StripContribution[];
  inspector: InspectorContribution[];
  settings: SettingsGroup[];
  commands: CommandGroup[];
  /** Not a region: the head of the thread groups, from the first product that names one. */
  threadGroups: GroupSection | null;
  /** Not a region: the heading of the new-thread stage, from the first product that names one. */
  heading: string | null;
}

export function createRegistry(products: Product[]): Registry {
  return {
    screens: products.flatMap((p) => p.screens ?? []),
    workspace: products.some((p) => p.workspace === "threads") ? "threads" : "canvas",
    chat: products.every((p) => p.chat !== false),
    plugins: products.flatMap((p) => p.plugins ?? []),
    stageView: products.flatMap((p) => p.stageView ?? []),
    threadFacets: products.flatMap((p) => p.threadFacets ?? []),
    contextStrip: products.flatMap((p) => p.contextStrip ?? []),
    inspector: products.flatMap((p) => p.inspector ?? []),
    settings: products.filter((p) => p.settings?.length).map((p) => ({ name: p.name, pages: p.settings! })),
    commands: products.filter((p) => p.commands?.length).map((p) => ({ name: p.name, commands: p.commands! })),
    threadGroups: products.find((p) => p.threadGroups)?.threadGroups ?? null,
    heading: products.find((p) => p.heading)?.heading ?? null,
  };
}

export function isEmpty(registry: Registry, region: Region): boolean {
  return registry[region].length === 0;
}

/** Runs the code of a contribution. When it throws, the shell gets `fallback` and optionally reports the error. */
export function safely<T>(run: () => T, fallback: T, onError?: (error: unknown) => void): T {
  try {
    return run();
  } catch (error) {
    console.warn("A contribution failed:", error);
    onError?.(error);
    return fallback;
  }
}

// --- What the shell reads from the registry ---

export interface FacetFact {
  key: string;
  label: string;
  icon?: IconName;
  mono?: boolean;
  value: string;
}

const fact = (f: ThreadFacet, value: string): FacetFact => ({ key: f.key, label: f.label, icon: f.icon, mono: f.mono, value });

/** The facts of a thread for its target strip. */
export function threadFacts(registry: Registry, thread: Thread, state: DesktopState): FacetFact[] {
  return registry.threadFacets.flatMap((f) => {
    if (f.rowOnly) return [];
    const value = safely(() => f.value(thread, state), null);
    return value ? [fact(f, value)] : [];
  });
}

/** The second line of a thread row: each facet that differs from the default of its group. */
export function rowFacets(registry: Registry, thread: Thread, api: Pick<ShellApi, "state" | "pref">): FacetFact[] {
  return registry.threadFacets.flatMap((f) => {
    if (!f.groupDefault) return [];
    const value = safely(() => f.value(thread, api.state), null);
    const normal = safely(() => f.groupDefault!(thread.project, api), null);
    return value && value !== normal ? [fact(f, value)] : [];
  });
}

/** The values of the Context strip on the new-thread stage. `given` wins over an initial value. */
export function initialStripValues(registry: Registry, ctx: Omit<StripContext, "values">, given: Record<string, string> = {}): Record<string, string> {
  const values: Record<string, string> = {};
  for (const item of registry.contextStrip) {
    const value = given[item.key] ?? safely<string | null>(() => item.initial({ ...ctx, values }), null);
    if (value !== null) values[item.key] = value;
  }
  return values;
}

/** Folds the Context strip into a start request. A mode goes to `modes` by its key. */
export function applyStrip(registry: Registry, ctx: StripContext, request: StartRequest): StartRequest {
  return registry.contextStrip.reduce((req, item) => {
    const withMode = item.kind === "mode" && ctx.values[item.key] ? { ...req, modes: { ...req.modes, [item.key]: ctx.values[item.key] } } : req;
    return item.apply ? safely(() => item.apply!(ctx.values, withMode, ctx), withMode) : withMode;
  }, request);
}

export function stripModes(registry: Registry): StripMode[] {
  return registry.contextStrip.filter((c): c is StripMode => c.kind === "mode");
}

/** The modes that show in one place, and that the session declares. `menu` is the place of a mode that names none. */
export function modesAt(registry: Registry, place: NonNullable<StripMode["show"]>, modes: Record<string, string>): StripMode[] {
  return stripModes(registry).filter((m) => (m.show ?? "menu") === place && modes[m.key] !== undefined);
}

/** The option that a mode has now. */
export function currentOption(mode: StripMode, modes: Record<string, string>): ModeOption | undefined {
  return mode.options.find((o) => o.id === modes[mode.key]);
}

export function optionsOf(item: StripPick, ctx: StripContext): StripOption[] {
  return safely(() => item.options(ctx), []);
}

/** The Inspector rail holds the cards of 8 contributions at most. */
export const INSPECTOR_ROWS = 8;

export function turnFacts(registry: Registry, turn: TurnView, api: ShellApi): { id: string; text: string; arg?: unknown }[] {
  return registry.inspector.flatMap((c) => {
    const found = c.turnFact ? safely(() => c.turnFact!(turn, api), null) : null;
    return found ? [{ id: c.id, ...found }] : [];
  });
}

/** The kinds of UI block that an Inspector contribution shows, so the transcript leaves them out. */
export function inspectorBlocks(registry: Registry): ReadonlySet<string> {
  return new Set(registry.inspector.flatMap((c) => c.showsBlocks ?? []));
}

/** The Inspector contribution that opens a file path of the prose, when one exists. */
export function pathOpener(registry: Registry): InspectorContribution | null {
  return registry.inspector.find((c) => c.opensPaths) ?? null;
}

/** The commands that show now, in their groups: the shell group first. */
export function visibleCommands(shell: CommandGroup, registry: Registry, api: ShellApi): CommandGroup[] {
  return [shell, ...registry.commands]
    .map((g) => ({ name: g.name, commands: g.commands.filter((c) => (c.when ? safely(() => c.when!(api), false) : true)) }))
    .filter((g) => g.commands.length > 0);
}

/** The default of each preference, from the control of its settings row. */
export function prefDefaults(groups: { pages: { rows: { control: object }[] }[] }[]): Record<string, unknown> {
  const defaults: Record<string, unknown> = {};
  for (const group of groups) {
    for (const page of group.pages) {
      for (const { control } of page.rows) {
        if ("key" in control && "default" in control) defaults[control.key as string] = control.default;
      }
    }
  }
  return defaults;
}

/** The rows of all pages that match the query, each with its group and page. */
export function searchSettings<R extends { title: string; sentence: string }, P extends { name: string; rows: R[] }>(
  groups: { name: string; pages: P[] }[],
  query: string,
): { group: string; page: P; row: R }[] {
  const q = query.trim().toLowerCase();
  if (!q) return [];
  return groups.flatMap((g) =>
    g.pages.flatMap((page) =>
      page.rows
        .filter((row) => `${row.title} ${row.sentence} ${page.name} ${g.name}`.toLowerCase().includes(q))
        .map((row) => ({ group: g.name, page, row })),
    ),
  );
}
