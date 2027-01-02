// Shared runtime boundary parsers, tree lookup helpers, form draft preservation,
// local list filter, and URL validation helpers for Desktop and Mobile `Helyx.UI` renderers.

import { InvokeError } from "../invoke";
import type { ScreenParams } from "../screenNav";
import { isSupportedUiVersion } from "../uiFallback";
import {
  UI_CHART_KINDS,
  UI_DISPLAY_BLOCK_TYPES,
  UI_FIELD_TYPES,
  UI_ICONS,
  UI_NODE_TYPES,
  UI_SCREEN_CHROME,
  UI_SCREEN_RENDERERS,
  UI_TONES,
  UI_WORKSPACES,
  type UiAction,
  type UiActionOutcome,
  type UiChartKind,
  type UiChartPoint,
  type UiDisplayNode,
  type UiFieldValue,
  type UiFormNode,
  type UiIconName,
  type UiListItem,
  type UiListNode,
  type UiNode,
  type UiRenderReply,
  type UiScreenChrome,
  type UiScreenError,
  type UiScreenMeta,
  type UiScreenNode,
  type UiScreenRenderer,
  type UiScreensReply,
  type UiSheetAction,
  type UiTableCellValue,
  type UiTableNode,
  type UiTableRow,
  type UiTone,
  type UiWidgetNode,
  type UiWorkspace,
} from "./types";

const ICON_SET = new Set<string>(UI_ICONS);
const TONE_SET = new Set<string>(UI_TONES);
const WORKSPACE_SET = new Set<string>(UI_WORKSPACES);
const NODE_TYPE_SET = new Set<string>(UI_NODE_TYPES);
const DISPLAY_BLOCK_TYPE_SET = new Set<string>(UI_DISPLAY_BLOCK_TYPES);
const CHART_KIND_SET = new Set<string>(UI_CHART_KINDS);
const FIELD_TYPE_SET = new Set<string>(UI_FIELD_TYPES);
const RENDERER_SET = new Set<string>(UI_SCREEN_RENDERERS);
const CHROME_SET = new Set<string>(UI_SCREEN_CHROME);
export const UI_MAX_DEPTH = 16;
export const UI_MAX_NODES = 1_000;
export const UI_MAX_TABLE_COLUMNS = 16;
export const UI_MAX_TABLE_ROWS = 200;
export const UI_MAX_CHART_POINTS = 60;
export const UI_MAX_CHART_MAGNITUDE = 1e15;
const MAX_TREE_DEPTH = UI_MAX_DEPTH;
const MAX_TREE_NODES = UI_MAX_NODES;
const RESERVED_KEYS = new Set(["__proto__", "prototype", "constructor"]);

function optStr(v: unknown): boolean {
  return v === undefined || typeof v === "string";
}

function optBool(v: unknown): boolean {
  return v === undefined || typeof v === "boolean";
}

function optTone(v: unknown, strict: boolean): boolean {
  if (v === undefined) return true;
  if (typeof v !== "string") return false;
  return strict ? TONE_SET.has(v) : true;
}

function optIcon(v: unknown, strict: boolean): boolean {
  if (v === undefined) return true;
  if (typeof v !== "string") return false;
  return strict ? ICON_SET.has(v) : true;
}

function isBoundedNumber(v: unknown): v is number {
  return typeof v === "number" && Number.isFinite(v) && Math.abs(v) <= UI_MAX_CHART_MAGNITUDE;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function asIcon(value: unknown): UiIconName | undefined {
  return typeof value === "string" && ICON_SET.has(value) ? (value as UiIconName) : undefined;
}

function asWorkspace(value: unknown): UiWorkspace {
  return typeof value === "string" && WORKSPACE_SET.has(value) ? (value as UiWorkspace) : "canvas";
}

function asScreenParams(value: unknown): ScreenParams | undefined {
  if (!isRecord(value)) return undefined;
  const out: ScreenParams = {};
  let count = 0;
  for (const [k, v] of Object.entries(value)) {
    if (k === "__proto__" || k === "prototype" || k === "constructor") continue;
    if (
      v === null ||
      typeof v === "string" ||
      typeof v === "boolean" ||
      (typeof v === "number" && Number.isFinite(v))
    ) {
      Object.defineProperty(out, k, { value: v, enumerable: true, writable: true, configurable: true });
      count++;
    }
  }
  return count > 0 ? out : undefined;
}

/** Promotes the first visible `default: true` screen to index 0 (preserving relative order). */
export function promoteDefaultScreens(screens: UiScreenMeta[]): UiScreenMeta[] {
  const idx = screens.findIndex((s) => !s.hidden && s.default === true);
  if (idx <= 0) return screens;
  return [screens[idx], ...screens.slice(0, idx), ...screens.slice(idx + 1)];
}

export function parseUiScreensReply(raw: unknown): UiScreensReply | null {
  if (!isRecord(raw) || !isSupportedUiVersion(raw.version)) return null;
  if (!Array.isArray(raw.screens)) return null;

  const screens: UiScreenMeta[] = [];
  for (const item of raw.screens) {
    if (!isRecord(item) || typeof item.id !== "string" || !item.id || typeof item.title !== "string" || !item.title) {
      continue;
    }
    const topics = Array.isArray(item.topics)
      ? item.topics.filter((t): t is string => typeof t === "string" && t.length > 0)
      : [];
    const meta: UiScreenMeta = {
      id: item.id,
      title: item.title,
      hidden: item.hidden === true,
      topics,
    };
    const icon = asIcon(item.icon);
    if (icon) meta.icon = icon;
    if (typeof item.badge === "string" || typeof item.badge === "number") meta.badge = item.badge;
    if (item.default === true) meta.default = true;
    if (typeof item.renderer === "string" && RENDERER_SET.has(item.renderer)) {
      meta.renderer = item.renderer as UiScreenRenderer;
    }
    if (item.rev === null || (typeof item.rev === "string" && item.rev.length > 0)) {
      meta.rev = item.rev;
    }
    if (Array.isArray(item.ops)) {
      meta.ops = item.ops.filter((op): op is string => typeof op === "string" && op.length > 0);
    }
    if (typeof item.chrome === "string" && CHROME_SET.has(item.chrome)) {
      meta.chrome = item.chrome as UiScreenChrome;
    }
    screens.push(meta);
  }

  const errors: UiScreenError[] = Array.isArray(raw.errors)
    ? raw.errors
        .filter((e): e is Record<string, unknown> => isRecord(e) && typeof e.module === "string" && typeof e.error === "string")
        .map((e) => ({ module: e.module as string, error: e.error as string }))
    : [];

  return {
    version: raw.version as number,
    title: typeof raw.title === "string" && raw.title.trim() ? raw.title : "Helyx",
    workspace: asWorkspace(raw.workspace),
    chat: typeof raw.chat === "boolean" ? raw.chat : true,
    screens: promoteDefaultScreens(screens),
    errors,
  };
}

export function uiScreensRepliesEqual(a: UiScreensReply | null, b: UiScreensReply | null): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  if (a.version !== b.version || a.title !== b.title || a.workspace !== b.workspace || a.chat !== b.chat) {
    return false;
  }
  if (a.screens.length !== b.screens.length || a.errors.length !== b.errors.length) return false;
  for (let i = 0; i < a.screens.length; i++) {
    const sa = a.screens[i];
    const sb = b.screens[i];
    if (
      sa.id !== sb.id ||
      sa.title !== sb.title ||
      sa.icon !== sb.icon ||
      sa.badge !== sb.badge ||
      sa.hidden !== sb.hidden ||
      sa.default !== sb.default ||
      sa.renderer !== sb.renderer ||
      sa.rev !== sb.rev ||
      sa.chrome !== sb.chrome ||
      (sa.ops?.length ?? 0) !== (sb.ops?.length ?? 0) ||
      (sa.ops ?? []).some((op, j) => op !== (sb.ops ?? [])[j]) ||
      sa.topics.length !== sb.topics.length ||
      sa.topics.some((t, j) => t !== sb.topics[j])
    ) {
      return false;
    }
  }
  for (let i = 0; i < a.errors.length; i++) {
    if (a.errors[i].module !== b.errors[i].module || a.errors[i].error !== b.errors[i].error) return false;
  }
  return true;
}

