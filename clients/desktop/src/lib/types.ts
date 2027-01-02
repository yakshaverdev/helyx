// The data that crosses the Tauri bridge. The Rust side (`src-tauri`) folds
// the wire of `clients/rust/core` into a snapshot; `bridge.ts` maps it to
// these shapes. Field names stay in the snake_case of the wire.

export type InboxState = "working" | "waiting" | "active" | "settled" | "archived";
export type RecordStatus = "idle" | "running" | "waiting" | "stopped";
export type Delivery = "prompt" | "steer" | "follow_up" | "aside" | "handoff";

export type ServerStatus =
  | { kind: "starting" }
  | { kind: "connected"; remote: string | null; pin?: string | null; extensions?: string[] }
  | { kind: "reconnecting" }
  | { kind: "error"; reason: string; log_path: string | null };

/** What `providers.list` says of one model, when the bridge gives it. */
export interface ModelInfo {
  name?: string;
  context_window?: number;
  /** The effort levels of the model, lowest first. None: the model has no effort. */
  efforts?: string[];
  /** The server-recommended default effort level for this model, when set. */
  default_effort?: string;
  /** The model is of an earlier generation. Absent: the server did not say, and the client decides. */
  legacy?: boolean;
}

export interface ProviderLimit {
  text: string;
  reached: boolean;
}

export interface Provider {
  id: string;
  name?: string;
  /** A harness runs its own program; else the provider is an API. */
  harness: boolean;
  available: boolean;
  models: string[];
  model_info?: Record<string, ModelInfo>;
  /** The billing kind, such as `Managed by provider`, `Subscription`, or `Pay per token`. */
  billing?: string;
  limit?: ProviderLimit;
  /** The command that installs or signs in to the provider, when unavailable. */
  setup_command?: string;
  /** Optional reason why the provider is unavailable or has no models. */
  reason?: string;
}

/** The marks of a thread, with the inbox state that the server derives. */
export interface Inbox {
  pinned: boolean;
  snoozed_until: number | null;
  settled_at: number | null;
  archived_at: number | null;
  state: InboxState;
  unread: boolean;
}

/** A named group of threads. */
export interface Project {
  id: string;
  name: string;
}

/** One record of a session: a thread of the sidebar. */
export interface Thread {
  session: string;
  title: string;
  /** The id of its project, or null. */
  project: string | null;
  /** The working directory of the session, or null. */
  cwd: string | null;
  /** `child`: a subagent. It shows inside its parent thread, never in the list. */
  parent: { session: string; kind: "thread" | "child" | "fork" } | null;
  model: string;
  status: RecordStatus;
  /** Unix seconds. */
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

/** A UI block: `text` is always its fallback. */
export type UiBlock =
  | { kind: "approval"; text: string; tool: string; provider: string | null; arguments: string }
  | { kind: "form"; text: string; questions: FormQuestion[] }
  | { kind: "secret"; text: string; label: string; hint?: string; delivery: "file" | "inline" | "env" }
  | { kind: "diff"; text: string; path: string; added?: number; removed?: number; hunks: Hunk[]; cut?: boolean }
  | { kind: "plan"; text: string; steps: { text: string; done: boolean }[] }
  | { kind: "todo"; text: string; items: { text: string; status: "pending" | "in_progress" | "done" }[] }
  | { kind: "diagram"; text: string; source: string }
  | { kind: "media"; text: string; url?: string; path?: string; mime: string; alt?: string; caption?: string; width?: number; height?: number }
  // A cut `html` block holds only `text` and `cut`.
  | { kind: "html"; text: string; title?: string; html?: string; height?: number; cut?: boolean }
  | { kind: "code_trace"; text: string; duration_ms?: number; total?: number; failed?: number; calls?: CodeTraceCall[]; cut?: boolean }
  | { kind: "ui"; text: string; version?: number; block?: Record<string, unknown>; cut?: boolean };
// A kind that the client does not know still arrives; views draw its `text`.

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

/** The followed session: its transcript, its turn, and its open asks. */
export interface SessionView {
  session: string;
  messages: Message[];
  turn: Turn | null;
  asks: Ask[];
  /** Ephemeral live progress updates for currently running tool calls, keyed by `call_id`. */
  tool_progress?: Record<string, ToolProgress>;
  queue: Queue;
  model: string;
  /** The effort level of the session, when its model has levels. */
  effort: string | null;
  /** The modes that the session declares, by key (`permission`, `interaction`). */
  modes: Record<string, string>;
  usage: Usage | null;
  /** How long each finished turn ran, by the id of its first message, when known. */
  durations: Record<string, number>;
}

/** A server that the app can connect to: the local one, or a paired one by name. */
export type ServerTarget = { kind: "local" } | { kind: "paired"; name: string };

/** A remote server that this computer is paired with. */
export interface PairedServer {
  name: string;
  /** `host:port`. */
  address: string;
  /** Base64url SHA-256 of the server's DER SubjectPublicKeyInfo. */
  pin?: string;
}

/** The server that the app connects to now. */
export type ActiveServer = { kind: "local" } | ({ kind: "paired" } & PairedServer);

export interface DesktopState {
  server: ServerStatus;
  /** Strictly monotonic tunnel epoch from the Rust transport, when available. */
  server_epoch?: number;
  active_server: ActiveServer;
  paired_servers: PairedServer[];
  /** Local product data directory when running against a local server. */
  data_dir?: string;
  providers: Provider[];
  projects: Project[];
  threads: Thread[];
  followed: SessionView | null;
  /** Error reported when subscribing to `followed` fails (e.g. `session_not_found`). */
  follow_error?: { session: string; message: string } | null;
  /** Local folder path of each project, by project id. */
  folders: Record<string, string>;
  /** Initial local folder/project when launched from a directory. */
  initial_project: string | null;
  /** True when the native host restarted via "Reload Without Product". */
  safe_boot?: boolean;
}

/** A phone or desktop client app that is paired with the server, from `pair.list`. */
export interface PairedPeer {
  kind: "client";
  name: string;
  /** POSIX seconds. */
  created_at: number;
  /** The peer has a connection to the server now. */
  connected: boolean;
}

/** A link of `pair.create`, which pairs one device within `expires_ms`. */
export interface PairLink {
  /** `helyx-pair:1:...`. */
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

/**
 * The start of a session. The shell gives the prompt, the model, the effort,
 * and the modes. A product adds the rest through its Context strip. With no
 * `cwd`, the session starts without a working directory.
 */
export interface StartRequest {
  prompt: string;
  model: string;
  effort?: string | null;
  modes?: Record<string, string>;
  project?: string | null;
  cwd?: string | null;
  /** Additional start parameters contributed by a product extension. */
  extra?: Record<string, unknown>;
}

/** A native menu item id, sent on `helyx:menu`. */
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
