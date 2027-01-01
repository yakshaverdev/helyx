// Shared runtime boundary parsers, form draft preservation, local list filter,
// and URL validation helpers for Desktop and Mobile `Helyx.UI` renderers.

import type { ScreenParams } from "../screenNav";
import { isSupportedUiVersion } from "../uiFallback";
import {
  UI_ICONS,
  UI_WORKSPACES,
  type UiActionOutcome,
  type UiFieldValue,
  type UiFormNode,
  type UiIconName,
  type UiListItem,
  type UiRenderReply,
  type UiScreenError,
  type UiScreenMeta,
  type UiScreenNode,
  type UiScreensReply,
  type UiWorkspace,
} from "./types";

const ICON_SET = new Set<string>(UI_ICONS);
const WORKSPACE_SET = new Set<string>(UI_WORKSPACES);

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
    if (
      k === "__proto__" ||
      k === "prototype" ||
      k === "constructor"
    ) {
      continue;
    }
    if (v === null || typeof v === "string" || typeof v === "boolean" || (typeof v === "number" && Number.isFinite(v))) {
      Object.defineProperty(out, k, { value: v, enumerable: true, writable: true, configurable: true });
      count++;
    }
  }
  return count > 0 ? out : undefined;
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
    screens,
    errors,
  };
}

export function parseUiRenderReply(raw: unknown): UiRenderReply | null {
  if (!isRecord(raw) || !isSupportedUiVersion(raw.version)) return null;
  if (typeof raw.screen !== "string" || !raw.screen) return null;
  if (!isRecord(raw.tree) || raw.tree.type !== "screen" || typeof raw.tree.title !== "string" || !Array.isArray(raw.tree.children)) {
    return null;
  }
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

/** Validates external URLs to `https:`, `http:`, or `mailto:` with no control characters. */
export function isSafeExternalUrl(url: string): boolean {
  if (/[\u0000-\u001f\u007f]/.test(url)) return false;
  const trimmed = url.trim();
  if (!trimmed) return false;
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
    if (fromForm !== undefined) {
      out[field.name] = fromForm;
    } else if (field.value !== undefined) {
      out[field.name] = field.value;
    } else if (field.type === "toggle") {
      out[field.name] = false;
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

/** Coerces form draft values into typed wire params before sending `ui.action`. */
export function buildFormSubmitParams(
  form: UiFormNode,
  values: Record<string, UiFieldValue>,
): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const field of form.fields) {
    const raw = values[field.name];
    if (field.type === "number") {
      if (raw === "" || raw === null || raw === undefined) {
        out[field.name] = null;
      } else {
        const num = typeof raw === "number" ? raw : Number(raw);
        out[field.name] = Number.isFinite(num) ? num : raw;
      }
    } else if (field.type === "toggle") {
      out[field.name] = Boolean(raw);
    } else {
      out[field.name] = raw ?? "";
    }
  }
  return out;
}

let reqSeq = 0;

/** Generates a compact unique `request_id` for idempotent `ui.action` dispatch. */
export function makeRequestId(): string {
  reqSeq += 1;
  const rand = Math.random().toString(36).slice(2, 10);
  return `ui_${Date.now().toString(36)}_${reqSeq}_${rand}`;
}
