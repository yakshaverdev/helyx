// The typed bridge to `src-tauri`. Translates between the Rust `AppSnapshot` /
// `SendId` / `ReplyEntry` wire-faithful bridge and the frontend `DesktopState`
// & Promise-based `Bridge` interface.
//
// Outside Tauri (`window.__TAURI_INTERNALS__` absent) the bridge runs in
// Browser Preview Mode over the in-memory server of `mock.ts`.

import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { open } from "@tauri-apps/plugin-dialog";
import { createMockBridge } from "./mock";
import type {
  Ask,
  Checkpoint,
  ContentBlock,
  Delivery,
  DesktopState,
  GitDiff,
  GitFile,
  InboxState,
  InteractionMode,
  MenuId,
  Message,
  OrganizeAction,
  PermissionMode,
  RecordStatus,
  SearchHit,
  SendResult,
  ServerStatus,
  SessionView,
  StartRequest,
  Thread,
  UiBlock,
} from "./types";

export type Unlisten = () => void;

export interface Bridge {
  /** True in Browser Preview Mode. */
  readonly preview: boolean;
  getSnapshot(): Promise<DesktopState>;
  onState(handler: (state: DesktopState) => void): Promise<Unlisten>;
  onMenu(handler: (id: MenuId) => void): Promise<Unlisten>;
  followSession(session: string): Promise<void>;
  startSession(request: StartRequest): Promise<{ session: string }>;
  resumeSession(session: string): Promise<void>;
  sendMessage(session: string, text: string, delivery: Delivery): Promise<SendResult>;
  /** `answer` null denies an approval or cancels a form or a secret. */
  answerAsk(session: string, askId: string, answer: unknown | null): Promise<void>;
  abortTurn(session: string): Promise<void>;
  setModel(session: string, model: string): Promise<void>;
  setMode(session: string, mode: { permissionMode?: PermissionMode; interactionMode?: InteractionMode }): Promise<void>;
  organizeSession(session: string, action: OrganizeAction): Promise<void>;
  searchSessions(query: string): Promise<SearchHit[]>;
  /** `uncommitted` or `branch`; the drawer reads `last_turn` from checkpoints. */
  gitDiff(cwd: string, scope: "uncommitted" | "branch"): Promise<GitDiff>;
  gitCommit(cwd: string, message: string): Promise<string>;
  gitPush(cwd: string): Promise<string>;
  checkpointsList(session: string): Promise<Checkpoint[]>;
  checkpointsDiff(session: string, turnId: string): Promise<{ diff: string; truncated: boolean }>;
  checkpointsRestore(session: string, turnId: string): Promise<void>;
  /** Writes a large paste to a file and gives back its path. */
  saveLargePaste(text: string): Promise<string>;
  openInFinder(path: string): Promise<void>;
  pickFolder(defaultPath?: string | null): Promise<string | null>;
  /** The native file picker, for attaching files to the composer. */
  pickFiles(): Promise<string[]>;
}

// ---------------------------------------------------------------------------
// Raw shapes emitted by `clients/desktop/src-tauri/src/state.rs`
// ---------------------------------------------------------------------------

export interface RawAppSnapshot {
  revision: number;
  dataDir: string;
  initialCwd: string | null;
  connection: string;
  hasRecords: boolean;
  followed: string | null;
  providers: { id: string; harness: boolean; available: boolean; models: string[] }[];
  records: {
    session: string;
    project: string | null;
    title: string;
    cwd: string;
    model: string;
    prompt: string;
    activeAt: number;
    status: RecordStatus;
    inbox: {
      pinned: boolean;
      snoozedUntil: number | null;
      settledAt: number | null;
      archivedAt: number | null;
      unread: boolean;
      state: InboxState;
    };
  }[];
  live: { id: string; cwd: string; model: string; running: boolean }[];
  saved: { id: string; cwd: string; model: string; mtime: number; prompt: string }[];
  worktrees: { path: string; branch: string | null; dirty: number }[];
  outcomes: { send: number; state: "pending" | "ok" | "failed"; reason: string | null }[];
  replies: RawReplyEntry[];
  session: {
    id: string;
    model: string;
    running: boolean;
    asks: { askId: string; callId: string; tool: string; request: UiBlock }[];
    messages: RawMessage[];
    partial: RawMessage | null;
    queue: { steers: number; followUps: number };
    usage: { contextTokens: number | null; contextWindow: number | null };
  } | null;
}

