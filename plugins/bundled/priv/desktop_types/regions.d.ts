// Public Desktop shell ABI for `@helyx/desktop-shell/shell/regions`.
// Verified against `clients/desktop/src/shell/regions.ts` in CI.

import type { ComponentType, ReactNode } from "react";
import type { IconName } from "./icons";

export type InboxState = "working" | "waiting" | "active" | "settled" | "archived";
export type RecordStatus = "idle" | "running" | "waiting" | "stopped";
export type Delivery = "prompt" | "steer" | "follow_up" | "aside" | "handoff";

export type ServerStatus =
  | { kind: "starting" }
  | { kind: "connected"; remote: string | null; pin?: string | null; extensions?: string[] }
  | { kind: "reconnecting" }
  | { kind: "error"; reason: string; log_path: string | null };

export interface ModelInfo {
  name?: string;
  context_window?: number;
  efforts?: string[];
  default_effort?: string;
  legacy?: boolean;
}

export interface ProviderLimit {
  text: string;
  reached: boolean;
}

export interface Provider {
  id: string;
  name?: string;
  harness: boolean;
  available: boolean;
  models: string[];
  model_info?: Record<string, ModelInfo>;
  billing?: string;
  limit?: ProviderLimit;
  setup_command?: string;
  reason?: string;
}

export interface Inbox {
  pinned: boolean;
  snoozed_until: number | null;
  settled_at: number | null;
  archived_at: number | null;
  state: InboxState;
  unread: boolean;
}

export interface Project {
  id: string;
  name: string;
}

export interface Thread {
  session: string;
  title: string;
  project: string | null;
  cwd: string | null;
  parent: { session: string; kind: "thread" | "child" | "fork" } | null;
  model: string;
  status: RecordStatus;
  active_at: number;
  inbox: Inbox;
}

export type ContentBlock =
  | { type: "text"; text: string }
  | { type: "thinking"; thinking: string }
  | { type: "tool_call"; id: string; name: string; arguments: Record<string, unknown> }
  | { type: "data"; content_type: string; data: unknown; id?: string; revision?: string }
  | { type: "image"; content_type: string; data: string; size?: number; id?: string; revision?: string; alt?: string }
  | { type: "file_ref"; id: string; content_type: string; size?: number; revision?: string; name?: string };

export interface FormChoice {
  label: string;
  description: string;
}

export interface FormQuestion {
  question: string;
  header: string;
  options: FormChoice[];
  multi_select: boolean;
}

export interface DiffLine {
  kind: "context" | "added" | "removed";
  text: string;
  old: number | null;
  new: number | null;
}

export interface Hunk {
  header: string;
  old_start: number;
  new_start: number;
  lines: DiffLine[];
}

export interface CodeTraceCall {
  name: string;
  count: number;
  ok: number;
  error: number;
  ms: number;
}

export type UiBlock =
  | { kind: "approval"; text: string; tool: string; provider: string | null; arguments: string }
  | { kind: "form"; text: string; questions: FormQuestion[] }
  | { kind: "secret"; text: string; label: string; hint?: string; delivery: "file" | "inline" | "env" }
  | { kind: "diff"; text: string; path: string; added?: number; removed?: number; hunks: Hunk[]; cut?: boolean }
  | { kind: "plan"; text: string; steps: { text: string; done: boolean }[] }
  | { kind: "todo"; text: string; items: { text: string; status: "pending" | "in_progress" | "done" }[] }
  | { kind: "diagram"; text: string; source: string }
  | { kind: "media"; text: string; url?: string; path?: string; mime: string; alt?: string; caption?: string; width?: number; height?: number }
  | { kind: "html"; text: string; title?: string; html?: string; height?: number; cut?: boolean }
  | { kind: "code_trace"; text: string; duration_ms?: number; total?: number; failed?: number; calls?: CodeTraceCall[]; cut?: boolean }
  | { kind: "ui"; text: string; version?: number; block?: Record<string, unknown>; cut?: boolean };

