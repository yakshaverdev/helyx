// The Workspace of Helyx Code: what the coding product adds to a project on
// one server (`CONTEXT.md`). Owns worktree discovery over `worktrees.list` and
// derives workspace facts, diffs, runs, plans, and file text for a thread.

import { useEffect, useRef } from "react";
import type { Bridge } from "../../../../clients/desktop/src/lib/bridge";
import { parseUnifiedDiff, type DiffFile } from "../../../../clients/desktop/src/lib/diff";
import { InvokeError } from "../../../../clients/desktop/src/lib/invoke";
import type { ToolCall } from "../../../../clients/desktop/src/lib/transcript";
import type { TurnView } from "../../../../clients/desktop/src/lib/turns";
import type { ActiveServer, DesktopState, Thread, UiBlock } from "../../../../clients/desktop/src/lib/types";
import { worktreesList, type GitDiff, type GitFile, type WorkspaceFacts, type Worktree } from "./ops";

const MAX_CONCURRENT_PROBES = 2;
const MAX_BUSY_RETRIES = 3;
const BUSY_BACKOFF_MS = 100;

interface ServerWorktrees {
  byPath: Map<string, Worktree>;
  probed: Map<string, boolean>;
}

const serverWorktrees = new Map<string, ServerWorktrees>();

function serverKey(active: ActiveServer): string {
  return active.kind === "local" ? "local" : `paired:${active.name}@${active.address}`;
}

function getServerCache(active: ActiveServer): ServerWorktrees {
  const key = serverKey(active);
  let entry = serverWorktrees.get(key);
  if (!entry) {
    entry = { byPath: new Map(), probed: new Map() };
    serverWorktrees.set(key, entry);
  }
  return entry;
}

/** Seeds worktree facts for a server (used by tests to simulate probed repos). */
export function seedWorktrees(worktrees: Worktree[], active: ActiveServer = { kind: "local" }): void {
  const cache = getServerCache(active);
  for (const wt of worktrees) {
    cache.byPath.set(wt.path, wt);
    cache.probed.set(wt.path, true);
  }
}

/** Clears cached worktrees (for tests). */
export function clearWorktreeCache(): void {
  serverWorktrees.clear();
}

function isWorktreePath(path: string, branch?: string | null): boolean {
  return /(^|\/)\.?worktrees\//.test(path) || Boolean(branch?.startsWith("helyx/"));
}

/** Whether a project folder is usable as a Git workspace (false when missing or probed non-git). */
export function projectIsGit(state: DesktopState, projectId: string | undefined): boolean {
  if (!projectId) return false;
  const folder = state.folders[projectId];
  if (!folder) return false;
  const cache = getServerCache(state.active_server);
  const known = cache.probed.get(folder);
  return known === undefined ? true : known;
}

export function workspaceOf(state: DesktopState, thread: Thread | null): WorkspaceFacts | null {
  const cwd = thread?.cwd;
  if (!cwd) return null;
  const wt = getServerCache(state.active_server).byPath.get(cwd);
  return {
    cwd,
    branch: wt?.branch ?? null,
    worktree: isWorktreePath(wt?.path ?? cwd, wt?.branch),
    dirty: wt?.dirty ?? 0,
  };
}

function normalizeRemoteAddr(addr: string): string {
  return addr.replace(/^\[([^\]]+)\]:(\d+)$/, "$1:$2");
}

function serverMatchesStatus(active: ActiveServer, status: DesktopState["server"]): boolean {
  if (status.kind !== "connected") return false;
  if (active.kind === "local") return status.remote === null;
  return status.remote !== null && normalizeRemoteAddr(status.remote) === normalizeRemoteAddr(active.address);
}

/**
 * Product sync hook: probes `worktrees.list` with bounded concurrency for
 * known project folders and thread `cwd`s on the active server.
 *
 * Refreshes on every reconnect or server switch, matches the exact remote
 * address before probing/storing, and never stalls when the folder list grows
 * while probes are in flight.
 */