interface RawMessage {
  id: string;
  role: "user" | "assistant" | "tool_result";
  content: (
    | { type: "text"; text: string }
    | { type: "thinking"; text: string }
    | { type: "tool_call"; id: string; name: string; arguments: Record<string, unknown> }
  )[];
  toolCallId?: string | null;
  toolName?: string | null;
  isError?: boolean;
  uiBlocks?: UiBlock[];
}

export type RawReplyEntry =
  | { seq: number; kind: "git_diff"; diff: string; truncated: boolean; files: GitFile[] }
  | { seq: number; kind: "git_commit"; sha: string }
  | { seq: number; kind: "git_push"; output: string }
  | { seq: number; kind: "aside"; text: string }
  | { seq: number; kind: "handoff"; prompt: string; sourceSession: string }
  | { seq: number; kind: "sessions_search"; hits: SearchHit[] }
  | { seq: number; kind: "transcript"; text: string }
  | {
      seq: number;
      kind: "checkpoints_list";
      checkpoints: { turnId: string; refName: string; sha: string; createdAt: number }[];
    }
  | { seq: number; kind: "checkpoints_diff"; diff: string; truncated: boolean }
  | { seq: number; kind: "checkpoints_restore"; turnId: string };

const MENU_MAP: Record<string, MenuId> = {
  "app.settings": "settings",
  "app.providers": "providers",
  "app.pair": "pairing",
  "file.new_thread": "new_thread",
  "file.new_worktree_thread": "new_worktree_thread",
  "file.open_project": "open_project",
  "edit.stash_draft": "stash",
  "edit.dictation": "voice",
  "edit.search_threads": "command_palette",
  "view.toggle_sidebar": "toggle_sidebar",
  "view.group_inbox": "group_inbox",
  "view.group_project": "group_projects",
  "view.diff_drawer": "diff_drawer",
  "view.files_drawer": "files_drawer",
  "view.checkpoints_drawer": "checkpoints_drawer",
  "view.terminal": "terminal",
  "view.appearance_system": "appearance_system",
  "view.appearance_dark": "appearance_dark",
  "view.appearance_light": "appearance_light",
  "thread.interrupt": "interrupt",
  "thread.aside": "side_chat",
  "thread.handoff": "handoff",
  "thread.mode_plan": "toggle_plan",
  "thread.mode_build": "toggle_plan",
  "thread.pin": "pin",
  "thread.settle": "settle",
  "thread.archive": "archive",
  "thread.mark_read": "mark_read",
  "git.checkpoints": "checkpoints_drawer",
  "help.shortcuts": "shortcuts",
};

export function mapMenuId(raw: string): MenuId | null {
  return MENU_MAP[raw] ?? null;
}

function mapConnection(line: string, dataDir: string): ServerStatus {
  const lower = line.toLowerCase();
  if (lower === "connected" || lower.startsWith("connected ")) {
    return { kind: "connected", remote: null };
  }
  if (lower.includes("connecting") && !lower.includes("reconnect")) {
    return { kind: "starting" };
  }
  if (lower.includes("reconnect") || lower.includes("waiting")) {
    return { kind: "reconnecting" };
  }
  return { kind: "error", reason: line, log_path: `${dataDir}/server.log` };
}

function mapMessage(m: RawMessage): Message {
  const content: ContentBlock[] = m.content.map((b) =>
    b.type === "thinking" ? { type: "thinking", thinking: b.text } : b,
  );
  return {
    id: m.id,
    role: m.role,
    content,
    tool_call_id: m.toolCallId ?? undefined,
    tool_name: m.toolName ?? undefined,
    is_error: m.isError,
    ui_blocks: m.uiBlocks && m.uiBlocks.length > 0 ? m.uiBlocks : undefined,
  };
}

