import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { foldTurns } from "../../../../../clients/desktop/src/lib/turns";
import type { StartRequest, UiBlock } from "../../../../../clients/desktop/src/lib/types";
import { applyStrip, createRegistry, currentOption, initialStripValues, modesAt, optionsOf, rowFacets, stripModes, threadFacts, turnFacts, visibleCommands, type ShellApi, type StripPick } from "../../../../../clients/desktop/src/shell/regions";
import { call, diffBlock, result, state, text, thread, user } from "../../../../../clients/desktop/src/__tests__/fixtures";
import { codingAgent, PERMISSION_MODES } from "../index";
import { baseBranches, clearWorktreeCache, commandOf, draftCommitMessage, fileTextOf, filesChanged, filesOfDiffText, planOf, runLog, runsOf, seedWorktrees, totals, turnFiles, workspaceOf } from "../workspace";

const registry = createRegistry([codingAgent]);
const PREFS: Record<string, unknown> = { "code.worktree": "worktree", "code.permission": "auto_accept_edits", "code.base": "main", "code.reviewScope": "turn" };
const prefWith = (overrides: Record<string, unknown> = {}) => <T,>(key: string) => ({ ...PREFS, ...overrides })[key] as T;
const pref = prefWith();
const NONE = new Set<string>();
const REQUEST: StartRequest = { prompt: "Fix the race", model: "kestrel/large-4", effort: null };
const THREADS = [
  thread({ session: "wt", project: "/code/helyx", cwd: "/code/helyx/.worktrees/race" }),
  thread({ session: "main", project: "/code/helyx", cwd: "/code/helyx" }),
];
const STATE = state({
  projects: [{ id: "/code/helyx", name: "helyx" }],
  folders: { "/code/helyx": "/code/helyx" },
  threads: THREADS,
});
const tool = (n: number, name: string, args: Record<string, unknown>, out: string, ui?: UiBlock[]) => [call(`a${n}`, name, args), result(`r${n}`, `a${n}-c`, name, out, ui)];
const turns = foldTurns([
  user("u1", "Fix it"),
  ...tool(1, "read", { path: "lib/helyx/session.ex" }, "defmodule Helyx.Session do\n  def start, do: :ok\nend"),
  ...tool(2, "edit", { path: "lib/helyx/session.ex" }, "Edited", [diffBlock("lib/helyx/session.ex", 4, 1), { kind: "plan", text: "plan", steps: [{ text: "Read", done: true }, { text: "Change", done: false }, { text: "Test", done: false }] }]),
  ...tool(3, "edit", { path: "lib/helyx/session.ex" }, "Edited", [diffBlock("lib/helyx/session.ex", 2, 0)]),
  ...tool(4, "write", { path: "test/helyx/session_test.exs" }, "Wrote", [diffBlock("test/helyx/session_test.exs", 5, 0)]),
  ...tool(5, "bash", { command: "mix test" }, "3 tests, 0 failures"),
  text("a6", "Done."), user("u2", "Thanks. What is next?"), text("a7", "Nothing."),
], NONE, false);

beforeEach(() => {
  clearWorktreeCache();
  seedWorktrees([
    { path: "/code/helyx/.worktrees/race", branch: "wt/race", head: "a1", dirty: 0, ahead: 0, behind: 0 },
    { path: "/code/helyx", branch: "release/0.9", head: "a2", dirty: 0, ahead: 0, behind: 0 },
  ]);
});

afterEach(() => {
  clearWorktreeCache();
});