// --- Recursive render-tree validation (preserves unknown future node types) ---

function validAction(act: unknown, depth: number, state: { count: number }): boolean {
  if (!isRecord(act) || typeof act.type !== "string" || typeof act.label !== "string" || !act.label) {
    return false;
  }
  switch (act.type) {
    case "action":
      return typeof act.action === "string" && act.action.length > 0;
    case "navigate":
      return typeof act.screen === "string" && act.screen.length > 0;
    case "sheet":
      return (
        typeof act.id === "string" &&
        act.id.length > 0 &&
        validNode(act.content, depth + 1, state, false)
      );
    case "open_chat":
      return true;
    case "copy":
      return typeof act.text === "string";
    case "open_url":
      return typeof act.url === "string";
    default:
      return false;
  }
}

function validOptionalActions(actions: unknown, depth: number, state: { count: number }): boolean {
  if (actions === undefined) return true;
  if (!Array.isArray(actions)) return false;
  return actions.every((a) => validAction(a, depth, state));
}

function validField(field: unknown): boolean {
  if (
    !isRecord(field) ||
    typeof field.name !== "string" ||
    !field.name ||
    typeof field.type !== "string" ||
    !FIELD_TYPE_SET.has(field.type) ||
    typeof field.label !== "string" ||
    !field.label
  ) {
    return false;
  }
  if (field.type === "select" || field.type === "segmented") {
    if (!Array.isArray(field.options) || field.options.length === 0) return false;
    return field.options.every(
      (o) => isRecord(o) && typeof o.value === "string" && o.value.length > 0 && typeof o.label === "string",
    );
  }
  return true;
}

function validListItem(item: unknown, depth: number, state: { count: number }): boolean {
  if (
    !isRecord(item) ||
    typeof item.id !== "string" ||
    !item.id ||
    typeof item.title !== "string" ||
    !item.title ||
    !optStr(item.subtitle) ||
    !optStr(item.meta) ||
    !optIcon(item.icon, false) ||
    (item.badge !== undefined && typeof item.badge !== "string" && typeof item.badge !== "number")
  ) {
    return false;
  }
  return validOptionalActions(item.actions, depth + 1, state);
}

function validTableCellValue(val: unknown): boolean {
  return (
    val === null ||
    typeof val === "string" ||
    typeof val === "boolean" ||
    (typeof val === "number" && Number.isFinite(val))
  );
}