export interface Message {
  id: string;
  role: "user" | "assistant" | "tool_result";
  content: ContentBlock[];
  tool_call_id?: string;
  tool_name?: string;
  is_error?: boolean;
  ui_blocks?: UiBlock[];
}

export interface Ask {
  ask_id: string;
  call_id: string;
  tool: string;
  request: UiBlock;
}

export interface ToolProgress {
  call_id: string;
  tool: string;
  parent_call_id?: string;
  text?: string;
  ui_blocks?: UiBlock[];
}

export interface Turn {
  id: string;
  partial: Message | null;
  elapsed_ms: number;
}

export interface Queue {
  steers: number;
  follow_ups: number;
}

export interface Usage {
  context_tokens: number;
  context_window: number;
}

export interface SessionView {
  session: string;
  messages: Message[];
  turn: Turn | null;
  asks: Ask[];
  tool_progress?: Record<string, ToolProgress>;
  queue: Queue;
  model: string;
  effort: string | null;
  modes: Record<string, string>;
  usage: Usage | null;
  durations: Record<string, number>;
}

export type ServerTarget = { kind: "local" } | { kind: "paired"; name: string };

export interface PairedServer {
  name: string;
  address: string;
  pin?: string;
}

export type ActiveServer = { kind: "local" } | ({ kind: "paired" } & PairedServer);

export interface DesktopState {
  server: ServerStatus;
  server_epoch?: number;
  active_server: ActiveServer;
  paired_servers: PairedServer[];
  data_dir?: string;
  providers: Provider[];
  projects: Project[];
  threads: Thread[];
  followed: SessionView | null;
  follow_error?: { session: string; message: string } | null;
  folders: Record<string, string>;
  initial_project: string | null;
}

export interface PairedPeer {
  kind: "client";
  name: string;
  created_at: number;
  connected: boolean;
}

export interface PairLink {
  link: string;
  expires_ms: number;
}

export interface SearchHit {
  id: string;
  cwd: string | null;
  model: string;
  mtime: number;
  snippet: string;
}

export type OrganizeAction =
  | { action: "pin" }
  | { action: "unpin" }
  | { action: "snooze"; until: number }
  | { action: "unsnooze" }
  | { action: "settle" }
  | { action: "reopen" }
  | { action: "archive" }
  | { action: "mark_read" };

export type SendResult =
  | { kind: "queued" }
  | { kind: "aside"; answer: string }
  | { kind: "handoff"; prompt: string; source_session: string };

export interface StartRequest {
  prompt: string;
  model: string;
  effort?: string | null;
  modes?: Record<string, string>;
  project?: string | null;
  cwd?: string | null;
  extra?: Record<string, unknown>;
}

export type MenuId =
  | "new_thread"
  | "open_project"
  | "attach"
  | "settings"
  | "providers"
  | "pairing"
  | "restore"
  | "toggle_sidebar"
  | "group_inbox"
  | "group_projects"
  | "command_palette"
  | "stash"
  | "interrupt"
  | "side_chat"
  | "handoff"
  | "toggle_plan"
  | "pin"
  | "settle"
  | "archive"
  | "mark_read"
  | "undo"
  | "appearance_system"
  | "appearance_dark"
  | "appearance_light"
  | "shortcuts";

export interface Cite {
  ref: string;
  text: string;
}

export interface ToolCall {
  id: string;
  name: string;
  arguments: Record<string, unknown>;
  state: "running" | "waiting" | "ok" | "error";
  output: string;
  ui_blocks: UiBlock[];
}

export type TranscriptRow =
  | { kind: "user"; id: string; text: string }
  | { kind: "text"; id: string; text: string }
  | { kind: "thinking"; id: string; text: string }
  | { kind: "tools"; id: string; calls: ToolCall[] }
  | { kind: "blocks"; id: string; blocks: UiBlock[] };