describe("the contributions of Helyx Code", () => {
  it("registers regions, thread groups, heading, quick links, settings, and elevated mode", () => {
    expect([registry.stageView, registry.threadFacets.map((f) => f.key), registry.contextStrip.map((c) => `${c.kind}:${c.key}`)]).toEqual([[], ["project", "branch", "checkout", "dirty"], ["pick:project", "pick:base", "pick:tree", "mode:interaction", "mode:permission"]]);
    expect(registry.inspector.map((c) => c.id)).toEqual(["workspace", "changes", "plan", "runs", "subagents", "file"]);
    for (const bad of ["Files", "Checkpoints"]) expect(registry.inspector.map((c) => c.label), bad).not.toContain(bad);
    expect([registry.settings.map((g) => g.name), registry.settings[0].pages.map((p) => [p.id, p.name, p.icon])]).toEqual([["Helyx Code"], [["code", "Code", "code"]]]);
    for (const bad of ["More", "Advanced", "Other"]) expect(registry.settings[0].pages.map((p) => p.name), bad).not.toContain(bad);
    expect(registry.threadGroups).toEqual({ label: "Projects", add: { label: "Add project", hint: "Open a folder to start a thread.", command: "code.project.add" } });
    expect([registry.heading, registry.commands.flatMap((g) => g.commands).filter((c) => c.quickLink).map((c) => [c.id, c.quickLink])]).toEqual(["What should we build?", [["code.project.add", "Add a project folder"]]]);

    const rows = registry.settings[0].pages[0].rows;
    expect(rows.map((r) => r.title)).toEqual(["Worktree policy", "Base branch", "Default access", "Review scope", "Push after commit"]);
    expect(rows[0].control).toMatchObject({ kind: "segmented", key: "code.worktree" });
    expect(rows[1].control).toMatchObject({ kind: "text", key: "code.base", default: "", placeholder: "Auto — current branch" });
    expect(PERMISSION_MODES.filter((m) => m.elevated).map((m) => m.id)).toEqual(["full_access"]);
  });

  it("places modes and configures project/base/worktree strip picks", () => {
    const modes = { interaction: "default", permission: "full_access" };
    const foot = modesAt(registry, "foot", modes);
    expect([modesAt(registry, "segmented", modes).map((m) => [m.key, m.options.map((o) => o.label)]), foot.map((m) => [m.key, m.label])]).toEqual([[["interaction", ["Build", "Plan"]]], [["permission", "Access"]]]);
    expect(currentOption(foot[0], modes)).toMatchObject({ label: "Full access", elevated: true });
    expect([modesAt(registry, "menu", modes), modesAt(registry, "foot", {}), stripModes(registry).map((m) => m.key)]).toEqual([[], [], ["interaction", "permission"]]);

    const picks = registry.contextStrip.filter((c): c is StripPick => c.kind === "pick");
    const [project, base, tree] = ["project", "base", "tree"].map((k) => picks.find((c) => c.key === k)!);
    const withProject = { state: STATE, values: { project: "/code/helyx" }, pref };
    expect([tree.within, optionsOf(base, withProject).map((o) => o.label), optionsOf(tree, withProject).map((o) => o.label), base.off!(withProject)]).toEqual(["base", ["Current branch", "main", "release/0.9"], ["New worktree", "Main checkout"], null]);

    const noProject = { state: STATE, values: { project: "" }, pref };
    expect(optionsOf(project, noProject).map((o) => [o.value, o.label])).toEqual([["/code/helyx", "helyx"], ["", "No project"]]);
    expect(base.off!(noProject)).toMatch(/Git folder/);
    const req = applyStrip(registry, { ...noProject, values: { project: "", base: "", tree: "worktree" } }, REQUEST);
    expect([req.cwd, req.extra]).toEqual([undefined, undefined]);
  });

  it("derives row facets, thread facts, turn facts, and command visibility", () => {
    const facetCases: [string, (typeof THREADS)[number], typeof STATE, typeof pref, string[]][] = [
      ["default worktree hides worktree tag", THREADS[0], STATE, pref, ["wt/race"]],
      ["default worktree shows main checkout", THREADS[1], STATE, pref, ["release/0.9", "main checkout"]],
      ["checkout policy shows worktree tag", THREADS[0], STATE, prefWith({ "code.worktree": "checkout" }), ["wt/race", "worktree"]],
    ];
    for (const [label, t, s, p, expected] of facetCases) expect(rowFacets(registry, t, { state: s, pref: p }).map((f) => f.value), label).toEqual(expected);

    seedWorktrees([{ path: "/code/helyx/.worktrees/race", branch: "wt/race", head: "a1", dirty: 3, ahead: 0, behind: 0 }]);
    expect(rowFacets(registry, THREADS[0], { state: STATE, pref }).map((f) => f.value), "dirty count shown on row").toEqual(["wt/race", "3 changed"]);
    expect([threadFacts(registry, THREADS[0], STATE).map((f) => f.key), threadFacts(registry, THREADS[0], STATE).map((f) => f.value), threadFacts(registry, thread({ session: "none" }), STATE)]).toEqual([["project", "branch", "checkout"], ["helyx", "wt/race", "worktree"], []]);

    const api = { state: STATE, pref } as unknown as ShellApi;
    expect([turnFacts(registry, turns[0], api), turnFacts(registry, turns[1], api)]).toEqual([[{ id: "changes", text: "2 files changed", arg: { scope: "turn", turn: "u1" } }], []]);
    const ids = (extra: Partial<ShellApi>) => visibleCommands({ name: "Helyx", commands: [] }, registry, { state: STATE, pref, turns: [], view: null, ...extra } as ShellApi).flatMap((g) => g.commands.map((c) => c.id));
    expect([ids({ thread: null }), ids({ thread: THREADS[0], turns })]).toEqual([["code.thread.worktree", "code.project.add"], ["code.thread.worktree", "code.project.add", "code.changes", "code.runs", "code.folder.reveal", "code.branch.copy"]]);
  });

  it("initializes strip defaults and folds strip selections into start requests", () => {
    expect(initialStripValues(registry, { state: STATE, pref })).toEqual({ project: "/code/helyx", base: "main", tree: "worktree", interaction: "default", permission: "auto_accept_edits" });
    const autoPref = prefWith({ "code.base": "" });
    const autoValues = initialStripValues(registry, { state: STATE, pref: autoPref });
    expect(autoValues.base).toBe("");

    const stripCases: [string, Record<string, string>, typeof pref, Partial<StartRequest>][] = [
      ["worktree + base + modes", { project: "/code/helyx", base: " release/0.9 ", tree: "worktree", interaction: "plan", permission: "supervised" }, pref, { cwd: "/code/helyx", extra: { worktree: { branch: expect.stringMatching(/^thread-\d+$/), base: "release/0.9" } }, modes: { interaction: "plan", permission: "supervised" } }],
      ["main checkout omits worktree", { project: "/code/helyx", base: "release/0.9", tree: "checkout", interaction: "plan", permission: "supervised" }, pref, { cwd: "/code/helyx", modes: { interaction: "plan", permission: "supervised" } }],
      ["missing folder starts without cwd", { project: "/gone", tree: "worktree", permission: "auto" }, pref, { modes: { permission: "auto" } }],
      ["empty code.base omits base and includes branch", autoValues, autoPref, { cwd: "/code/helyx", extra: { worktree: { branch: expect.stringMatching(/^thread-\d+$/) } }, modes: { interaction: "default", permission: "auto_accept_edits" } }],
    ];
    for (const [label, values, p, expected] of stripCases) expect(applyStrip(registry, { state: STATE, values, pref: p }, REQUEST), label).toEqual({ ...REQUEST, ...expected });
  });
});