function validTableNode(
  node: Record<string, unknown>,
  depth: number,
  state: { count: number },
  displayOnly: boolean,
): boolean {
  if (
    !optStr(node.id) ||
    !optStr(node.title) ||
    !optStr(node.detail_screen) ||
    !optStr(node.empty_title) ||
    !optStr(node.empty_body)
  ) {
    return false;
  }
  if (!Array.isArray(node.columns) || node.columns.length === 0 || node.columns.length > UI_MAX_TABLE_COLUMNS) {
    return false;
  }
  const colKeys = new Set<string>();
  for (const col of node.columns) {
    if (
      !isRecord(col) ||
      typeof col.key !== "string" ||
      !col.key ||
      RESERVED_KEYS.has(col.key) ||
      colKeys.has(col.key) ||
      typeof col.label !== "string" ||
      !col.label ||
      (col.align !== undefined && col.align !== "left" && col.align !== "right") ||
      !optBool(col.mono) ||
      !optBool(col.sortable)
    ) {
      return false;
    }
    colKeys.add(col.key);
  }
  if (!Array.isArray(node.rows) || node.rows.length > UI_MAX_TABLE_ROWS) return false;
  if (displayOnly && (node.actions !== undefined || node.detail_screen !== undefined)) return false;
  if (!validOptionalActions(node.actions, depth + 1, state)) return false;
  const rowIds = new Set<string>();
  for (const row of node.rows) {
    if (
      !isRecord(row) ||
      typeof row.id !== "string" ||
      !row.id ||
      rowIds.has(row.id) ||
      !isRecord(row.cells) ||
      !optTone(row.tone, displayOnly)
    ) {
      return false;
    }
    if (displayOnly && (row.actions !== undefined || row.params !== undefined)) return false;
    for (const [k, v] of Object.entries(row.cells)) {
      if (!colKeys.has(k) || !validTableCellValue(v)) return false;
    }
    if (!validOptionalActions(row.actions, depth + 1, state)) return false;
    rowIds.add(row.id);
  }
  return true;
}

function validChartNode(node: Record<string, unknown>, displayOnly: boolean): boolean {
  if (!optStr(node.id) || !optStr(node.title) || !optStr(node.subtitle) || !optStr(node.unit)) {
    return false;
  }
  if (typeof node.kind !== "string" || !CHART_KIND_SET.has(node.kind)) return false;
  if (!Array.isArray(node.points) || node.points.length === 0 || node.points.length > UI_MAX_CHART_POINTS) {
    return false;
  }
  if (
    node.height !== undefined &&
    (typeof node.height !== "number" || !Number.isFinite(node.height))
  ) {
    return false;
  }
  return node.points.every(
    (p) =>
      isRecord(p) &&
      typeof p.label === "string" &&
      p.label.length > 0 &&
      isBoundedNumber(p.value) &&
      optTone(p.tone, displayOnly),
  );
}

function validNode(
  node: unknown,
  depth: number,
  state: { count: number },
  allowScreen: boolean,
  displayOnly = false,
): boolean {
  if (depth > MAX_TREE_DEPTH || state.count >= MAX_TREE_NODES) return false;
  if (!isRecord(node) || typeof node.type !== "string" || !node.type) return false;
  state.count += 1;

  if (!NODE_TYPE_SET.has(node.type)) {
    // Unknown node type from a newer server -> allowed in full screens for forward-compatible fallback;
    // rejected in chat display blocks so Transcript degrades cleanly to `block.text`.
    return !displayOnly;
  }
  if (displayOnly) {
    if (!DISPLAY_BLOCK_TYPE_SET.has(node.type)) return false;
    if (node.actions !== undefined) return false;
  }

  switch (node.type) {
    case "screen":
      if (!allowScreen) return false;
      return (
        optStr(node.id) &&
        typeof node.title === "string" &&
        optStr(node.subtitle) &&
        Array.isArray(node.children) &&
        validOptionalActions(node.actions, depth + 1, state) &&
        node.children.every((c) => validNode(c, depth + 1, state, false))
      );
    case "section":
      return (
        optStr(node.id) &&
        typeof node.title === "string" &&
        optStr(node.subtitle) &&
        Array.isArray(node.children) &&
        validOptionalActions(node.actions, depth + 1, state) &&
        node.children.every((c) => validNode(c, depth + 1, state, false, displayOnly))
      );
    case "list":
      return (
        optStr(node.id) &&
        optBool(node.searchable) &&
        optStr(node.search_query) &&
        optStr(node.search_param) &&
        optStr(node.detail_screen) &&
        optStr(node.next) &&
        optStr(node.empty_title) &&
        optStr(node.empty_body) &&
        Array.isArray(node.items) &&
        node.items.every((it) => validListItem(it, depth + 1, state)) &&
        validOptionalActions(node.actions, depth + 1, state)
      );
    case "table":
      return validTableNode(node, depth, state, displayOnly);
    case "form":
      return (
        typeof node.id === "string" &&
        node.id.length > 0 &&
        optStr(node.screen) &&
        typeof node.action === "string" &&
        node.action.length > 0 &&
        optStr(node.title) &&
        optStr(node.submit_label) &&
        optStr(node.cancel_label) &&
        optTone(node.tone, false) &&
        Array.isArray(node.fields) &&
        node.fields.every(validField) &&
        (node.params === undefined || isRecord(node.params))
      );
    case "stat":
      return (
        optStr(node.id) &&
        typeof node.label === "string" &&
        typeof node.value === "string" &&
        optStr(node.delta) &&
        optTone(node.tone, displayOnly) &&
        optIcon(node.icon, displayOnly)
      );
    case "chart":
      return validChartNode(node, displayOnly);
    case "badge":
      return (
        optStr(node.id) &&
        typeof node.label === "string" &&
        node.label.length > 0 &&
        optTone(node.tone, displayOnly) &&
        optIcon(node.icon, displayOnly)
      );
    case "progress":
      return (
        optStr(node.id) &&
        optStr(node.label) &&
        optStr(node.detail) &&
        optTone(node.tone, displayOnly) &&
        isBoundedNumber(node.value) &&
        node.value >= 0 &&
        (node.max === undefined || (isBoundedNumber(node.max) && node.max > 0))
      );
    case "key_value":
      return (
        optStr(node.id) &&
        optStr(node.title) &&
        Array.isArray(node.items) &&
        node.items.every(
          (it) =>
            isRecord(it) &&
            typeof it.label === "string" &&
            typeof it.value === "string" &&
            optBool(it.mono),
        )
      );
    case "markdown":
      return optStr(node.id) && typeof node.text === "string";
    case "callout":
      return (
        optStr(node.id) &&
        typeof node.title === "string" &&
        typeof node.body === "string" &&
        optTone(node.tone, displayOnly) &&
        validOptionalActions(node.actions, depth + 1, state)
      );
    case "empty":
      return (
        optStr(node.id) &&
        typeof node.title === "string" &&
        optStr(node.body) &&
        optIcon(node.icon, displayOnly) &&
        validOptionalActions(node.actions, depth + 1, state)
      );
    case "widget":
      return (
        optStr(node.id) &&
        typeof node.name === "string" &&
        node.name.length > 0 &&
        (node.props === undefined || isRecord(node.props)) &&
        (node.fallback === undefined || validNode(node.fallback, depth + 1, state, false))
      );
    default:
      return !displayOnly;
  }
}