export interface TurnView {
  index: number;
  key: string;
  rows: TranscriptRow[];
  open: boolean;
  tools: number;
}

export type PluginFieldType =
  | "secret"
  | "account"
  | "folder"
  | "model"
  | "schedule"
  | "toggle"
  | "select"
  | "text";

export interface PluginFieldOption {
  value: string;
  label: string;
  detail?: string;
}

export interface PluginConfigField {
  key: string;
  type: PluginFieldType;
  label: string;
  help?: string;
  helpUrl?: string;
  required?: boolean;
  advanced?: boolean;
  placeholder?: string;
  default?: string | boolean;
  options?: PluginFieldOption[];
}

export interface PluginStatus {
  ok: boolean;
  proof: string;
}

export interface PluginDescriptor {
  id: string;
  name: string;
  description: string;
  source?: string;
  enabled: boolean;
  access?: string[];
  dependents?: string[];
  configSchema?: PluginConfigField[];
  values?: Record<string, string | boolean>;
  configuredSecrets?: string[];
  status?: PluginStatus | null;
}

export type Unlisten = () => void;

export interface Bridge {
  readonly preview: boolean;
  getSnapshot(): Promise<DesktopState>;
  onState(handler: (state: DesktopState) => void): Promise<Unlisten>;
  onMenu(handler: (id: MenuId) => void): Promise<Unlisten>;
  followSession(session: string): Promise<void>;
  startSession(request: StartRequest): Promise<{ session: string }>;
  resumeSession(session: string): Promise<void>;
  sendMessage(session: string, text: string, delivery: Delivery): Promise<SendResult>;
  answerAsk(session: string, askId: string, answer: unknown | null): Promise<void>;
  abortTurn(session: string): Promise<void>;
  setModel(session: string, model: string, effort?: string | null): Promise<void>;
  setMode(session: string, modes: Record<string, string>): Promise<void>;
  organizeSession(session: string, action: OrganizeAction): Promise<void>;
  searchSessions(query: string): Promise<SearchHit[]>;
  pairCreate(name: string): Promise<PairLink>;
  pairList(): Promise<PairedPeer[]>;
  pairRevoke(kind: PairedPeer["kind"], name: string): Promise<void>;
  invoke<T = Record<string, unknown>>(
    op: string,
    params?: Record<string, unknown>,
    opts?: { timeoutMs?: number },
  ): Promise<T>;
  invokeOp(op: string, params?: Record<string, unknown>): Promise<number>;
  connectPair(link: string): Promise<PairedServer>;
  selectServer(target: ServerTarget): Promise<void>;
  removePairedServer(name: string): Promise<void>;
  saveLargePaste(text: string): Promise<string>;
  openInFinder(path: string): Promise<void>;
  openExternalUrl?(url: string): Promise<void>;
  pickFolder(defaultPath?: string | null): Promise<string | null>;
  addProject(path: string): Promise<Project>;
  pickFiles(): Promise<string[]>;
}

export declare const REGIONS: readonly ["screens", "stageView", "threadFacets", "contextStrip", "inspector", "settings", "commands"];
export type Region = (typeof REGIONS)[number];

export type WorkspaceMode = "canvas" | "threads";

export interface ToastAction {
  label: string;
  onClick: () => void | Promise<void>;
  shortcut?: string;
}

export interface OpenChatOptions {
  prompt?: string;
  newThread?: boolean;
}

export interface ChangesEvent {
  boot: string;
  revs: Record<string, number>;
  changedTopics: readonly string[];
  bootChanged: boolean;
}

export type ScreenParamValue = string | number | boolean | null;
export type ScreenParams = Record<string, ScreenParamValue>;

export interface ScreenRoute {
  screen: string;
  params?: ScreenParams;
}

export interface ScreenContribution {
  id: string;
  title: string;
  icon?: IconName;
  hidden?: boolean;
  badge?: (api: ShellApi) => string | number | null;
  component: ComponentType<{ api: ShellApi }>;
}

