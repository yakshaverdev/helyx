// The data that crosses the Tauri bridge. The Rust side (`src-tauri`) folds
// the wire of `clients/rust/core` into these shapes; field names stay in the
// snake_case of the wire so a frame needs no renaming on either side.

export type PermissionMode = "supervised" | "auto_accept_edits" | "auto" | "full_access";
export type InteractionMode = "default" | "plan";
export type InboxState = "working" | "waiting" | "active" | "settled" | "archived";
export type RecordStatus = "idle" | "running" | "waiting" | "stopped";
export type DiffScope = "uncommitted" | "branch" | "last_turn";
export type Delivery = "prompt" | "steer" | "follow_up" | "aside" | "handoff";

export type ServerStatus =
  | { kind: "starting" }
  | { kind: "connected"; remote: string | null }
  | { kind: "reconnecting" }
  | { kind: "error"; reason: string; log_path: string | null };

export interface Provider {
  id: string;
  /** A harness runs its own program; else the provider is an API. */
  harness: boolean;
  available: boolean;
  models: string[];
  /** The command that installs or signs in to the provider, when unavailable. */
  setup_command?: string;
}

export interface Inbox {
  pinned: boolean;
  snoozed_until: number | null;
  settled_at: number | null;
  archived_at: number | null;
  state: InboxState;
  unread: boolean;
}

/** One Hub record of a session: a thread of the sidebar. */
export interface Thread {
  session: string;
  title: string;
  project: string | null;
  cwd: string;
  branch: string | null;
  worktree: boolean;
  model: string;
  status: RecordStatus;
  /** Unix seconds. */
  active_at: number;
  dirty: number;
  inbox: Inbox;
}

export type ContentBlock =
  | { type: "text"; text: string }
  | { type: "thinking"; thinking: string }
  | { type: "tool_call"; id: string; name: string; arguments: Record<string, unknown> };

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

/** A UI block (`docs/features/ui-blocks.md`): `text` is always its fallback. */
export type UiBlock =
  | { kind: "approval"; text: string; tool: string; provider: string | null; arguments: string }
  | { kind: "form"; text: string; questions: FormQuestion[] }
  | { kind: "secret"; text: string; label: string; hint?: string; delivery: "file" | "inline" | "env" }
  | { kind: "diff"; text: string; path: string; added: number; removed: number; hunks: Hunk[] }
  | { kind: "plan"; text: string; steps: { text: string; done: boolean }[] }
  | { kind: "todo"; text: string; items: { text: string; status: "pending" | "in_progress" | "done" }[] }
  | { kind: "diagram"; text: string; source: string }
  | { kind: "media"; text: string; url: string; mime: string; caption?: string };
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
  queue: Queue;
  model: string;
  permission_mode: PermissionMode;
  interaction_mode: InteractionMode;
  usage: Usage | null;
}

export interface DesktopState {
  server: ServerStatus;
  providers: Provider[];
  threads: Thread[];
  /** The folder of `helyx code [dir]`, pre-selected on the Welcome stage. */
  initial_cwd: string | null;
  recent_projects: string[];
  /** Whether each recent project is a git repository, by path. */
  git_projects: Record<string, boolean>;
  followed: SessionView | null;
  /** The pairing of a mobile device, when the server offers one. */
  pairing: Pairing | null;
}

export interface Pairing {
  /** `helyx://pair?...`, also drawn as a QR code. */
  link: string;
  pin: string;
  devices: { name: string; paired_at: number }[];
}

export interface GitFile {
  path: string;
  status: "added" | "modified" | "deleted" | "untracked";
  added: number | null;
  removed: number | null;
}

export interface GitDiff {
  diff: string;
  truncated: boolean;
  files: GitFile[];
}

export interface Checkpoint {
  turn_id: string;
  ref_name: string;
  sha: string;
  /** POSIX milliseconds. */
  created_at: number;
  /** The prompt of the turn, when the bridge knows it. */
  label?: string;
}

export interface SearchHit {
  id: string;
  cwd: string;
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
  cwd: string;
  prompt: string;
  model: string;
  permissionMode: PermissionMode;
  interactionMode: InteractionMode;
  worktree: { branch: string; base: string | null } | null;
}

/** A native menu item id, sent on `helyx:menu`. */
export type MenuId =
  | "new_thread"
  | "new_worktree_thread"
  | "open_project"
  | "settings"
  | "providers"
  | "pairing"
  | "toggle_sidebar"
  | "group_inbox"
  | "group_projects"
  | "diff_drawer"
  | "files_drawer"
  | "checkpoints_drawer"
  | "terminal"
  | "command_palette"
  | "stash"
  | "voice"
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