export function mapSnapshot(
  raw: RawAppSnapshot,
  modes: Map<string, { permission: PermissionMode; interaction: InteractionMode }>,
): DesktopState {
  const wtByPath = new Map(raw.worktrees.map((w) => [w.path, w]));
  const threads: Thread[] = raw.hasRecords
    ? raw.records.map((r) => {
        const wt = wtByPath.get(r.cwd);
        return {
          session: r.session,
          title: r.title || r.prompt || r.session,
          project: r.project,
          cwd: r.cwd,
          branch: wt?.branch ?? null,
          worktree: Boolean(wt && wt.path.includes("worktree")),
          model: r.model,
          status: r.status,
          active_at: r.activeAt,
          dirty: wt?.dirty ?? 0,
          inbox: {
            pinned: r.inbox.pinned,
            snoozed_until: r.inbox.snoozedUntil,
            settled_at: r.inbox.settledAt,
            archived_at: r.inbox.archivedAt,
            state: r.inbox.state,
            unread: r.inbox.unread,
          },
        };
      })
    : [
        ...raw.live.map((l): Thread => {
          const wt = wtByPath.get(l.cwd);
          return {
            session: l.id,
            title: l.id,
            project: null,
            cwd: l.cwd,
            branch: wt?.branch ?? null,
            worktree: false,
            model: l.model,
            status: l.running ? "running" : "idle",
            active_at: Math.floor(Date.now() / 1000),
            dirty: wt?.dirty ?? 0,
            inbox: {
              pinned: false,
              snoozed_until: null,
              settled_at: null,
              archived_at: null,
              state: l.running ? "working" : "active",
              unread: false,
            },
          };
        }),
        ...raw.saved
          .filter((s) => !raw.live.some((l) => l.id === s.id))
          .map((s): Thread => {
            const wt = wtByPath.get(s.cwd);
            return {
              session: s.id,
              title: s.prompt || s.id,
              project: null,
              cwd: s.cwd,
              branch: wt?.branch ?? null,
              worktree: false,
              model: s.model,
              status: "stopped",
              active_at: s.mtime,
              dirty: wt?.dirty ?? 0,
              inbox: {
                pinned: false,
                snoozed_until: null,
                settled_at: null,
                archived_at: null,
                state: "active",
                unread: false,
              },
            };
          }),
      ];

  const projects = new Set<string>();
  if (raw.initialCwd) projects.add(raw.initialCwd);
  for (const t of threads) {
    if (t.cwd) projects.add(t.cwd);
  }
  const gitProjects: Record<string, boolean> = {};
  for (const p of projects) {
    gitProjects[p] = true;
  }

  let followed: SessionView | null = null;
  if (raw.session) {
    const mode = modes.get(raw.session.id) ?? {
      permission: "auto_accept_edits" as PermissionMode,
      interaction: "default" as InteractionMode,
    };
    const asks: Ask[] = raw.session.asks.map((a) => ({
      ask_id: a.askId,
      call_id: a.callId,
      tool: a.tool,
      request: a.request,
    }));
    const usage =
      raw.session.usage.contextTokens != null && raw.session.usage.contextWindow != null
        ? {
            context_tokens: raw.session.usage.contextTokens,
            context_window: raw.session.usage.contextWindow,
          }
        : null;
    followed = {
      session: raw.session.id,
      messages: raw.session.messages.map(mapMessage),
      turn: raw.session.running
        ? {
            id: "active",
            partial: raw.session.partial ? mapMessage(raw.session.partial) : null,
            elapsed_ms: 0,
          }
        : null,
      asks,
      queue: {
        steers: raw.session.queue.steers,
        follow_ups: raw.session.queue.followUps,
      },
      model: raw.session.model,
      permission_mode: mode.permission,
      interaction_mode: mode.interaction,
      usage,
    };
  }

  return {
    server: mapConnection(raw.connection, raw.dataDir),
    providers: raw.providers,
    threads,
    initial_cwd: raw.initialCwd,
    recent_projects: Array.from(projects),
    git_projects: gitProjects,
    followed,
    pairing: null,
  };
}