describe("the Workspace helpers", () => {
  it("resolves workspace facts, base branches, diffs, and commit messages", () => {
    expect([workspaceOf(STATE, THREADS[0])?.branch, workspaceOf(STATE, null), baseBranches(STATE, "/code/helyx", "main"), baseBranches(STATE, "/other", "main")]).toEqual(["wt/race", null, ["main", "release/0.9"], ["main"]]);
    const files = turnFiles(turns[0]);
    expect(files.map((f) => [f.path, f.added, f.removed, f.hunks.length])).toEqual([["lib/helyx/session.ex", 6, 1, 2], ["test/helyx/session_test.exs", 5, 0, 1]]);
    expect([totals(files), filesChanged(1), filesChanged(3)]).toEqual([{ added: 11, removed: 1 }, "1 file changed", "3 files changed"]);
    const parsed = filesOfDiffText("diff --git a/new.ex b/new.ex\n--- /dev/null\n+++ b/new.ex\n@@ -0,0 +1,1 @@\n+hello\ndiff --git a/old.ex b/old.ex\n--- a/old.ex\n+++ b/old.ex\n@@ -1,1 +1,1 @@\n-a\n+b\n");
    expect(parsed.map((f) => [f.path, f.status])).toEqual([["new.ex", "added"], ["old.ex", "modified"]]);
    const commits: [string, { path: string }[], string][] = [
      ["lib files", [{ path: "lib/helyx/session.ex" }, { path: "lib/helyx/checkpoint.ex" }], "feat(helyx): update session.ex, checkpoint.ex"],
      ["test file", [{ path: "test/helyx/a_test.exs" }], "test(helyx): update a_test.exs"],
      ["docs file", [{ path: "README.md" }], "docs: update README.md"], ["empty", [], ""],
    ];
    for (const [label, list, expected] of commits) expect(draftCommitMessage(list), label).toBe(expected);
  });

  it("extracts plans, command runs, and read file contents from turns", () => {
    expect([planOf(turns, false)?.map((s) => s.state), planOf(turns, true)?.map((s) => s.state), planOf(foldTurns([user("u", "x")], NONE, false), false)]).toEqual([["done", "open", "open"], ["done", "current", "open"], null]);
    const runs = runsOf(turns);
    expect([runs.map(commandOf), runLog(runs)]).toEqual([["mix test"], "$ mix test\n3 tests, 0 failures"]);
    expect(fileTextOf(turns, "lib/helyx/session.ex")).toContain("defmodule Helyx.Session");
    expect(fileTextOf(turns, "session.ex")).toContain("defmodule Helyx.Session");
    expect(fileTextOf(turns, "lib/helyx/other.ex")).toBeNull();
  });
});
