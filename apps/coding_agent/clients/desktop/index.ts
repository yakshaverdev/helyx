// Helyx Code: the coding product. It fills the regions of the shell with
// the Workspace facets, the target strip (project, branch and worktree, and
// the modes of a session), the Inspector cards (Workspace, Changes, Plan,
// Runs, Subagents) and the File detail, the checkpoint of each turn with
// its `Restore` control, the `Code` settings page, the
// `Projects` head of the sidebar, and its commands.

import { attentionOf } from "../../../../clients/desktop/src/lib/attention";
import type { ModeOption, Product, ShellApi } from "../../../../clients/desktop/src/shell/regions";
import { copyText } from "../../../../clients/desktop/src/shell/ui";
import { useChanges } from "./changes";
import { ChangesPane, type ChangesArg } from "./ChangesPane";
import { useCheckpoints } from "./TurnRestore";
import { FilePane } from "./FilePane";
import {
  CHECKOUT_WORDS,
  baseBranches,
  commandOf,
  filesChanged,
  planOf,
  projectIsGit,
  runLog,
  runsOf,
  totals,
  turnFiles,
  useWorktreeSync,
  workspaceOf,
  type Checkout,
} from "./workspace";

export const PERMISSION_MODES: ModeOption[] = [
  { id: "supervised", label: "Ask before edits", detail: "Helyx asks before each file edit and each command." },
  { id: "auto_accept_edits", label: "Accept edits", detail: "File edits run. Commands still ask." },
  { id: "auto", label: "Auto", detail: "Edits and safe commands run. Risky commands ask." },
  { id: "full_access", label: "Full access", detail: "Nothing asks. You hold the risk.", elevated: true },
];

const INTERACTION_MODES: ModeOption[] = [
  { id: "default", label: "Build", detail: "The agent makes the change." },
  { id: "plan", label: "Plan", detail: "The agent writes a plan first and changes no file." },
];

const TREE_OPTIONS = [
  { value: "worktree", label: "New worktree", detail: "A separate copy on its own branch. Your checkout stays clean." },
  { value: "checkout", label: "Main checkout", detail: "Edits go to the folder that is open." },
];

/** The rows that a card of the Inspector rail holds at most. */
const CARD_ROWS = 4;

const SUB_STATE = { working: "Working", needs: "Needs you", idle: "Done" } as const;

const fail = (api: ShellApi) => (e: unknown) => api.toast(String(e instanceof Error ? e.message : e));
const fileName = (path: string) => path.split("/").pop() || path;
const children = (api: ShellApi) => api.state.threads.filter((t) => t.parent?.kind === "child" && t.parent.session === api.thread?.session);

