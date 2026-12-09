// The Coding Agent fills the 4 slots of the bare shell: git badges and
// Finder actions on session cards, the worktree option of a new session, the
// branch badge of the composer, and the Diff, Files, and Checkpoints tabs.

import { Copy, FileDiff, FolderTree, GitBranch, GitFork, History } from "lucide-react";
import { CheckpointsTab, DiffTab, FilesTab } from "../components/InspectorDrawer";
import { basename } from "../lib/inbox";
import type { ComposerControlProps, NewSessionOptionProps, ShellPlugin } from "./slots";

function WorktreeOption({ cwd, isGit, options, setOption }: NewSessionOptionProps) {
  const on = !!options.worktree && isGit;
  const reason = !cwd ? "Choose a project first" : !isGit ? "Not a git repository" : "Run the thread in a new git worktree";
  return (
    <div className="worktree-option">
      <label className={`toggle ${!isGit ? "is-disabled" : ""}`} title={reason}>
        <input type="checkbox" role="switch" checked={on} disabled={!isGit} onChange={(e) => setOption("worktree", e.target.checked)} />
        <span className="toggle-track" aria-hidden><span className="toggle-thumb" /></span>
        <GitFork size={13} aria-hidden />
        <span>New worktree</span>
      </label>
      {!isGit && cwd && <span className="muted small">{reason}</span>}
      {on && (
        <input
          className="text-input small mono"
          aria-label="Branch name"
          placeholder="branch name (optional)"
          value={(options.branch as string) ?? ""}
          onChange={(e) => setOption("branch", e.target.value)}
        />
      )}
    </div>
  );
}

function BranchBadge({ api }: ComposerControlProps) {
  const t = api.thread;
  if (!t?.branch) return null;
  return (
    <span className="pill is-static mono" title={t.worktree ? `Worktree on ${t.branch}` : `Branch ${t.branch}`}>
      {t.worktree ? <GitFork size={12} aria-hidden /> : <GitBranch size={12} aria-hidden />}
      <span className="pill-text">{t.branch}</span>
    </span>
  );
}

const slug = (text: string) =>
  text
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-|-$/g, "")
    .slice(0, 40);

export const codingAgentPlugin: ShellPlugin = {
  id: "coding_agent",
  sessionCard: [
    {
      id: "git",
      badges: (t) => [
        { label: basename(t.project ?? t.cwd), tone: "muted" },
        ...(t.branch ? [{ label: t.branch, tone: "muted" as const, mono: true, icon: t.worktree ? GitFork : GitBranch, title: t.worktree ? "Worktree" : "Branch" }] : []),
        ...(t.dirty > 0 ? [{ label: `${t.dirty}`, tone: "waiting" as const, icon: FileDiff, title: `${t.dirty} changed files` }] : []),
      ],
      actions: [
        {
          id: "copy_branch",
          label: "Copy Branch Name",
          icon: Copy,
          run: (t, api) =>
            t.branch
              ? void navigator.clipboard?.writeText(t.branch).then(() => api.toast("Branch name copied"), () => {})
              : api.toast("This thread has no branch"),
        },
      ],
    },
  ],
  newSessionOptions: [
    {
      id: "worktree",
      render: WorktreeOption,
      apply: (options, request) =>
        options.worktree
          ? {
              ...request,
              worktree: {
                branch: ((options.branch as string) || slug(request.prompt) || `thread-${Date.now().toString(36)}`).trim(),
                base: (options.base as string) || null,
              },
            }
          : request,
    },
  ],
  composerControls: [{ id: "branch", render: BranchBadge }],
  drawerTabs: [
    { id: "diff", label: "Diff", icon: FileDiff, shortcut: "⌘D", render: DiffTab },
    { id: "files", label: "Files", icon: FolderTree, shortcut: "⌘E", render: FilesTab },
    { id: "checkpoints", label: "Checkpoints", icon: History, shortcut: "⇧⌘H", render: CheckpointsTab },
  ],
};
