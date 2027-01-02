// Shared TypeScript schema for `Helyx.UI` v1 declarative screens.
// Kept in strict sync with `plugins/bundled/priv/ui/catalog.json` by CI.

import type { ScreenParams } from "../screenNav";

export const UI_CATALOG_VERSION = 1 as const;

export const UI_WORKSPACES = ["canvas", "threads"] as const;
export type UiWorkspace = (typeof UI_WORKSPACES)[number];

export const UI_NODE_TYPES = [
  "screen",
  "section",
  "list",
  "table",
  "form",
  "stat",
  "chart",
  "badge",
  "progress",
  "key_value",
  "markdown",
  "callout",
  "empty",
  "widget",
] as const;
export type UiNodeType = (typeof UI_NODE_TYPES)[number];

export const UI_DISPLAY_BLOCK_TYPES = [
  "section",
  "table",
  "stat",
  "chart",
  "badge",
  "progress",
  "key_value",
  "markdown",
  "callout",
  "empty",
] as const;
export type UiDisplayBlockType = (typeof UI_DISPLAY_BLOCK_TYPES)[number];

export const UI_CHART_KINDS = ["bar", "line"] as const;
export type UiChartKind = (typeof UI_CHART_KINDS)[number];

export const UI_FIELD_TYPES = [
  "text",
  "textarea",
  "number",
  "select",
  "toggle",
  "segmented",
  "date",
] as const;
export type UiFieldType = (typeof UI_FIELD_TYPES)[number];

export const UI_ACTION_TYPES = [
  "action",
  "navigate",
  "sheet",
  "open_chat",
  "copy",
  "open_url",
] as const;
export type UiActionType = (typeof UI_ACTION_TYPES)[number];

export const UI_TONES = ["neutral", "info", "success", "warning", "danger"] as const;
export type UiTone = (typeof UI_TONES)[number];

export const UI_ICONS = [
  "file",
  "folder",
  "list",
  "table",
  "chart",
  "search",
  "filter",
  "sort",
  "plus",
  "minus",
  "close",
  "check",
  "pin",
  "star",
  "bell",
  "clock",
  "eye",
  "shield",
  "key",
  "gear",
  "sliders",
  "chat",
  "copy",
  "link",
  "archive",
  "code",
  "run",
  "server",
  "monitor",
  "phone",
] as const;
export type UiIconName = (typeof UI_ICONS)[number];

export const UI_SCREEN_RENDERERS = ["declarative", "web"] as const;
export type UiScreenRenderer = (typeof UI_SCREEN_RENDERERS)[number];

export const UI_SCREEN_CHROME = ["default", "minimal", "none"] as const;
export type UiScreenChrome = (typeof UI_SCREEN_CHROME)[number];

export interface UiScreenMeta {
  id: string;
  title: string;
  icon?: UiIconName;
  badge?: string | number;
  hidden: boolean;
  topics: string[];
  default?: boolean;
  renderer?: UiScreenRenderer;
  rev?: string | null;
  ops?: string[];
  chrome?: UiScreenChrome;
}

export interface UiScreenError {
  module: string;
  error: string;
}

export interface UiScreensReply {
  version: number;
  title: string;
  workspace: UiWorkspace;
  chat: boolean;
  screens: UiScreenMeta[];
  errors: UiScreenError[];
}

export interface UiConfirm {
  title: string;
  body?: string;
  confirm_label?: string;
  tone?: UiTone;
}

export interface UiActionCall {
  type: "action";
  action: string;
  label: string;
  screen?: string;
  params?: Record<string, unknown>;
  tone?: UiTone;
  icon?: UiIconName;
  confirm?: UiConfirm;
  disabled?: boolean;
}

export interface UiNavigateAction {
  type: "navigate";
  screen: string;
  label: string;
  params?: ScreenParams;
  icon?: UiIconName;
  tone?: UiTone;
}

export interface UiSheetAction {
  type: "sheet";
  id: string;
  label: string;
  title?: string;
  icon?: UiIconName;
  tone?: UiTone;
  content: UiNode;
}

export interface UiOpenChatAction {
  type: "open_chat";
  label: string;
  prompt?: string;
  new_thread?: boolean;
  icon?: UiIconName;
}

export interface UiCopyAction {
  type: "copy";
  label: string;
  text: string;
  toast?: string;
  icon?: UiIconName;
}

export interface UiOpenUrlAction {
  type: "open_url";
  label: string;
  url: string;
  icon?: UiIconName;
}

export type UiAction =
  | UiActionCall
  | UiNavigateAction
  | UiSheetAction
  | UiOpenChatAction
  | UiCopyAction
  | UiOpenUrlAction;

export interface UiFieldOption {
  value: string;
  label: string;
}

export type UiFieldValue = string | number | boolean | null;

