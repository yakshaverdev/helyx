// The six named regions of the shell (`DESIGN.md`, `CONTEXT.md`). A product
// fills a region with contributions, and the shell draws each one. A region
// with no contribution draws nothing. A contribution that fails draws
// nothing, and the shell goes on.
//
// A contribution is data first. Only a Stage view and an Inspector detail
// can carry a component of the product.

import type { ComponentType } from "react";
import type { Bridge } from "../lib/bridge";
import type { Cite } from "../lib/cites";
import type { TurnView } from "../lib/turns";
import type { Undoable } from "../lib/undo";
import type { DesktopState, MenuId, SessionView, StartRequest, Thread, UiBlock } from "../lib/types";
import type { IconName } from "./icons";

export const REGIONS = ["stageView", "threadFacets", "contextStrip", "inspector", "settings", "commands"] as const;
export type Region = (typeof REGIONS)[number];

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
  toast: (message: string, undo?: Undoable) => void;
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
}

/** A two-state fact before the first prompt. Its values are `on` and `off`. */
export interface StripToggle extends StripBase {
  kind: "toggle";
  initial: (ctx: StripContext) => "on" | "off";
}

/**
 * A mode that a session declares, as its permission mode. The trigger shows
 * before the first prompt and in a thread. A session with no value for the
 * key shows no trigger.
 */
export interface StripMode extends StripBase {
  kind: "mode";
  options: ModeOption[];
  initial: (ctx: StripContext) => string;
  /** ⇧Tab moves this mode to its next option. */
  cycle?: boolean;
}

export type StripContribution = StripPick | StripToggle | StripMode;

// --- Inspector ---

export interface InspectorSummary {
  text?: string;
  added?: number;
  removed?: number;
  /** The agent writes this now: the row shows the ring. */
  live?: boolean;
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

export interface InspectorContribution {
  id: string;
  label: string;
  icon: IconName;
  /** A hook: the summary value of the card row. Null draws no row. */
  useSummary?: (api: ShellApi) => InspectorSummary | null;
  /** The title of the pane, when it differs from the label. */
  title?: (arg: unknown) => string;
  subtitle?: (arg: unknown) => string | null;
  detail: DetailSchema | ComponentType<InspectorDetailProps>;
  /** What changed in a turn, in the words of the product. It opens the detail. */
  turnFact?: (turn: TurnView, api: ShellApi) => { text: string; arg?: unknown } | null;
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
  /** Shows as an icon button in the head of the sidebar. */
  sidebar?: boolean;
}

// --- Product and registry ---

export interface Product {
  id: string;
  name: string;
  stageView?: StageViewContribution[];
  threadFacets?: ThreadFacet[];
  contextStrip?: StripContribution[];
  inspector?: InspectorContribution[];
  /** The pages of one settings group, with the name of the product. */
  settings?: SettingsPage[];
  commands?: CommandContribution[];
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
  stageView: StageViewContribution[];
  threadFacets: ThreadFacet[];
  contextStrip: StripContribution[];
  inspector: InspectorContribution[];
  settings: SettingsGroup[];
  commands: CommandGroup[];
}

export function createRegistry(products: Product[]): Registry {
  return {
    stageView: products.flatMap((p) => p.stageView ?? []),
    threadFacets: products.flatMap((p) => p.threadFacets ?? []),
    contextStrip: products.flatMap((p) => p.contextStrip ?? []),
    inspector: products.flatMap((p) => p.inspector ?? []),
    settings: products.filter((p) => p.settings?.length).map((p) => ({ name: p.name, pages: p.settings! })),
    commands: products.filter((p) => p.commands?.length).map((p) => ({ name: p.name, commands: p.commands! })),
  };
}

export function isEmpty(registry: Registry, region: Region): boolean {
  return registry[region].length === 0;
}

/** Runs the code of a contribution. When it throws, the shell gets `fallback`. */
export function safely<T>(run: () => T, fallback: T): T {
  try {
    return run();
  } catch (error) {
    console.warn("A contribution failed:", error);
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

/** The facts of a thread for its Context strip. */
export function threadFacts(registry: Registry, thread: Thread, state: DesktopState): FacetFact[] {
  return registry.threadFacets.flatMap((f) => {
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

export function optionsOf(item: StripPick, ctx: StripContext): StripOption[] {
  return safely(() => item.options(ctx), []);
}

/** The Inspector card holds 8 rows at most and never scrolls. */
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
