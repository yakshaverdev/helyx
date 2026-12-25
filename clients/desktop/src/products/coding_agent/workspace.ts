// The Workspace of Helyx Code: what the coding product adds to a project on
// one server (`CONTEXT.md`). These helpers read the Workspace facts of the
// snapshot and the diffs of a thread. They draw nothing.

import { parseUnifiedDiff, type DiffFile } from "../../lib/diff";
import type { ToolCall } from "../../lib/transcript";
import type { TurnView } from "../../lib/turns";
import type { DesktopState, GitDiff, GitFile, Thread, UiBlock, WorkspaceFacts } from "../../lib/types";

export function workspaceOf(state: DesktopState, thread: Thread | null): WorkspaceFacts | null {
  return thread ? state.workspaces.threads[thread.session] ?? null : null;
}

export type Checkout = "worktree" | "checkout";

/** The words of a checkout, in a thread row and in the Context strip. */
export const CHECKOUT_WORDS: Record<Checkout, string> = { worktree: "worktree", checkout: "main checkout" };

/** The branches that a new worktree of the project can start from: the default first. */
export function baseBranches(state: DesktopState, project: string | undefined, fallback: string): string[] {
  const known = state.threads
    .filter((t) => t.project === project)
    .map((t) => state.workspaces.threads[t.session])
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