/** Validates a display-only `Helyx.UI` block embedded inside a chat `UIBlock`. */
export function parseUiChatBlock(version: unknown, rawBlock: unknown): UiDisplayNode | null {
  if (!isSupportedUiVersion(version)) return null;
  if (!validNode(rawBlock, 0, { count: 0 }, false, true)) return null;
  return rawBlock as UiDisplayNode;
}

export function parseUiRenderReply(raw: unknown): UiRenderReply | null {
  if (!isRecord(raw) || !isSupportedUiVersion(raw.version)) return null;
  if (typeof raw.screen !== "string" || !raw.screen) return null;
  if (!isRecord(raw.tree) || raw.tree.type !== "screen") return null;
  if (!validNode(raw.tree, 0, { count: 0 }, true)) return null;
  const topics = Array.isArray(raw.topics)
    ? raw.topics.filter((t): t is string => typeof t === "string" && t.length > 0)
    : [];
  return {
    version: raw.version as number,
    screen: raw.screen,
    topics,
    tree: raw.tree as unknown as UiScreenNode,
  };
}

export function parseUiActionOutcome(raw: unknown): UiActionOutcome | null {
  if (!isRecord(raw) || !isSupportedUiVersion(raw.version)) return null;
  const version = raw.version as number;

  if (raw.status === "ok") {
    const out: Extract<UiActionOutcome, { status: "ok" }> = { version, status: "ok" };
    if (typeof raw.toast === "string" && raw.toast) out.toast = raw.toast;
    if (typeof raw.close_sheet === "boolean") out.close_sheet = raw.close_sheet;
    if (typeof raw.refresh === "boolean") out.refresh = raw.refresh;
    if (isRecord(raw.data)) out.data = raw.data;
    if (isRecord(raw.navigate) && typeof raw.navigate.screen === "string" && raw.navigate.screen) {
      const params = asScreenParams(raw.navigate.params);
      out.navigate = params ? { screen: raw.navigate.screen, params } : { screen: raw.navigate.screen };
    }
    return out;
  }

  if (raw.status === "invalid" && isRecord(raw.errors)) {
    const errors: Record<string, string> = {};
    for (const [k, v] of Object.entries(raw.errors)) {
      if (typeof v === "string") errors[k] = v;
    }
    const out: Extract<UiActionOutcome, { status: "invalid" }> = { version, status: "invalid", errors };
    if (typeof raw.message === "string" && raw.message) out.message = raw.message;
    return out;
  }

  if (raw.status === "conflict" && typeof raw.message === "string" && raw.message) {
    const out: Extract<UiActionOutcome, { status: "conflict" }> = { version, status: "conflict", message: raw.message };
    if (isRecord(raw.errors)) {
      const errors: Record<string, string> = {};
      for (const [k, v] of Object.entries(raw.errors)) {
        if (typeof v === "string") errors[k] = v;
      }
      out.errors = errors;
    }
    return out;
  }

  return null;
}

// --- Tree lookup helpers (lists & live sheets) ---

export interface ListPaginationState {
  items: UiListItem[];
  next: string | null;
}

export type PaginationMap = Record<string, ListPaginationState>;

/** Counts string `id` occurrences across a sibling list once in O(n). */
export function countSiblingIds(siblings: readonly UiNode[]): Map<string, number> {
  const counts = new Map<string, number>();
  for (const s of siblings) {
    const id = (s as { id?: unknown }).id;
    if (typeof id === "string" && id.length > 0) {
      counts.set(id, (counts.get(id) ?? 0) + 1);
    }
  }
  return counts;
}

/**
 * Structural path segment for a child node. Uses its stable `id` when unique among
 * siblings (O(1) via precomputed `idCounts`), falling back to `index` if absent
 * or duplicated in raw wire JSON so duplicate sibling IDs never collide.
 */
export function nodePathSegment(
  node: UiNode,
  index: number,
  idCounts?: ReadonlyMap<string, number>,
): string {
  const id = (node as { id?: unknown }).id;
  if (typeof id === "string" && id.length > 0) {
    if (!idCounts || idCounts.get(id) === 1) return `id:${id}`;
  }
  return String(index);
}

/** Deterministic list key combining structural path and optional `list.id` so duplicate IDs never collide. */
export function listKeyOf(node: UiListNode, path: string): string {
  return node.id ? `${path}#${node.id}` : path;
}

/** Deterministic key for a `sheet` action so duplicate sheet IDs across rows resolve unambiguously. */
export function sheetActionKey(ownerPath: string, actionIndex: number, sheetId: string): string {
  return `${ownerPath}:act:${actionIndex}:sheet:${sheetId}`;
}

/** Structural path prefix for nodes rendered inside an open sheet. */
export function sheetContentPath(sheetKey: string): string {
  return `${sheetKey}/content`;
}

/**
 * Unambiguous owner path for actions on a `table` row.
 * Uses `/` + `row:` (never valid inside an ID) so a table with `id: "orders:row:1"`
 * can never collide with row `"1"` in table `id: "orders"`.
 */
export function tableRowOwnerPath(tablePath: string, rowId: string): string {
  return `${tablePath}/row:${encodeURIComponent(rowId)}`;
}