export function isTauri(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

function createTauriBridge(): Bridge {
  const modes = new Map<string, { permission: PermissionMode; interaction: InteractionMode }>();
  let latestRaw: RawAppSnapshot | null = null;
  let lastReplySeq = 0;
  const waiters: Array<(raw: RawAppSnapshot) => void> = [];

  async function refresh(): Promise<RawAppSnapshot> {
    const raw = await invoke<RawAppSnapshot>("get_snapshot");
    latestRaw = raw;
    for (const r of raw.replies) {
      if (r.seq > lastReplySeq) lastReplySeq = r.seq;
    }
    for (const fn of waiters.splice(0)) fn(raw);
    return raw;
  }

  function waitFor<T>(
    check: (raw: RawAppSnapshot) => T | undefined,
    timeoutMs = 30_000,
  ): Promise<T> {
    if (latestRaw) {
      const immediate = check(latestRaw);
      if (immediate !== undefined) return Promise.resolve(immediate);
    }
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new Error("Timed out waiting for server reply"));
      }, timeoutMs);
      const onSnap = (raw: RawAppSnapshot) => {
        const hit = check(raw);
        if (hit !== undefined) {
          clearTimeout(timer);
          resolve(hit);
        } else {
          waiters.push(onSnap);
        }
      };
      waiters.push(onSnap);
      void refresh().catch(() => {});
    });
  }

  async function waitOutcome(send: number): Promise<void> {
    const out = await waitFor((raw) => {
      const hit = raw.outcomes.find((o) => o.send === send && o.state !== "pending");
      return hit;
    });
    if (out.state === "failed") {
      throw new Error(out.reason ?? "Request failed");
    }
  }

  async function waitReply<K extends RawReplyEntry["kind"]>(
    send: number,
    kind: K,
    afterSeq: number,
  ): Promise<Extract<RawReplyEntry, { kind: K }>> {
    const res = await waitFor((raw) => {
      const out = raw.outcomes.find((o) => o.send === send && o.state === "failed");
      if (out) return { err: out.reason ?? "Request failed" } as const;
      const rep = raw.replies.find((r) => r.seq > afterSeq && r.kind === kind);
      if (rep) return { ok: rep as Extract<RawReplyEntry, { kind: K }> } as const;
      return undefined;
    });
    if ("err" in res) throw new Error(res.err);
    return res.ok;
  }

  return {
    preview: false,
    getSnapshot: async () => mapSnapshot(await refresh(), modes),
    onState: (handler) =>
      listen<number>("helyx:state", async () => {
        try {
          handler(mapSnapshot(await refresh(), modes));
        } catch {
          // ignore transient snapshot read errors
        }
      }),
    onMenu: (handler) =>
      listen<string>("helyx:menu", (e) => {
        const mapped = mapMenuId(e.payload);
        if (mapped) handler(mapped);
      }),
    followSession: (session) => invoke("follow_session", { sessionId: session }),
    startSession: async (r) => {
      const before = latestRaw?.followed ?? null;
      const send = await invoke<number>("start_session", {
        cwd: r.cwd,
        model: r.model || null,
        worktree: Boolean(r.worktree),
        base: r.worktree?.base ?? null,
        permissionMode: r.permissionMode,
        interactionMode: r.interactionMode,
        prompt: r.prompt || null,
      });
      await waitOutcome(send);
      const next = await waitFor((raw) =>
        raw.followed && raw.followed !== before ? raw.followed : undefined,
      );
      modes.set(next, { permission: r.permissionMode, interaction: r.interactionMode });
      return { session: next };
    },
    resumeSession: async (session) => {
      const send = await invoke<number>("resume_session", { sessionId: session });
      await waitOutcome(send);
    },
    sendMessage: async (session, text, delivery) => {
      const seq = lastReplySeq;
      const send = await invoke<number>("send_message", {
        sessionId: session,
        text,
        kind: delivery,
      });
      if (delivery === "aside") {
        const rep = await waitReply(send, "aside", seq);
        return { kind: "aside", answer: rep.text };
      }
      if (delivery === "handoff") {
        const rep = await waitReply(send, "handoff", seq);
        return { kind: "handoff", prompt: rep.prompt, source_session: rep.sourceSession };
      }
      await waitOutcome(send);
      return { kind: "queued" };
    },
    answerAsk: async (session, askId, answer) => {
      let payload = answer;
      if (payload == null) {
        const ask = latestRaw?.session?.asks.find((a) => a.askId === askId);
        payload =
          ask?.request.kind === "approval" ? { decision: "deny" } : { cancelled: true };
      }
      const send = await invoke<number>("answer_ask", {
        sessionId: session,
        askId,
        answer: payload,
      });
      await waitOutcome(send);
    },
    abortTurn: async (session) => {
      const send = await invoke<number>("abort_turn", { sessionId: session });
      await waitOutcome(send);
    },
    setModel: async (session, model) => {
      const send = await invoke<number>("set_model", { sessionId: session, model });
      await waitOutcome(send);
    },
    setMode: async (session, mode) => {
      const prev = modes.get(session) ?? {
        permission: "auto_accept_edits" as PermissionMode,
        interaction: "default" as InteractionMode,
      };
      modes.set(session, {
        permission: mode.permissionMode ?? prev.permission,
        interaction: mode.interactionMode ?? prev.interaction,
      });
      const send = await invoke<number>("set_mode", {
        sessionId: session,
        permissionMode: mode.permissionMode ?? null,
        interactionMode: mode.interactionMode ?? null,
      });
      await waitOutcome(send);
    },
    organizeSession: async (session, action) => {
      const send = await invoke<number>("organize_session", {
        sessionId: session,
        action: action.action,
        snoozedUntil: action.action === "snooze" ? action.until : null,
      });
      await waitOutcome(send);
    },
    searchSessions: async (query) => {
      const seq = lastReplySeq;
      const send = await invoke<number>("search_sessions", { query, limit: 25 });
      const rep = await waitReply(send, "sessions_search", seq);
      return rep.hits;
    },
    gitDiff: async (cwd, scope) => {
      const seq = lastReplySeq;
      const send = await invoke<number>("git_diff", { cwd, scope, base: null });
      const rep = await waitReply(send, "git_diff", seq);
      return { diff: rep.diff, truncated: rep.truncated, files: rep.files };
    },
    gitCommit: async (cwd, message) => {
      const seq = lastReplySeq;
      const send = await invoke<number>("git_commit", { cwd, message, paths: null });
      const rep = await waitReply(send, "git_commit", seq);
      return rep.sha;
    },
    gitPush: async (cwd) => {
      const seq = lastReplySeq;
      const send = await invoke<number>("git_push", { cwd });
      const rep = await waitReply(send, "git_push", seq);
      return rep.output;
    },
    checkpointsList: async (session) => {
      const seq = lastReplySeq;
      const send = await invoke<number>("checkpoints_list", { sessionId: session });
      const rep = await waitReply(send, "checkpoints_list", seq);
      return rep.checkpoints.map((c) => ({
        turn_id: c.turnId,
        ref_name: c.refName,
        sha: c.sha,
        created_at: c.createdAt,
      }));
    },
    checkpointsDiff: async (session, turnId) => {
      const seq = lastReplySeq;
      const send = await invoke<number>("checkpoints_diff", {
        sessionId: session,
        from: turnId,
        to: null,
      });
      const rep = await waitReply(send, "checkpoints_diff", seq);
      return { diff: rep.diff, truncated: rep.truncated };
    },
    checkpointsRestore: async (session, turnId) => {
      const seq = lastReplySeq;
      const send = await invoke<number>("checkpoints_restore", {
        sessionId: session,
        turnId,
      });
      await waitReply(send, "checkpoints_restore", seq);
    },
    saveLargePaste: async (text) => {
      const saved = await invoke<{ path: string; bytes: number; reference: string }>(
        "save_large_paste",
        { text },
      );
      return saved.path;
    },
    openInFinder: (path) => invoke("open_in_finder", { path }),
    pickFolder: async (defaultPath) => {
      const picked = await open({
        directory: true,
        multiple: false,
        defaultPath: defaultPath ?? undefined,
      });
      return typeof picked === "string" ? picked : null;
    },
    pickFiles: async () => {
      const picked = await open({ multiple: true });
      return Array.isArray(picked) ? picked : picked ? [picked] : [];
    },
  };
}

export function createBridge(): Bridge {
  return isTauri() ? createTauriBridge() : createMockBridge();
}