export function useWorktreeSync(bridge: Bridge, state: DesktopState, notify: () => void): void {
  const targetMatches = serverMatchesStatus(state.active_server, state.server);
  const key = serverKey(state.active_server);
  const folders = [
    ...new Set([
      ...Object.values(state.folders),
      ...state.threads.map((t) => t.cwd).filter((c): c is string => Boolean(c)),
    ]),
  ];
  const folderSig = folders.join("\0");

  const ref = useRef<{
    mounted: boolean;
    key: string;
    connected: boolean;
    gen: number;
    activeServer: ActiveServer;
    folders: string[];
    notify: () => void;
    bridge: Bridge;
    inFlight: Set<string>;
    done: Set<string>;
    retries: Map<string, number>;
    retryAfter: Map<string, number>;
    timers: Set<ReturnType<typeof setTimeout>>;
  }>({
    mounted: true,
    key,
    connected: false,
    gen: 0,
    activeServer: state.active_server,
    folders,
    notify,
    bridge,
    inFlight: new Set(),
    done: new Set(),
    retries: new Map(),
    retryAfter: new Map(),
    timers: new Set(),
  });

  ref.current.activeServer = state.active_server;
  ref.current.folders = folders;
  ref.current.notify = notify;
  ref.current.bridge = bridge;

  useEffect(() => {
    const tracker = ref.current;
    tracker.mounted = true;
    return () => {
      tracker.mounted = false;
      tracker.gen += 1;
      for (const t of tracker.timers) clearTimeout(t);
      tracker.timers.clear();
      tracker.inFlight.clear();
    };
  }, []);

  useEffect(() => {
    const tracker = ref.current;
    const reset = () => {
      tracker.gen += 1;
      for (const t of tracker.timers) clearTimeout(t);
      tracker.timers.clear();
      tracker.inFlight.clear();
      tracker.done.clear();
      tracker.retries.clear();
      tracker.retryAfter.clear();
    };

    if (tracker.key !== key) {
      tracker.key = key;
      tracker.connected = false;
      reset();
    }

    if (!targetMatches) {
      if (tracker.connected) {
        tracker.connected = false;
        reset();
      }
      return;
    }

    if (!tracker.connected) {
      tracker.connected = true;
      reset();
    }

    const runGen = tracker.gen;
    const cache = getServerCache(tracker.activeServer);

    const pump = () => {
      if (!tracker.mounted || tracker.gen !== runGen) return;
      const now = Date.now();
      for (const cwd of tracker.folders) {
        if (tracker.inFlight.size >= MAX_CONCURRENT_PROBES) break;
        if (tracker.done.has(cwd) || tracker.inFlight.has(cwd)) continue;
        const readyAt = tracker.retryAfter.get(cwd) ?? 0;
        if (readyAt > now) continue;

        tracker.inFlight.add(cwd);
        worktreesList(tracker.bridge, cwd).then(
          (list) => {
            if (!tracker.mounted || tracker.gen !== runGen) return;
            tracker.inFlight.delete(cwd);
            tracker.done.add(cwd);
            tracker.retries.delete(cwd);
            tracker.retryAfter.delete(cwd);
            cache.probed.set(cwd, list.length > 0);
            if (list.length === 0) cache.byPath.delete(cwd);
            for (const wt of list) {
              cache.byPath.set(wt.path, wt);
              cache.probed.set(wt.path, true);
            }
            tracker.notify();
            pump();
          },
          (err) => {
            if (!tracker.mounted || tracker.gen !== runGen) return;
            tracker.inFlight.delete(cwd);
            const code = err instanceof InvokeError ? err.code : "";
            const attempts = tracker.retries.get(cwd) ?? 0;
            if (code === "busy" && attempts < MAX_BUSY_RETRIES) {
              const next = attempts + 1;
              tracker.retries.set(cwd, next);
              const delay = BUSY_BACKOFF_MS * next;
              tracker.retryAfter.set(cwd, Date.now() + delay);
              const timer = setTimeout(() => {
                tracker.timers.delete(timer);
                pump();
              }, delay);
              tracker.timers.add(timer);
            } else {
              tracker.done.add(cwd);
              const message = err instanceof Error ? err.message : "";
              if (code === "not_git" || (code === "failed" && /not a git repository/i.test(message))) {
                cache.probed.set(cwd, false);
                cache.byPath.delete(cwd);
                tracker.notify();
              }
            }
            pump();
          },
        );
      }
    };

    pump();
  }, [bridge, targetMatches, key, folderSig]);
}

export type Checkout = "worktree" | "checkout";

/** The words of a checkout, in a thread row and in the Context strip. */
export const CHECKOUT_WORDS: Record<Checkout, string> = { worktree: "worktree", checkout: "main checkout" };

/** The branches that a new worktree of the project can start from: the default first. */
export function baseBranches(state: DesktopState, project: string | undefined, fallback: string): string[] {
  const known = state.threads
    .filter((t) => t.project === project)
    .map((t) => workspaceOf(state, t))
    .filter((f): f is WorkspaceFacts => !!f && !f.worktree && !!f.branch)
    .map((f) => f.branch!);
  return [...new Set([fallback, ...known].filter(Boolean))];
}

/** A file of the Changes pane: its diff, and its status when Git gave one. */
export interface ChangedFile extends Omit<DiffFile, "added" | "removed"> {
  added: number | null;
  removed: number | null;
  status: GitFile["status"];
  cut?: boolean;
}

export const STATUS_LETTER: Record<GitFile["status"], string> = { added: "A", modified: "M", deleted: "D", untracked: "U" };

export function filesOfGitDiff(diff: GitDiff): ChangedFile[] {
  const patches = new Map(parseUnifiedDiff(diff.diff).map((f) => [f.path, f]));
  return diff.files.map(({ path, status, added, removed }) => ({
    path,
    hunks: patches.get(path)?.hunks ?? [],
    added: added ?? null,
    removed: removed ?? null,
    status,
  }));
}

export function filesOfDiffText(text: string): ChangedFile[] {
  return parseUnifiedDiff(text).map((f) => ({ ...f, status: f.hunks[0]?.old_start === 0 && f.removed === 0 ? "added" : "modified" }));
}

