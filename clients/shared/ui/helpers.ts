// Shared runtime boundary parsers, tree lookup helpers, form draft preservation,
// local list filter, and URL validation helpers for Desktop and Mobile `Helyx.UI` renderers.

import { InvokeError } from "../invoke";
import type { ScreenParams } from "../screenNav";
import { isSupportedUiVersion } from "../uiFallback";
import {
  UI_FIELD_TYPES,
  UI_ICONS,
  UI_NODE_TYPES,
  UI_WORKSPACES,
  type UiAction,
  type UiActionOutcome,
  type UiFieldValue,
  type UiFormNode,
  type UiIconName,
  type UiListItem,
  type UiListNode,
  type UiNode,
  type UiRenderReply,
  type UiScreenError,
  type UiScreenMeta,
  type UiScreenNode,
  type UiScreensReply,
  type UiSheetAction,
  type UiWorkspace,
} from "./types";

const ICON_SET = new Set<string>(UI_ICONS);
const WORKSPACE_SET = new Set<string>(UI_WORKSPACES);
const NODE_TYPE_SET = new Set<string>(UI_NODE_TYPES);
const FIELD_TYPE_SET = new Set<string>(UI_FIELD_TYPES);
export const UI_MAX_DEPTH = 16;
export const UI_MAX_NODES = 1_000;
const MAX_TREE_DEPTH = UI_MAX_DEPTH;
const MAX_TREE_NODES = UI_MAX_NODES;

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
  if (!isRecord(item) || typeof item.id !== "string" || !item.id || typeof item.title !== "string" || !item.title) {
    return false;
  }
  return validOptionalActions(item.actions, depth + 1, state);
}

function validNode(
  node: unknown,
  depth: number,
  state: { count: number },
  allowScreen: boolean,
): boolean {
  if (depth > MAX_TREE_DEPTH || state.count >= MAX_TREE_NODES) return false;
  if (!isRecord(node) || typeof node.type !== "string" || !node.type) return false;
  state.count += 1;

  if (!NODE_TYPE_SET.has(node.type)) {
    // Unknown node type from a newer server -> allowed so UI renders forward-compatible fallback.
    return true;
  }

  switch (node.type) {
    case "screen":
      if (!allowScreen) return false;
      return (
        typeof node.title === "string" &&
        Array.isArray(node.children) &&
        validOptionalActions(node.actions, depth + 1, state) &&
        node.children.every((c) => validNode(c, depth + 1, state, false))
      );
    case "section":
      return (
        typeof node.title === "string" &&
        Array.isArray(node.children) &&
        validOptionalActions(node.actions, depth + 1, state) &&
        node.children.every((c) => validNode(c, depth + 1, state, false))
      );
    case "list":
      return (
        Array.isArray(node.items) &&
        node.items.every((it) => validListItem(it, depth + 1, state)) &&
        validOptionalActions(node.actions, depth + 1, state)
      );
    case "form":
      return (
        typeof node.id === "string" &&
        node.id.length > 0 &&
        typeof node.action === "string" &&
        node.action.length > 0 &&
        Array.isArray(node.fields) &&
        node.fields.every(validField) &&
        (node.params === undefined || isRecord(node.params))
      );
    case "stat":
      return typeof node.label === "string" && typeof node.value === "string";
    case "key_value":
      return (
        Array.isArray(node.items) &&
        node.items.every((it) => isRecord(it) && typeof it.label === "string" && typeof it.value === "string")
      );
    case "markdown":
      return typeof node.text === "string";
    case "callout":
      return (
        typeof node.title === "string" &&
        typeof node.body === "string" &&
        validOptionalActions(node.actions, depth + 1, state)
      );
    case "empty":
      return typeof node.title === "string" && validOptionalActions(node.actions, depth + 1, state);
    default:
      return true;
  }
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
    if (node.type === "callout" || node.type === "empty") {
      return inActions((node as Extract<UiNode, { type: "callout" | "empty" }>).actions, path);
    }
    return null;
  }

  return inNode(tree, "root");
}

/**
 * Finds a `sheet` action by its deterministic `sheetKey` across the rendered tree
 * AND any paginated list items so duplicate sheet IDs and page-2 rows resolve accurately.
 */
export function findSheetByKey(
  tree: UiScreenNode,
  targetKey: string,
  paginationByList?: PaginationMap,
): UiSheetAction | null {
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
      const allItems = paginationByList?.[lKey]?.items
        ? [...list.items, ...paginationByList[lKey].items]
        : list.items;
      for (const item of allItems) {
        const fromItem = inActions(item.actions, `${lKey}:item:${item.id}`);
        if (fromItem) return fromItem;
      }
      return null;
    }
    if (node.type === "callout" || node.type === "empty") {
      return inActions((node as Extract<UiNode, { type: "callout" | "empty" }>).actions, path);
    }
    return null;
  }

  return inNode(tree, "root");
}

/** Finds a `form` node at `targetPath` in `tree` (root or inside sections) using the same O(n) path indexing as rendering. */
export function findFormByPath(tree: UiScreenNode, targetPath: string): UiFormNode | null {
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
    return null;
  }
  return inNode(tree, "root");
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

/**
 * Merges fresh server form defaults into an active draft while preserving every
 * field the user has already edited (`dirtyFields`).
 */
export function mergeFormDraft(
  prevDraft: Record<string, UiFieldValue>,
  dirtyFields: ReadonlySet<string>,
  form: UiFormNode,
): Record<string, UiFieldValue> {
  const fresh = initialFormValues(form);
  const out: Record<string, UiFieldValue> = { ...fresh };
  for (const field of form.fields) {
    if (dirtyFields.has(field.name) && Object.prototype.hasOwnProperty.call(prevDraft, field.name)) {
      out[field.name] = prevDraft[field.name];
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