export interface UiField {
  name: string;
  type: UiFieldType;
  label: string;
  placeholder?: string;
  required?: boolean;
  value?: UiFieldValue;
  options?: UiFieldOption[];
  min?: number;
  max?: number;
  step?: number;
  help?: string;
}

export interface UiListItem {
  id: string;
  title: string;
  subtitle?: string;
  meta?: string;
  icon?: UiIconName;
  badge?: string | number;
  params?: ScreenParams;
  actions?: UiAction[];
}

export interface UiKvItem {
  label: string;
  value: string;
  mono?: boolean;
}

export interface UiScreenNode {
  type: "screen";
  id?: string;
  title: string;
  subtitle?: string;
  actions?: UiAction[];
  children: UiNode[];
}

export interface UiSectionNode {
  type: "section";
  id?: string;
  title: string;
  subtitle?: string;
  actions?: UiAction[];
  children: UiNode[];
}

export interface UiListNode {
  type: "list";
  id?: string;
  items: UiListItem[];
  searchable?: boolean;
  search_query?: string;
  search_param?: string;
  detail_screen?: string;
  next?: string;
  empty_title?: string;
  empty_body?: string;
  actions?: UiAction[];
}

export type UiTableCellValue = string | number | boolean | null;

export interface UiTableColumn {
  key: string;
  label: string;
  align?: "left" | "right";
  mono?: boolean;
  sortable?: boolean;
}

export interface UiTableRow {
  id: string;
  cells: Record<string, UiTableCellValue>;
  tone?: UiTone;
  params?: ScreenParams;
  actions?: UiAction[];
}

export interface UiTableNode {
  type: "table";
  id?: string;
  title?: string;
  columns: UiTableColumn[];
  rows: UiTableRow[];
  detail_screen?: string;
  empty_title?: string;
  empty_body?: string;
  actions?: UiAction[];
}

export interface UiChartPoint {
  label: string;
  value: number;
  tone?: UiTone;
}

export interface UiChartNode {
  type: "chart";
  id?: string;
  title?: string;
  subtitle?: string;
  kind: UiChartKind;
  points: UiChartPoint[];
  unit?: string;
  height?: number;
}

export interface UiBadgeNode {
  type: "badge";
  id?: string;
  label: string;
  tone?: UiTone;
  icon?: UiIconName;
}

export interface UiProgressNode {
  type: "progress";
  id?: string;
  label?: string;
  value: number;
  max?: number;
  detail?: string;
  tone?: UiTone;
}

export interface UiFormNode {
  type: "form";
  id: string;
  screen?: string;
  action: string;
  title?: string;
  submit_label?: string;
  cancel_label?: string;
  params?: Record<string, unknown>;
  fields: UiField[];
  values?: Record<string, UiFieldValue>;
  tone?: UiTone;
}

export interface UiStatNode {
  type: "stat";
  id?: string;
  label: string;
  value: string;
  delta?: string;
  tone?: UiTone;
  icon?: UiIconName;
}

export interface UiKeyValueNode {
  type: "key_value";
  id?: string;
  title?: string;
  items: UiKvItem[];
}

export interface UiMarkdownNode {
  type: "markdown";
  id?: string;
  text: string;
}

export interface UiCalloutNode {
  type: "callout";
  id?: string;
  title: string;
  body: string;
  tone?: UiTone;
  actions?: UiAction[];
}

export interface UiEmptyNode {
  type: "empty";
  id?: string;
  title: string;
  body?: string;
  icon?: UiIconName;
  actions?: UiAction[];
}

export interface UiWidgetNode {
  type: "widget";
  id?: string;
  name: string;
  props?: Record<string, unknown>;
  fallback?: UiNode;
}

/** Forward-compatible placeholder for unknown node types sent by newer servers. */
export interface UiUnknownNode {
  type: string;
  [key: string]: unknown;
}

export type UiDisplayNode =
  | UiSectionNode
  | UiTableNode
  | UiStatNode
  | UiChartNode
  | UiBadgeNode
  | UiProgressNode
  | UiKeyValueNode
  | UiMarkdownNode
  | UiCalloutNode
  | UiEmptyNode;

export type UiNode =
  | UiScreenNode
  | UiListNode
  | UiFormNode
  | UiWidgetNode
  | UiDisplayNode
  | UiUnknownNode;

export interface UiRenderReply {
  version: number;
  screen: string;
  topics: string[];
  tree: UiScreenNode;
}

export type UiActionOutcome =
  | {
      version: number;
      status: "ok";
      toast?: string;
      navigate?: { screen: string; params?: ScreenParams };
      close_sheet?: boolean;
      refresh?: boolean;
      data?: Record<string, unknown>;
    }
  | {
      version: number;
      status: "invalid";
      message?: string;
      errors: Record<string, string>;
    }
  | {
      version: number;
      status: "conflict";
      message: string;
      errors?: Record<string, string>;
    };