/**
 * Finds a `list` node matching `targetKey` anywhere in the rendered tree,
 * including inside sections and sheet content, using the exact same paths as rendering.
 */
export function findListByKey(
  tree: UiScreenNode,
  targetKey: string,
  paginationByList?: PaginationMap,
): UiListNode | null {
  function inActions(actions: readonly UiAction[] | undefined, ownerPath: string): UiListNode | null {
    if (!actions) return null;
    for (let i = 0; i < actions.length; i++) {
      const act = actions[i];
      if (act.type === "sheet") {
        const key = sheetActionKey(ownerPath, i, act.id);
        const found = inNode(act.content, sheetContentPath(key));
        if (found) return found;
      }
    }
    return null;
  }

  function inNode(node: UiNode, path: string): UiListNode | null {
    if (node.type === "list") {
      const list = node as UiListNode;
      const lKey = listKeyOf(list, path);
      if (lKey === targetKey) return list;
      const fromOwn = inActions(list.actions, path);
      if (fromOwn) return fromOwn;
      const allItems = paginationByList?.[lKey]?.items
        ? [...list.items, ...paginationByList[lKey].items]
        : list.items;
      for (const item of allItems) {
        const fromItem = inActions(item.actions, `${lKey}:item:${item.id}`);
        if (fromItem) return fromItem;
      }
      return null;
    }
    if (node.type === "screen" || node.type === "section") {
      const container = node as Extract<UiNode, { type: "screen" | "section" }>;
      const fromOwn = inActions(container.actions, path);
      if (fromOwn) return fromOwn;
      const counts = countSiblingIds(container.children);
      for (let i = 0; i < container.children.length; i++) {
        const child = container.children[i];
        const found = inNode(child, `${path}/${nodePathSegment(child, i, counts)}`);
        if (found) return found;
      }
      return null;
    }
    if (node.type === "table") {
      const tbl = node as UiTableNode;
      const fromOwn = inActions(tbl.actions, path);
      if (fromOwn) return fromOwn;
      for (const row of tbl.rows) {
        const fromRow = inActions(row.actions, tableRowOwnerPath(path, row.id));
        if (fromRow) return fromRow;
      }
      return null;
    }
    if (node.type === "callout" || node.type === "empty") {
      return inActions((node as Extract<UiNode, { type: "callout" | "empty" }>).actions, path);
    }
    if (node.type === "widget") {
      const w = node as UiWidgetNode;
      return w.fallback ? inNode(w.fallback, `${path}/fallback`) : null;
    }
    return null;
  }

  return inNode(tree, "root");
}

/**
 * Finds a `sheet` action by its deterministic `sheetKey` across the rendered tree.
 */
export function findSheetByKey(tree: UiScreenNode, targetKey: string): UiSheetAction | null {
  function inActions(actions: readonly UiAction[] | undefined, ownerPath: string): UiSheetAction | null {
    if (!actions) return null;
    for (let i = 0; i < actions.length; i++) {
      const act = actions[i];
      if (act.type === "sheet") {
        const key = sheetActionKey(ownerPath, i, act.id);
        if (key === targetKey) return act;
        const nested = inNode(act.content, sheetContentPath(key));
        if (nested) return nested;
      }
    }
    return null;
  }

  function inNode(node: UiNode, path: string): UiSheetAction | null {
    if (node.type === "screen" || node.type === "section") {
      const container = node as Extract<UiNode, { type: "screen" | "section" }>;
      const fromOwn = inActions(container.actions, path);
      if (fromOwn) return fromOwn;
      const counts = countSiblingIds(container.children);
      for (let i = 0; i < container.children.length; i++) {
        const child = container.children[i];
        const found = inNode(child, `${path}/${nodePathSegment(child, i, counts)}`);
        if (found) return found;
      }
      return null;
    }
    if (node.type === "list") {
      const list = node as UiListNode;
      const lKey = listKeyOf(list, path);
      const fromOwn = inActions(list.actions, path);
      if (fromOwn) return fromOwn;
      for (const item of list.items) {
        const fromItem = inActions(item.actions, `${lKey}:item:${item.id}`);
        if (fromItem) return fromItem;
      }
      return null;
    }
    if (node.type === "table") {
      const tbl = node as UiTableNode;
      const fromOwn = inActions(tbl.actions, path);
      if (fromOwn) return fromOwn;
      for (const row of tbl.rows) {
        const fromRow = inActions(row.actions, tableRowOwnerPath(path, row.id));
        if (fromRow) return fromRow;
      }
      return null;
    }
    if (node.type === "callout" || node.type === "empty") {
      return inActions((node as Extract<UiNode, { type: "callout" | "empty" }>).actions, path);
    }
    if (node.type === "widget") {
      const w = node as UiWidgetNode;
      return w.fallback ? inNode(w.fallback, `${path}/fallback`) : null;
    }
    return null;
  }

  return inNode(tree, "root");
}

/** Returns true if `node` is a `form` or contains any descendant `form` inside sections. */
export function nodeContainsForm(node: UiNode): boolean {
  if (node.type === "form") return true;
  if (node.type === "screen" || node.type === "section") {
    return (node as Extract<UiNode, { type: "screen" | "section" }>).children.some(nodeContainsForm);
  }
  if (node.type === "widget") {
    const w = node as UiWidgetNode;
    return w.fallback ? nodeContainsForm(w.fallback) : false;
  }
  return false;
}

