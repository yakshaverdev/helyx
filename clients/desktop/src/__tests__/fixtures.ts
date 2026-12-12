import type { DesktopState, Inbox, Message, SessionView, Thread, UiBlock, WorkspaceFacts } from "../lib/types";

export const NOW = 1_800_000_000;

export function thread(partial: Partial<Omit<Thread, "inbox">> & { session: string; inbox?: Partial<Inbox> }): Thread {
  const { inbox, ...rest } = partial;
  return {
    title: partial.session,
    project: null,
    parent: null,
    model: "kestrel/large-4",
    status: "idle",
    active_at: NOW - 600,
    ...rest,
    inbox: { pinned: false, snoozed_until: null, settled_at: null, archived_at: null, state: "active", unread: false, ...inbox },
  };
}

export function state(partial: Partial<DesktopState> = {}, facts: Record<string, Partial<WorkspaceFacts>> = {}): DesktopState {
  return {
    server: { kind: "connected", remote: null },
    active_server: { kind: "local" },
    paired_servers: [],
    providers: [],
    projects: [],
    threads: [],
    followed: null,
    workspaces: {
      threads: Object.fromEntries(Object.entries(facts).map(([session, f]) => [session, { cwd: "/code/helyx", branch: "main", worktree: false, dirty: 0, ...f }])),
      projects: { "/code/helyx": { path: "/code/helyx", git: true } },
      initial: "/code/helyx",
    },
    ...partial,
  };
}

export const user = (id: string, text: string): Message => ({ id, role: "user", content: [{ type: "text", text }] });
export const text = (id: string, body: string): Message => ({ id, role: "assistant", content: [{ type: "text", text: body }] });

export function call(id: string, name: string, args: Record<string, unknown>): Message {
  return { id, role: "assistant", content: [{ type: "tool_call", id: `${id}-c`, name, arguments: args }] };
}

export function result(id: string, callId: string, name: string, output: string, ui_blocks?: UiBlock[], is_error = false): Message {
  return { id, role: "tool_result", tool_call_id: callId, tool_name: name, is_error, content: [{ type: "text", text: output }], ui_blocks };
}

export function view(messages: Message[], extra: Partial<SessionView> = {}): SessionView {
  return { session: "s1", messages, turn: null, asks: [], queue: { steers: 0, follow_ups: 0 }, model: "kestrel/large-4", effort: null, modes: {}, usage: null, durations: {}, ...extra };
}

export const diffBlock = (path: string, added = 1, removed = 0): UiBlock => ({
  kind: "diff",
  text: `diff: ${path}`,
  path,
  added,
  removed,
  hunks: [{ header: "@@ -1,1 +1,2 @@", old_start: 1, new_start: 1, lines: [{ kind: "added", text: "new", old: null, new: 1 }] }],
});