export const codingAgent: Product = {
  id: "coding_agent",
  name: "Helyx Code",
  workspace: "threads",
  useSync: useWorktreeSync,

  threadFacets: [
    { key: "project", label: "Project", icon: "folder", value: (t, s) => s.projects.find((p) => p.id === t.project)?.name ?? null },
    // A group has no default branch, so a row always shows the branch of its thread.
    { key: "branch", label: "Branch", icon: "branch", mono: true, value: (t, s) => workspaceOf(s, t)?.branch ?? null, groupDefault: () => null },
    {
      key: "checkout",
      label: "Checkout",
      icon: "fork",
      value: (t, s) => {
        const facts = workspaceOf(s, t);
        return facts ? CHECKOUT_WORDS[facts.worktree ? "worktree" : "checkout"] : null;
      },
      groupDefault: (_project, api) => CHECKOUT_WORDS[api.pref<Checkout>("code.worktree")],
    },
    {
      key: "dirty",
      label: "Changed files",
      icon: "diff",
      rowOnly: true,
      value: (t, s) => {
        const dirty = workspaceOf(s, t)?.dirty ?? 0;
        return dirty > 0 ? `${dirty} changed` : null;
      },
      groupDefault: () => null,
    },
  ],

  contextStrip: [
    {
      key: "project",
      kind: "pick",
      label: "Project",
      icon: "folder",
      options: (ctx) => [...ctx.state.projects.map((p) => ({ value: p.id, label: p.name, detail: ctx.state.folders[p.id] })), { value: "", label: "No project", detail: "Start without a project folder." }],
      initial: (ctx) => ctx.state.initial_project ?? ctx.state.projects[0]?.id ?? "",
      action: { label: "Add project", icon: "folderPlus", command: "code.project.add" },
      apply: (values, request, ctx) => {
        const folder = ctx.state.folders[values.project];
        return folder ? { ...request, cwd: folder } : request;
      },
    },
    {
      key: "base",
      kind: "pick",
      label: "Start from",
      icon: "branch",
      options: (ctx) => [
        { value: "", label: "Current branch", detail: "Auto. Follows the checkout of the folder." },
        ...baseBranches(ctx.state, ctx.values.project, ctx.pref<string>("code.base")).map((b) => ({ value: b, label: b })),
      ],
      // No branch name is fixed in code: a blank base is the branch that the folder has now.
      initial: (ctx) => ctx.pref<string>("code.base") || "",
      off: (ctx) => (projectIsGit(ctx.state, ctx.values.project) ? null : "Choose a Git folder to work on a branch or in a worktree"),
    },
    {
      key: "tree",
      kind: "pick",
      label: "Work in",
      within: "base",
      options: () => TREE_OPTIONS,
      initial: (ctx) => ctx.pref<string>("code.worktree"),
      apply: (values, request, ctx) => {
        if (values.tree !== "worktree" || !request.cwd || !projectIsGit(ctx.state, values.project)) return request;
        const base = values.base?.trim();
        const worktree: Record<string, unknown> = { branch: `thread-${Date.now()}` };
        if (base) worktree.base = base;
        return { ...request, extra: { ...request.extra, worktree } };
      },
    },
    { key: "interaction", kind: "mode", label: "Mode", icon: "mode", cycle: true, show: "segmented", options: INTERACTION_MODES, initial: () => "default" },
    { key: "permission", kind: "mode", label: "Access", icon: "shield", show: "foot", options: PERMISSION_MODES, initial: (ctx) => ctx.pref<string>("code.permission") },
  ],

  inspector: [
    {
      id: "workspace",
      label: "Workspace",
      icon: "branch",
      useSummary: (api) => {
        const facts = workspaceOf(api.state, api.thread);
        if (!facts) return null;
        const project = api.state.projects.find((p) => p.id === api.thread?.project)?.name ?? "No project";
        const mode = INTERACTION_MODES.find((m) => m.id === api.view?.modes.interaction)?.label;
        return {
          card: {
            kind: "facts",
            facts: [
              { label: "Project", value: project },
              ...(facts.branch ? [{ label: "Branch", value: facts.branch, mono: true }] : []),
              { label: "Worktree", value: facts.worktree ? "Own worktree" : "Main checkout" },
              ...(mode ? [{ label: "Mode", value: mode }] : []),
            ],
          },
        };
      },
    },
    {
      id: "changes",
      label: "Changes",
      icon: "diff",
      useSummary: (api) => {
        const { files } = useChanges(api, "uncommitted");
        if (!files) return null;
        if (files.length) {
          const shown = files.slice(0, CARD_ROWS).map((f) => ({ path: f.path, added: f.added, removed: f.removed }));
          const known = files.every((f) => f.added !== null && f.removed !== null);
          const head = known ? totals(files) : { text: filesChanged(files.length) };
          return { ...head, card: { kind: "files", files: shown, more: files.length - shown.length, action: "Review changes" } };
        }
        // A thread that changed files before still has a branch to look at.
        return api.turns.some((t) => turnFiles(t).length > 0) ? { text: "Clean" } : null;
      },
      detail: ChangesPane,
      turnFact: (turn) => {
        const count = turnFiles(turn).length;
        return count ? { text: filesChanged(count), arg: { scope: "turn", turn: turn.key } satisfies ChangesArg } : null;
      },
      useTurnFoot: useCheckpoints,
    },
    {
      id: "plan",
      label: "Plan",
      icon: "list",
      useSummary: (api) => {
        const plan = planOf(api.turns, !!api.view?.turn);
        return plan ? { text: `${plan.filter((s) => s.state === "done").length} of ${plan.length}`, card: { kind: "steps", items: plan } } : null;
      },
      detail: { kind: "checklist", items: (api) => planOf(api.turns, !!api.view?.turn) ?? [] },
      showsBlocks: ["plan", "todo"],
    },
    {
      id: "runs",
      label: "Runs",
      icon: "run",
      useSummary: (api) => {
        const runs = runsOf(api.turns);
        if (!runs.length) return null;
        const live = api.view?.turn ? runs.find((r) => r.state === "running") : undefined;
        const lines = runs.slice(-CARD_ROWS).map((r) => ({ text: commandOf(r), mono: true, live: r === live, state: r === live ? undefined : r.state === "error" ? "Failed" : r.state === "running" ? "Stopped" : undefined }));
        return { live: !!live, text: `${runs.length} ${runs.length === 1 ? "run" : "runs"}`, card: { kind: "lines", lines } };
      },
      detail: {
        kind: "log",
        text: (api) => runLog(runsOf(api.turns)),
        live: (api) => !!api.view?.turn && runsOf(api.turns).some((r) => r.state === "running"),
        stop: { label: "Interrupt the turn", command: "thread.interrupt" },
      },
    },
    {
      id: "subagents",
      label: "Subagents",
      icon: "fork",
      useSummary: (api) => {
        const subs = children(api);
        if (!subs.length) return null;
        const working = subs.filter((t) => attentionOf(t) !== "idle").length;
        const lines = subs.slice(0, CARD_ROWS).map((t) => ({ text: t.title, live: attentionOf(t) === "working", state: SUB_STATE[attentionOf(t)] }));
        return { live: working > 0, text: working ? `${subs.length - working} of ${subs.length}` : `${subs.length} done`, card: { kind: "lines", lines } };
      },
      detail: {
        kind: "sheets",
        empty: "This thread started no subagent.",
        sheets: (api) =>
          children(api).map((t) => {
            const attention = attentionOf(t);
            return { title: t.title, live: attention === "working", state: SUB_STATE[attention] };
          }),
      },
    },
    {
      id: "file",
      label: "File",
      icon: "file",
      opensPaths: true,
      title: (arg) => (typeof arg === "string" ? fileName(arg) : "File"),
      subtitle: (arg) => (typeof arg === "string" ? arg : null),
      detail: FilePane,
    },
  ],

  settings: [
    {
      id: "code",
      name: "Code",
      icon: "code",
      lede: "The defaults of Helyx Code: where a thread works, what it does without a question, and how you review it.",
      rows: [
        { title: "Worktree policy", sentence: "Where a new thread works on this server.", control: { kind: "segmented", key: "code.worktree", default: "worktree", options: TREE_OPTIONS.map(({ value, label }) => ({ value, label })) } },
        { title: "Base branch", sentence: "Blank is Auto: a new worktree starts from the branch that the folder has now.", control: { kind: "text", key: "code.base", default: "", placeholder: "Auto — current branch" } },
        { title: "Default access", sentence: "A new thread starts with this access. You can change it in the model popover.", control: { kind: "select", key: "code.permission", default: "auto_accept_edits", options: PERMISSION_MODES.map((m) => ({ value: m.id, label: m.label })) } },
        { title: "Review scope", sentence: "The scope that Changes opens with.", control: { kind: "select", key: "code.reviewScope", default: "turn", options: [{ value: "turn", label: "This turn" }, { value: "uncommitted", label: "Uncommitted" }, { value: "branch", label: "Branch" }] } },
        { title: "Push after commit", sentence: "Commit also pushes the branch.", control: { kind: "switch", key: "code.pushAfterCommit", default: false } },
      ],
    },
  ],

  threadGroups: { label: "Projects", add: { label: "Add project", hint: "Open a folder to start a thread.", command: "code.project.add" } },
  heading: "What should we build?",

  commands: [
    { id: "code.thread.worktree", title: "New thread in a worktree", shortcut: "⇧⌘N", run: (api) => api.newThread({ tree: "worktree" }) },
    {
      id: "code.project.add",
      title: "Add project",
      shortcut: "⌘O",
      icon: "folderPlus",
      quickLink: "Add a project folder",
      menu: ["open_project"],
      run: (api) => {
        api.bridge
          .pickFolder(api.state.initial_project)
          .then(async (path) => {
            if (!path) return;
            const project = await api.bridge.addProject(path);
            api.newThread({ project: project.id });
          })
          .catch(fail(api));
      },
    },
    { id: "code.changes", title: "Open Changes", shortcut: "⌘D", when: (api) => !!workspaceOf(api.state, api.thread), run: (api) => api.openInspector("changes") },
    { id: "code.runs", title: "Open Runs", shortcut: "⌘J", when: (api) => runsOf(api.turns).length > 0, run: (api) => api.openInspector("runs") },
    {
      id: "code.folder.reveal",
      title: "Show the folder of the thread",
      when: (api) => !!workspaceOf(api.state, api.thread),
      run: (api) => void api.bridge.openInFinder(workspaceOf(api.state, api.thread)!.cwd).catch(fail(api)),
    },
    {
      id: "code.branch.copy",
      title: "Copy the branch name",
      when: (api) => !!workspaceOf(api.state, api.thread)?.branch,
      run: (api) => void copyText(workspaceOf(api.state, api.thread)!.branch!).then(() => api.toast("The branch name is on the clipboard"), fail(api)),
    },
  ],
};