/** Finds a `form` node at `targetPath` under `rootNode` using the same O(n) path indexing as rendering. */
export function findFormByPath(
  rootNode: UiNode,
  targetPath: string,
  rootPath = "root",
): UiFormNode | null {
  function inNode(node: UiNode, path: string): UiFormNode | null {
    if (node.type === "form" && path === targetPath) {
      return node as UiFormNode;
    }
    if (node.type === "screen" || node.type === "section") {
      const container = node as Extract<UiNode, { type: "screen" | "section" }>;
      const counts = countSiblingIds(container.children);
      for (let i = 0; i < container.children.length; i++) {
        const child = container.children[i];
        const found = inNode(child, `${path}/${nodePathSegment(child, i, counts)}`);
        if (found) return found;
      }
    }
    if (node.type === "widget") {
      const w = node as UiWidgetNode;
      return w.fallback ? inNode(w.fallback, `${path}/fallback`) : null;
    }
    return null;
  }
  return inNode(rootNode, rootPath);
}

/** Validates external URLs to `https:`, `http:`, or `mailto:` with no control characters or whitespace. */
export function isSafeExternalUrl(url: string): boolean {
  if (/[\u0000-\u001f\u007f]/.test(url)) return false;
  const trimmed = url.trim();
  if (!trimmed || trimmed.length > 2_048 || /\s/.test(trimmed)) return false;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol === "http:" || parsed.protocol === "https:") {
      return parsed.hostname.length > 0;
    }
    if (parsed.protocol === "mailto:") {
      return parsed.pathname.includes("@") && parsed.pathname.trim().length >= 3;
    }
    return false;
  } catch {
    return false;
  }
}

/** Local case-insensitive filter for non-paginated `list` items. */
export function filterListItems(items: readonly UiListItem[], query: string): UiListItem[] {
  const needle = query.trim().toLowerCase();
  if (!needle) return [...items];
  return items.filter((item) => {
    const hay = [item.title, item.subtitle ?? "", item.meta ?? "", item.badge != null ? String(item.badge) : ""]
      .join(" ")
      .toLowerCase();
    return hay.includes(needle);
  });
}

/** Reads a `table` row cell safely without prototype-chain lookup. */
export function readTableCell(row: UiTableRow, colKey: string): UiTableCellValue {
  if (!Object.prototype.hasOwnProperty.call(row.cells, colKey)) return null;
  const v = row.cells[colKey];
  return v === undefined ? null : v;
}

/** Formats a `table` cell value for display on Desktop and Mobile. */
export function formatTableCell(value: UiTableCellValue | undefined): string {
  if (value === null || value === undefined) return "—";
  if (typeof value === "boolean") return value ? "Yes" : "No";
  if (typeof value === "number") return Number.isFinite(value) ? String(value) : "—";
  return value;
}

function cellTypeRank(val: UiTableCellValue): number {
  if (typeof val === "boolean") return 0;
  if (typeof val === "number") return 1;
  return 2;
}

/**
 * Stable, transitive client-side sort for `table` rows.
 * Null/empty cells always sort last; mixed cell types order strictly by type rank
 * (`boolean < number < string`) so comparisons remain transitive.
 */
export function sortTableRows(
  rows: readonly UiTableRow[],
  colKey: string,
  direction: "asc" | "desc",
): UiTableRow[] {
  const dir = direction === "asc" ? 1 : -1;
  return rows
    .map((row, idx) => ({ row, idx, val: readTableCell(row, colKey) }))
    .sort((a, b) => {
      const aEmpty = a.val === null || a.val === "";
      const bEmpty = b.val === null || b.val === "";
      if (aEmpty && bEmpty) return a.idx - b.idx;
      if (aEmpty) return 1;
      if (bEmpty) return -1;
      const rankDelta = cellTypeRank(a.val) - cellTypeRank(b.val);
      if (rankDelta !== 0) return rankDelta * dir;
      let cmp = 0;
      if (typeof a.val === "number" && typeof b.val === "number") {
        cmp = a.val - b.val;
      } else if (typeof a.val === "boolean" && typeof b.val === "boolean") {
        cmp = Number(a.val) - Number(b.val);
      } else {
        cmp = String(a.val).localeCompare(String(b.val), undefined, {
          numeric: true,
          sensitivity: "base",
        });
      }
      return cmp !== 0 ? cmp * dir : a.idx - b.idx;
    })
    .map((entry) => entry.row);
}

/** Clamps a progress bar value/max pair to an integer-friendly percentage in `0..100`. */
export function computeProgressPercent(value: number, max = 100): number {
  if (!Number.isFinite(value) || !Number.isFinite(max) || max <= 0) return 0;
  return Math.max(0, Math.min(100, (value / max) * 100));
}

export interface ChartGeometryItem {
  label: string;
  axisLabel: string;
  value: number;
  tone?: UiTone;
  x: number;
  y: number;
  width: number;
  height: number;
  cx: number;
  cy: number;
  showLabel: boolean;
}

export interface ChartGeometry {
  width: number;
  height: number;
  plotLeft: number;
  plotRight: number;
  plotTop: number;
  plotBottom: number;
  baselineY: number;
  minValue: number;
  maxValue: number;
  minLabel: string;
  maxLabel: string;
  midLabel: string;
  items: ChartGeometryItem[];
  polylinePoints: string;
}

function normalizeZero(n: number): number {
  return Object.is(n, -0) || Math.abs(n) === 0 ? 0 : n;
}

function trimFixed(n: number, decimals: number): string {
  const fixed = normalizeZero(n).toFixed(decimals);
  if (decimals === 0) return fixed === "-0" ? "0" : fixed;
  const trimmed = fixed.replace(/(\.\d*?[1-9])0+$/, "$1").replace(/\.0+$/, "");
  return trimmed === "-0" ? "0" : trimmed;
}

function formatExp(value: number, sig: number): string {
  const v = normalizeZero(value);
  if (v === 0) return "0";
  return v.toExponential(sig).replace(/(\.\d*?[1-9])0+e/, "$1e").replace(/\.0+e/, "e");
}

function formatFullExp(value: number): string {
  const v = normalizeZero(value);
  return v === 0 ? "0" : v.toExponential();
}