export interface ShellApi {
  bridge: Bridge;
  state: DesktopState;
  thread: Thread | null;
  view: SessionView | null;
  turns: TurnView[];
  pref: <T>(key: string) => T;
  setPref: (key: string, value: unknown) => void;
  cite: (cite: Cite) => void;
  cited: ReadonlySet<string>;
  toast: (message: string, action?: ToastAction) => void;
  openScreen: (id: string, params?: ScreenParams) => void;
  goBack: () => void;
  canGoBack: boolean;
  route: ScreenRoute | null;
  subscribeChanges: (topics: readonly string[], listener: (event: ChangesEvent) => void) => () => void;
  openChat: (opts?: OpenChatOptions) => void;
  openInspector: (id: string, arg?: unknown) => void;
  newThread: (values?: Record<string, string>) => void;
  setStripValue: (key: string, value: string) => void;
  openSettings: (page?: string) => void;
  run: (command: string) => void;
}

export interface StageViewContribution {
  id: string;
  title: string;
  icon: IconName;
  count?: (api: ShellApi) => number | null;
  component: ComponentType<{ api: ShellApi }>;
}

export interface ThreadFacet {
  key: string;
  label: string;
  icon?: IconName;
  mono?: boolean;
  value: (thread: Thread, state: DesktopState) => string | null;
  groupDefault?: (project: string | null, api: Pick<ShellApi, "state" | "pref">) => string | null;
  rowOnly?: boolean;
}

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
  elevated?: boolean;
}

interface StripBase {
  key: string;
  label: string;
  icon?: IconName;
  mono?: boolean;
  apply?: (values: Record<string, string>, request: StartRequest, ctx: StripContext) => StartRequest;
}

export interface StripPick extends StripBase {
  kind: "pick";
  options: (ctx: StripContext) => StripOption[];
  initial: (ctx: StripContext) => string | null;
  action?: { label: string; icon: IconName; command: string };
  within?: string;
  off?: (ctx: StripContext) => string | null;
}

export interface StripToggle extends StripBase {
  kind: "toggle";
  initial: (ctx: StripContext) => "on" | "off";
}

export interface StripMode extends StripBase {
  kind: "mode";
  options: ModeOption[];
  initial: (ctx: StripContext) => string;
  cycle?: boolean;
  show?: "menu" | "segmented" | "foot";
}

export type StripContribution = StripPick | StripToggle | StripMode;

export interface ChecklistItem {
  text: string;
  state: "done" | "current" | "open";
}

export type CardBody =
  | { kind: "facts"; facts: { label: string; value: string; mono?: boolean }[] }
  | { kind: "files"; files: { path: string; added: number | null; removed: number | null }[]; more?: number; action?: string }
  | { kind: "steps"; items: ChecklistItem[] }
  | { kind: "lines"; lines: { text: string; state?: string; live?: boolean; mono?: boolean }[] };

export interface InspectorSummary {
  text?: string;
  added?: number;
  removed?: number;
  live?: boolean;
  card?: CardBody;
}

export interface Sheet {
  title: string;
  body?: string;
  state?: string;
  live?: boolean;
}

export type DetailSchema =
  | { kind: "checklist"; items: (api: ShellApi) => ChecklistItem[] }
  | { kind: "log"; text: (api: ShellApi) => string; live?: (api: ShellApi) => boolean; stop?: { label: string; command: string } }
  | { kind: "sheets"; sheets: (api: ShellApi) => Sheet[]; empty: string };

export interface InspectorDetailProps {
  api: ShellApi;
  arg: unknown;
}

export type TurnFoot = (turn: TurnView) => ReactNode;

