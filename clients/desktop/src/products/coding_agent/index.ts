// Helyx Code: the coding product. It fills the regions of the shell with
// the Workspace facets, the Context strip (project, base branch, worktree
// policy, and the modes of a session), the Inspector rows (Changes, Plan,
// Runs, Subagents, File), one settings group, and its commands.

import { attentionOf } from "../../lib/attention";
import type { ModeOption, Product, ShellApi } from "../../shell/regions";
import { copyText } from "../../shell/ui";
import { useChanges } from "./changes";
import { ChangesPane, type ChangesArg } from "./ChangesPane";
import { FilePane } from "./FilePane";
import { CHECKOUT_WORDS, baseBranches, commandOf, filesChanged, planOf, runLog, runsOf, totals, turnFiles, workspaceOf, type Checkout } from "./workspace";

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
  { value: "worktree", label: "New worktree", detail: "The thread gets its own checkout." },
  { value: "checkout", label: "Use the checkout", detail: "The thread works in the project folder." },
];

const fail = (api: ShellApi) => (e: unknown) => api.toast(String(e instanceof Error ? e.message : e));
const fileName = (path: string) => path.split("/").pop() || path;
const children = (api: ShellApi) => api.state.threads.filter((t) => t.parent?.kind === "child" && t.parent.session === api.thread?.session);

export const codingAgent: Product = {
  id: "coding_agent",
  name: "Helyx Code",

  threadFacets: [
    { key: "project", label: "Project", icon: "folder", value: (t, s) => s.projects.find((p) => p.id === t.project)?.name ?? null },
    { key: "branch", label: "Branch", icon: "branch", mono: true, value: (t, s) => workspaceOf(s, t)?.branch ?? null },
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
  ],

  contextStrip: [
    {
      key: "project",
      kind: "pick",
      label: "Project",
      icon: "folder",
      options: (ctx) => ctx.state.projects.map((p) => ({ value: p.id, label: p.name })),
      initial: (ctx) => ctx.state.workspaces.initial ?? ctx.state.projects[0]?.id ?? null,
      action: { label: "Add project", icon: "folderPlus", command: "code.project.add" },
      apply: (values, request, ctx) => {
        const folder = ctx.state.workspaces.projects[values.project];
        return folder ? { ...request, cwd: folder.path } : request;
      },
    },
    {
      key: "base",
      kind: "pick",
      label: "Base branch",
      icon: "branch",
      mono: true,
      options: (ctx) => [
        { value: "", label: "Current branch" },
        ...baseBranches(ctx.state, ctx.values.project, ctx.pref<string>("code.base")).map((b) => ({ value: b, label: b })),
      ],
      initial: (ctx) => ctx.pref<string>("code.base") || "",
    },
    {
      key: "tree",
      kind: "pick",
      label: "Worktree policy",
      options: () => TREE_OPTIONS,
      initial: (ctx) => ctx.pref<string>("code.worktree"),
      apply: (values, request) => (values.tree === "worktree" && request.cwd ? { ...request, worktree: { base: values.base || null } } : request),
    },
    { key: "interaction", kind: "mode", label: "Mode", icon: "mode", cycle: true, options: INTERACTION_MODES, initial: () => "default" },
    { key: "permission", kind: "mode", label: "Permissions", icon: "shield", options: PERMISSION_MODES, initial: (ctx) => ctx.pref<string>("code.permission") },
  ],

  inspector: [
    {
      id: "changes",
      label: "Changes",
      icon: "diff",
      useSummary: (api) => {
        const { files } = useChanges(api, "uncommitted");
        if (!files) return null;
        if (files.length) return totals(files);
        // A thread that changed files before still has a branch to look at.
        return api.turns.some((t) => turnFiles(t).length > 0) ? { text: "Clean" } : null;
      },
      detail: ChangesPane,
      turnFact: (turn) => {
        const count = turnFiles(turn).length;
        return count ? { text: filesChanged(count), arg: { scope: "turn", turn: turn.key } satisfies ChangesArg } : null;
      },
    },
    {
      id: "plan",
      label: "Plan",
      icon: "list",
      useSummary: (api) => {
        const plan = planOf(api.turns, !!api.view?.turn);
        return plan ? { text: `${plan.filter((s) => s.state === "done").length} of ${plan.length}` } : null;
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
        return live ? { live: true, text: commandOf(live).slice(0, 18) } : { text: `${runs.length} ${runs.length === 1 ? "run" : "runs"}` };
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
        return working ? { live: true, text: `${subs.length - working} of ${subs.length}` } : { text: `${subs.length} done` };
      },
      detail: {
        kind: "sheets",
        empty: "This thread started no subagent.",
        sheets: (api) =>
          children(api).map((t) => {
            const attention = attentionOf(t);
            return { title: t.title, live: attention === "working", state: attention === "working" ? "Working" : attention === "needs" ? "Needs you" : "Done" };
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
      id: "workspaces",
      name: "Workspaces",
      lede: "How a thread gets its folder.",
      rows: [
        { title: "Worktree policy", sentence: "Where a new thread works on this server.", control: { kind: "select", key: "code.worktree", default: "worktree", options: TREE_OPTIONS.map(({ value, label }) => ({ value, label })) } },
        { title: "Base branch", sentence: "Leave blank to start from the repository's current branch.", control: { kind: "text", key: "code.base", default: "" } },
      ],
    },
    {
      id: "permissions",
      name: "Permissions",
      lede: "What the agent does without a question.",
      rows: [
        { title: "Default mode", sentence: "A new thread starts in this mode.", control: { kind: "select", key: "code.permission", default: "auto_accept_edits", options: PERMISSION_MODES.map((m) => ({ value: m.id, label: m.label })) } },
      ],
    },
    {
      id: "review",
      name: "Review",
      lede: "What the Changes pane shows, and how a commit leaves it.",
      rows: [
        { title: "Default scope", sentence: "The scope that Changes opens with.", control: { kind: "select", key: "code.reviewScope", default: "turn", options: [{ value: "turn", label: "This turn" }, { value: "uncommitted", label: "Uncommitted" }, { value: "branch", label: "Branch" }] } },
        { title: "Push after commit", sentence: "Commit also pushes the branch.", control: { kind: "switch", key: "code.pushAfterCommit", default: false } },
      ],
    },
  ],

  commands: [
    { id: "code.thread.worktree", title: "New thread in a worktree", shortcut: "⇧⌘N", menu: ["new_worktree_thread"], run: (api) => api.newThread({ tree: "worktree" }) },
    {
      id: "code.project.add",
      title: "Add project",
      shortcut: "⌘O",
      icon: "folderPlus",
      sidebar: true,
      menu: ["open_project"],
      run: (api) => {
        api.bridge
          .pickFolder(api.state.workspaces.initial)
          .then(async (path) => {
            if (!path) return;
            const project = await api.bridge.addProject(path);
            api.newThread({ project: project.id });
          })
          .catch(fail(api));
      },
    },
    { id: "code.changes", title: "Open Changes", shortcut: "⌘D", menu: ["diff_drawer", "checkpoints_drawer"], when: (api) => !!workspaceOf(api.state, api.thread), run: (api) => api.openInspector("changes") },
    { id: "code.runs", title: "Open Runs", shortcut: "⌘J", menu: ["terminal"], when: (api) => runsOf(api.turns).length > 0, run: (api) => api.openInspector("runs") },
    {
      id: "code.folder.reveal",
      title: "Show the folder of the thread",
      menu: ["files_drawer"],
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