function ticksDistinct(a: string, b: string, c: string): boolean {
  return a !== b && b !== c && a !== c;
}

/** Formats `[min, mid, max]` axis ticks using ONE consistent notation across all three ticks. */
function formatChartAxisTicks(
  minValue: number,
  midValue: number,
  maxValue: number,
  span: number,
): [string, string, string] {
  const maxAbs = Math.max(Math.abs(minValue), Math.abs(maxValue));
  const distinctValues = minValue < midValue && midValue < maxValue;

  const tryFormat = (fmt: (v: number) => string): [string, string, string] | null => {
    const a = fmt(minValue);
    const b = fmt(midValue);
    const c = fmt(maxValue);
    return !distinctValues || ticksDistinct(a, b, c) ? [a, b, c] : null;
  };

  if (maxAbs >= 1e9 || (span > 0 && span < 1e-4)) {
    for (let sig = 1; sig <= 8; sig++) {
      const out = tryFormat((v) => formatExp(v, sig));
      if (out) return out;
    }
    return [formatFullExp(minValue), formatFullExp(midValue), formatFullExp(maxValue)];
  }

  if (maxAbs >= 999_950 && span >= 200_000) {
    const out = tryFormat((v) => (normalizeZero(v) === 0 ? "0" : `${trimFixed(v / 1_000_000, 1)}M`));
    if (out) return out;
  } else if (maxAbs >= 10_000 && span >= 2_000) {
    const out = tryFormat((v) => (normalizeZero(v) === 0 ? "0" : `${trimFixed(v / 1_000, 1)}k`));
    if (out) return out;
  }

  const startDec =
    span > 0 && span < 10
      ? Math.min(6, Math.max(1, Math.ceil(-Math.log10(span)) + 1))
      : span > 0 && span < 100
        ? 1
        : 0;
  for (let dec = startDec; dec <= 8; dec++) {
    const out = tryFormat((v) => trimFixed(v, dec));
    if (out) return out;
  }
  return [formatFullExp(minValue), formatFullExp(midValue), formatFullExp(maxValue)];
}

/** Formats the exact point value (preserving full precision) for tooltips and screen readers. */
export function formatChartTooltipValue(value: number, unit?: string): string {
  const v = normalizeZero(value);
  const numStr = String(v);
  if (!unit) return numStr;
  const sep = /^[a-zA-Z]/.test(unit) && unit.length > 2 ? " " : "";
  return `${numStr}${sep}${unit}`;
}

function truncateAxisLabel(label: string, maxChars = 10): string {
  if (label.length <= maxChars) return label;
  return `${label.slice(0, Math.max(1, maxChars - 1))}…`;
}

/** Pure SVG layout geometry shared by Desktop `<svg>` and Mobile `react-native-svg`. */
export function computeChartGeometry(
  kind: UiChartKind,
  points: readonly UiChartPoint[],
  width = 400,
  rawHeight = 200,
): ChartGeometry {
  const height = Math.max(120, Math.min(400, Math.round(Number.isFinite(rawHeight) ? rawHeight : 200)));

  let minData = Infinity;
  let maxData = -Infinity;
  for (const p of points) {
    if (p.value < minData) minData = p.value;
    if (p.value > maxData) maxData = p.value;
  }
  if (!Number.isFinite(minData) || !Number.isFinite(maxData)) {
    minData = 0;
    maxData = 1;
  }

  let minValue = kind === "bar" ? Math.min(0, minData) : minData;
  let maxValue = kind === "bar" ? Math.max(0, maxData) : maxData;
  if (maxValue === minValue) {
    if (minValue >= 0) {
      minValue = 0;
      maxValue = maxData > 0 ? maxData : 1;
    } else {
      maxValue = 0;
      minValue = minData;
    }
    if (maxValue === minValue) maxValue = minValue + 1;
  }

  // Use direct subtraction when `maxValue - minValue` is finite (preserving full float precision
  // on narrow high-magnitude ranges); fall back to scaled subtraction only when span overflows.
  const rawSpan = maxValue - minValue;
  const useDirect = Number.isFinite(rawSpan) && rawSpan > 0;
  const scale = Math.max(Math.abs(minValue), Math.abs(maxValue), 1);
  const scaledMin = minValue / scale;
  const scaledMax = maxValue / scale;
  const scaledSpan = scaledMax - scaledMin || 1;
  const spanForFormat = useDirect ? rawSpan : scale * scaledSpan;
  const midValue = useDirect ? minValue + rawSpan / 2 : (scaledMin + scaledSpan / 2) * scale;

  const [minLabel, midLabel, maxLabel] = formatChartAxisTicks(minValue, midValue, maxValue, spanForFormat);

  const longestTick = Math.max(minLabel.length, maxLabel.length, midLabel.length);
  const plotLeft = Math.max(44, Math.min(112, longestTick * 6.8 + 14));
  const plotRight = Math.max(plotLeft + 40, width - 22);
  const plotTop = 14;
  const plotBottom = height - 28;
  const plotWidth = plotRight - plotLeft;
  const plotHeight = Math.max(20, plotBottom - plotTop);

  const yOf = (val: number) =>
    useDirect
      ? plotTop + ((maxValue - val) / rawSpan) * plotHeight
      : plotTop + ((scaledMax - val / scale) / scaledSpan) * plotHeight;
  const clampedZero = Math.max(minValue, Math.min(maxValue, 0));
  const baselineY = yOf(clampedZero);

  const count = Math.max(1, points.length);
  const labelStride = count <= 6 ? 1 : Math.ceil(count / 5);
  const slotWidth = plotWidth / count;
  const barWidth = Math.max(4, Math.min(44, slotWidth * 0.62));
  const maxChars = count <= 4 ? 12 : count <= 7 ? 9 : 8;

  const items: ChartGeometryItem[] = points.map((p, i) => {
    const cx =
      kind === "line" && count > 1
        ? plotLeft + (i / (count - 1)) * plotWidth
        : plotLeft + slotWidth * i + slotWidth / 2;
    const cy = yOf(p.value);
    const rawBarH = Math.abs(baselineY - cy);
    const barH = p.value === 0 ? 0 : Math.max(1, rawBarH);
    const barY = p.value === 0 ? baselineY : Math.min(cy, baselineY);
    const showLabel = i === 0 || i === count - 1 || (i % labelStride === 0 && count - 1 - i >= labelStride / 2);
    return {
      label: p.label,
      axisLabel: truncateAxisLabel(p.label, maxChars),
      value: p.value,
      tone: p.tone,
      x: cx - barWidth / 2,
      y: barY,
      width: barWidth,
      height: barH,
      cx,
      cy,
      showLabel,
    };
  });

  const polylinePoints = items.map((it) => `${it.cx.toFixed(1)},${it.cy.toFixed(1)}`).join(" ");

  return {
    width,
    height,
    plotLeft,
    plotRight,
    plotTop,
    plotBottom,
    baselineY,
    minValue,
    maxValue,
    minLabel,
    maxLabel,
    midLabel,
    items,
    polylinePoints,
  };
}