export interface InspectorContribution {
  id: string;
  label: string;
  icon: IconName;
  useSummary?: (api: ShellApi) => InspectorSummary | null;
  title?: (arg: unknown) => string;
  subtitle?: (arg: unknown) => string | null;
  detail?: DetailSchema | ComponentType<InspectorDetailProps>;
  turnFact?: (turn: TurnView, api: ShellApi) => { text: string; arg?: unknown } | null;
  useTurnFoot?: (api: ShellApi) => TurnFoot;
  opensPaths?: boolean;
  showsBlocks?: UiBlock["kind"][];
}

export type SettingsControl =
  | { kind: "switch"; key: string; default: boolean }
  | { kind: "select"; key: string; default: string; options: StripOption[] | ((api: Pick<ShellApi, "state">) => StripOption[]) }
  | { kind: "segmented"; key: string; default: string; options: StripOption[] }
  | { kind: "swatches"; key: string; default: string; options: StripOption[] }
  | { kind: "text"; key: string; default: string; placeholder?: string }
  | { kind: "key"; keys: string }
  | { kind: "button"; label: string; command: string };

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

export interface CommandContribution {
  id: string;
  title: string;
  shortcut?: string;
  icon?: IconName;
  when?: (api: ShellApi) => boolean;
  run: (api: ShellApi) => void;
  menu?: MenuId[];
  quickLink?: string;
}

export interface GroupSection {
  label: string;
  add?: { label: string; hint: string; command: string };
}

export interface Product {
  id: string;
  name: string;
  workspace?: WorkspaceMode;
  chat?: boolean;
  screens?: ScreenContribution[];
  plugins?: PluginDescriptor[];
  stageView?: StageViewContribution[];
  threadFacets?: ThreadFacet[];
  contextStrip?: StripContribution[];
  inspector?: InspectorContribution[];
  settings?: SettingsPage[];
  commands?: CommandContribution[];
  threadGroups?: GroupSection;
  heading?: string;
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
  threadGroups: GroupSection | null;
  heading: string | null;
}

export interface FacetFact {
  key: string;
  label: string;
  icon?: IconName;
  mono?: boolean;
  value: string;
}

export declare const INSPECTOR_ROWS: 8;
export declare function createRegistry(products: Product[]): Registry;
export declare function isEmpty(registry: Registry, region: Region): boolean;
export declare function safely<T>(run: () => T, fallback: T, onError?: (error: unknown) => void): T;
export declare function threadFacts(registry: Registry, thread: Thread, state: DesktopState): FacetFact[];
export declare function rowFacets(registry: Registry, thread: Thread, api: Pick<ShellApi, "state" | "pref">): FacetFact[];
export declare function initialStripValues(
  registry: Registry,
  ctx: Omit<StripContext, "values">,
  given?: Record<string, string>,
): Record<string, string>;
export declare function applyStrip(registry: Registry, ctx: StripContext, request: StartRequest): StartRequest;
export declare function stripModes(registry: Registry): StripMode[];
export declare function modesAt(
  registry: Registry,
  place: NonNullable<StripMode["show"]>,
  modes: Record<string, string>,
): StripMode[];
export declare function currentOption(mode: StripMode, modes: Record<string, string>): ModeOption | undefined;
export declare function optionsOf(item: StripPick, ctx: StripContext): StripOption[];
export declare function turnFacts(
  registry: Registry,
  turn: TurnView,
  api: ShellApi,
): { id: string; text: string; arg?: unknown }[];
export declare function inspectorBlocks(registry: Registry): ReadonlySet<string>;
export declare function pathOpener(registry: Registry): InspectorContribution | null;
export declare function visibleCommands(shell: CommandGroup, registry: Registry, api: ShellApi): CommandGroup[];
export declare function prefDefaults(groups: { pages: { rows: { control: object }[] }[] }[]): Record<string, unknown>;
export declare function searchSettings<
  R extends { title: string; sentence: string },
  P extends { name: string; rows: R[] },
>(groups: { name: string; pages: P[] }[], query: string): { group: string; page: P; row: R }[];