/** The files that the tool calls of a turn changed, from the diff blocks of the transcript. */
export function turnFiles(turn: TurnView): ChangedFile[] {
  const files = new Map<string, ChangedFile>();
  for (const row of turn.rows) {
    if (row.kind !== "tools") continue;
    for (const call of row.calls) {
      for (const block of call.ui_blocks) {
        if (block.kind !== "diff" || !block.path) continue;
        const before = files.get(block.path);
        const known =
          (before === undefined || (before.added !== null && before.removed !== null)) &&
          block.added !== undefined &&
          block.removed !== undefined;
        const added = known ? (before?.added ?? 0) + block.added! : null;
        const removed = known ? (before?.removed ?? 0) + block.removed! : null;
        files.set(block.path, {
          path: block.path,
          hunks: [...(before?.hunks ?? []), ...block.hunks],
          added,
          removed,
          status: before?.status ?? (block.hunks[0]?.old_start === 0 && removed === 0 ? "added" : "modified"),
          ...(before?.cut || block.cut ? { cut: true } : {}),
        });
      }
    }
  }
  return [...files.values()];
}

export function totals(files: { added: number | null; removed: number | null }[]): { added: number; removed: number } {
  let added = 0;
  let removed = 0;
  for (const f of files) {
    added += f.added ?? 0;
    removed += f.removed ?? 0;
  }
  return { added, removed };
}

/** `3 files changed`, in the words of the turn footer. */
export function filesChanged(count: number): string {
  return `${count} ${count === 1 ? "file" : "files"} changed`;
}

const fileName = (path: string) => path.split("/").pop() || path;

/** A conventional commit message from the changed files: a first draft to edit. */
export function draftCommitMessage(files: { path: string }[]): string {
  if (!files.length) return "";
  const names = files.map((f) => fileName(f.path));
  const tests = files.every((f) => /(^|\/)(test|tests|__tests__)\/|_test\.|\.test\./.test(f.path));
  const docs = files.every((f) => /\.(md|mdx|txt)$/.test(f.path));
  const type = tests ? "test" : docs ? "docs" : "feat";
  const dirs = new Set(files.map((f) => f.path.split("/").slice(-2, -1)[0]).filter(Boolean));
  const scope = dirs.size === 1 ? `(${[...dirs][0]})` : "";
  const list = names.length > 3 ? `${names.slice(0, 3).join(", ")} and ${names.length - 3} more` : names.join(", ");
  return `${type}${scope}: update ${list}`;
}

const allCalls = (turns: TurnView[]): ToolCall[] => turns.flatMap((t) => t.rows.flatMap((r) => (r.kind === "tools" ? r.calls : [])));

const RUN_TOOLS = new Set(["bash", "shell", "exec", "run"]);

/** The command runs of a thread, oldest first. */
export function runsOf(turns: TurnView[]): ToolCall[] {
  return allCalls(turns).filter((c) => RUN_TOOLS.has(c.name));
}

export function commandOf(call: ToolCall): string {
  const command = call.arguments.command;
  return typeof command === "string" ? command : call.name;
}

/** The log of the last runs: each command, then its output. */
export function runLog(runs: ToolCall[], last = 5): string {
  return runs
    .slice(-last)
    .map((c) => `$ ${commandOf(c)}\n${c.state === "running" ? "…" : c.output.trimEnd() || (c.state === "error" ? "failed" : "")}`)
    .join("\n\n");
}

export interface PlanStep {
  text: string;
  state: "done" | "current" | "open";
}

/** The newest plan or to-do list of a thread, when it has one. */
export function planOf(turns: TurnView[], running: boolean): PlanStep[] | null {
  const blocks: UiBlock[] = turns.flatMap((t) => t.rows.flatMap((r) => (r.kind === "tools" ? r.calls.flatMap((c) => c.ui_blocks) : r.kind === "blocks" ? r.blocks : [])));
  const plan = [...blocks].reverse().find((b): b is Extract<UiBlock, { kind: "plan" | "todo" }> => b.kind === "plan" || b.kind === "todo");
  if (!plan) return null;
  if (plan.kind === "todo") return plan.items.map((i) => ({ text: i.text, state: i.status === "done" ? "done" : i.status === "in_progress" ? "current" : "open" }));
  const next = plan.steps.findIndex((s) => !s.done);
  return plan.steps.map((s, i) => ({ text: s.text, state: s.done ? "done" : running && i === next ? "current" : "open" }));
}

/** The text of a file, from the newest tool call of the thread that read or wrote it. */
export function fileTextOf(turns: TurnView[], path: string): string | null {
  const matches = (value: unknown) => typeof value === "string" && (value === path || value.endsWith("/" + path) || path.endsWith("/" + value));
  const call = [...allCalls(turns)].reverse().find((c) => (c.name === "read" || c.name === "write") && c.state === "ok" && (matches(c.arguments.path) || matches(c.arguments.file_path)) && c.output.includes("\n"));
  return call ? call.output : null;
}