/** Computes initial values for a `form` from `form.values` and per-field defaults. */
export function initialFormValues(form: UiFormNode): Record<string, UiFieldValue> {
  const out: Record<string, UiFieldValue> = {};
  for (const field of form.fields) {
    const fromForm =
      form.values && Object.prototype.hasOwnProperty.call(form.values, field.name)
        ? form.values[field.name]
        : undefined;
    const raw = fromForm !== undefined ? fromForm : field.value;
    if (field.type === "toggle") {
      out[field.name] = typeof raw === "boolean" ? raw : false;
    } else if (raw !== undefined) {
      out[field.name] = raw;
    } else if (field.type === "select" || field.type === "segmented") {
      out[field.name] = field.options?.[0]?.value ?? "";
    } else {
      out[field.name] = "";
    }
  }
  return out;
}

/** Runs instant local client validation on a `form` before sending `ui.action`. */
export function validateFormLocally(
  form: UiFormNode,
  values: Record<string, UiFieldValue>,
): Record<string, string> {
  const errors: Record<string, string> = {};
  for (const field of form.fields) {
    const raw = values[field.name];
    if (field.required) {
      const empty =
        raw === null ||
        raw === undefined ||
        (typeof raw === "string" && raw.trim() === "") ||
        (field.type === "toggle" && raw !== true);
      if (empty) {
        errors[field.name] = `${field.label} is required.`;
        continue;
      }
    }
    if (field.type === "number" && raw !== null && raw !== undefined && raw !== "") {
      const num = typeof raw === "number" ? raw : Number(raw);
      if (!Number.isFinite(num)) {
        errors[field.name] = `${field.label} must be a valid number.`;
        continue;
      }
      if (typeof field.min === "number" && num < field.min) {
        errors[field.name] = `${field.label} must be at least ${field.min}.`;
        continue;
      }
      if (typeof field.max === "number" && num > field.max) {
        errors[field.name] = `${field.label} must be at most ${field.max}.`;
        continue;
      }
    }
    if ((field.type === "select" || field.type === "segmented") && typeof raw === "string" && raw !== "" && field.options) {
      if (!field.options.some((o) => o.value === raw)) {
        errors[field.name] = `Choose a valid option for ${field.label}.`;
      }
    }
  }
  return errors;
}

/**
 * Coerces form draft values into typed wire params and merges hidden `params`
 * (e.g., record `id`, `rev`) underneath declared field values.
 * Callers pass `baseParams` when the draft is dirty so background refreshes cannot
 * silently overwrite optimistic concurrency tokens.
 */
export function buildFormSubmitParams(
  form: UiFormNode,
  values: Record<string, UiFieldValue>,
  baseParams?: Record<string, unknown>,
): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  const hiddenParams = baseParams !== undefined ? baseParams : form.params;
  if (hiddenParams) {
    for (const [k, v] of Object.entries(hiddenParams)) {
      if (k === "__proto__" || k === "prototype" || k === "constructor") continue;
      Object.defineProperty(out, k, { value: v, enumerable: true, writable: true, configurable: true });
    }
  }
  for (const field of form.fields) {
    const raw = values[field.name];
    let val: unknown;
    if (field.type === "number") {
      if (raw === "" || raw === null || raw === undefined) {
        val = null;
      } else {
        const num = typeof raw === "number" ? raw : Number(raw);
        val = Number.isFinite(num) ? num : raw;
      }
    } else if (field.type === "toggle") {
      val = Boolean(raw);
    } else {
      val = raw ?? "";
    }
    Object.defineProperty(out, field.name, { value: val, enumerable: true, writable: true, configurable: true });
  }
  return out;
}

const UNCERTAIN_INVOKE_CODES = new Set([
  "timeout",
  "disconnected",
  "not_connected",
  "unavailable",
  "cancelled",
]);

/**
 * Returns true when an error from `ui.action` is a definite server response
 * (so a retry should rotate `request_id`), false for uncertain transport/timeout failures
 * (so a retry should reuse `request_id` for idempotency).
 */
export function isDefiniteServerError(err: unknown): boolean {
  return err instanceof InvokeError && err.code !== null && !UNCERTAIN_INVOKE_CODES.has(err.code);
}

let reqSeq = 0;

/** Generates a compact unique `request_id` for idempotent `ui.action` dispatch. */
export function makeRequestId(): string {
  reqSeq += 1;
  const rand = Math.random().toString(36).slice(2, 10);
  return `ui_${Date.now().toString(36)}_${reqSeq}_${rand}`;
}
