import { describe, expect, it } from "vitest";
import { foldTurns } from "../lib/turns";
import type { StartRequest } from "../lib/types";
import { codingAgent, PERMISSION_MODES } from "../products/coding_agent";
import { baseBranches, commandOf, draftCommitMessage, fileTextOf, filesChanged, filesOfDiffText, planOf, runLog, runsOf, totals, turnFiles, workspaceOf } from "../products/coding_agent/workspace";
import { applyStrip, createRegistry, currentOption, initialStripValues, modesAt, optionsOf, rowFacets, stripModes, threadFacts, turnFacts, visibleCommands, type ShellApi, type StripPick } from "../shell/regions";
import { call, diffBlock, result, state, text, thread, user } from "./fixtures";

const registry = createRegistry([codingAgent]);
const PREFS: Record<string, unknown> = { "code.worktree": "worktree", "code.permission": "auto_accept_edits", "code.base": "main", "code.reviewScope": "turn" };
const pref = <T,>(key: string) => PREFS[key] as T;
const NONE = new Set<string>();
const REQUEST: StartRequest = { prompt: "Fix the race", model: "kestrel/large-4", effort: null };

const THREADS = [thread({ session: "wt", project: "/code/helyx" }), thread({ session: "main", project: "/code/helyx" })];
const STATE = state({ projects: [{ id: "/code/helyx", name: "helyx" }], threads: THREADS }, { wt: { worktree: true, branch: "wt/race", cwd: "/code/helyx/.worktrees/race" }, main: { worktree: false, branch: "release/0.9" } });

const MESSAGES = [
  user("u1", "Fix it"),
  call("a1", "read", { path: "lib/helyx/session.ex" }),
  result("r1", "a1-c", "read", "defmodule Helyx.Session do\n  def start, do: :ok\nend"),
  call("a2", "edit", { path: "lib/helyx/session.ex" }),
  result("r2", "a2-c", "edit", "Edited", [diffBlock("lib/helyx/session.ex", 4, 1), { kind: "plan", text: "plan", steps: [{ text: "Read", done: true }, { text: "Change", done: false }, { text: "Test", done: false }] }]),
  call("a3", "edit", { path: "lib/helyx/session.ex" }),
  result("r3", "a3-c", "edit", "Edited", [diffBlock("lib/helyx/session.ex", 2, 0)]),
  call("a4", "write", { path: "test/helyx/session_test.exs" }),
  result("r4", "a4-c", "write", "Wrote", [diffBlock("test/helyx/session_test.exs", 5, 0)]),
  call("a5", "bash", { command: "mix test" }),
  result("r5", "a5-c", "bash", "3 tests, 0 failures"),
  text("a6", "Done."),
  user("u2", "Thanks. What is next?"),
  text("a7", "Nothing."),
];
const turns = foldTurns(MESSAGES, NONE, false);

describe("the contributions of Helyx Code", () => {
  it("fills five regions and has one settings group with its name", () => {
    expect(registry.stageView).toEqual([]);
    expect(registry.threadFacets.map((f) => f.key)).toEqual(["project", "branch", "checkout", "dirty"]);
    expect(registry.contextStrip.map((c) => `${c.kind}:${c.key}`)).toEqual(["pick:project", "pick:base", "pick:tree", "mode:interaction", "mode:permission"]);
    expect(registry.inspector.map((c) => c.id)).toEqual(["workspace", "changes", "plan", "runs", "subagents", "file"]);
    expect(registry.settings.map((g) => g.name)).toEqual(["Helyx Code"]);
    expect(registry.settings[0].pages.map((p) => [p.id, p.name, p.icon])).toEqual([["code", "Code", "code"]]);
  });

  it("names the `Projects` head of the sidebar and the heading of the new-thread stage", () => {
    expect(registry.threadGroups).toEqual({ label: "Projects", add: { label: "Add project", hint: "Open a folder to start a thread.", command: "code.project.add" } });
    expect(registry.heading).toBe("What should we build?");
    const links = registry.commands.flatMap((g) => g.commands).filter((c) => c.quickLink);
    expect(links.map((c) => [c.id, c.quickLink])).toEqual([["code.project.add", "Add a project folder"]]);
  });

  it("has one `Code` settings page with the worktree policy and an automatic base branch", () => {
    const rows = registry.settings[0].pages[0].rows;
    expect(rows.map((r) => r.title)).toEqual(["Worktree policy", "Base branch", "Default access", "Review scope", "Push after commit"]);
    expect(rows[0].control).toMatchObject({ kind: "segmented", key: "code.worktree" });
    expect(rows[1].control).toMatchObject({ kind: "text", key: "code.base", default: "", placeholder: "Auto — current branch" });
  });

  it("puts Build and Plan in the target strip, and the access selector in the foot of the model popover", () => {
    const modes = { interaction: "default", permission: "full_access" };
    const segmented = modesAt(registry, "segmented", modes);
    expect(segmented.map((m) => [m.key, m.options.map((o) => o.label)])).toEqual([["interaction", ["Build", "Plan"]]]);
    const foot = modesAt(registry, "foot", modes);
    expect(foot.map((m) => [m.key, m.label])).toEqual([["permission", "Access"]]);
    expect(currentOption(foot[0], modes)).toMatchObject({ label: "Full access", elevated: true });
    expect(modesAt(registry, "menu", modes)).toEqual([]);
    expect(modesAt(registry, "foot", {})).toEqual([]);
    expect(stripModes(registry).map((m) => m.key)).toEqual(["interaction", "permission"]);
  });

  it("shows the branch and the worktree as one chip, with `Current branch` as the default", () => {
    const picks = registry.contextStrip.filter((c): c is StripPick => c.kind === "pick");
    const base = picks.find((c) => c.key === "base")!;
    const tree = picks.find((c) => c.key === "tree")!;
    expect(tree.within).toBe("base");
    const ctx = { state: STATE, values: { project: "/code/helyx" }, pref };
    expect(optionsOf(base, ctx).map((o) => o.label)).toEqual(["Current branch", "main", "release/0.9"]);
    expect(optionsOf(tree, ctx).map((o) => o.label)).toEqual(["New worktree", "Main checkout"]);
    expect(base.off!(ctx)).toBeNull();
  });

  it("offers `No project`, and turns the branch chip off with the reason", () => {
    const picks = registry.contextStrip.filter((c): c is StripPick => c.kind === "pick");
    const ctx = { state: STATE, values: { project: "" }, pref };
    expect(optionsOf(picks[0], ctx).map((o) => [o.value, o.label])).toEqual([["/code/helyx", "helyx"], ["", "No project"]]);
    expect(picks.find((c) => c.key === "base")!.off!(ctx)).toMatch(/Git folder/);
    const request = applyStrip(registry, { ...ctx, values: { project: "", base: "", tree: "worktree" } }, REQUEST);
    expect(request.cwd).toBeUndefined();
    expect(request.worktree).toBeUndefined();
  });

  it("has no file tree, no checkpoint tab, and no junk page", () => {
    expect(registry.inspector.map((c) => c.label)).not.toEqual(expect.arrayContaining(["Files", "Checkpoints"]));
    expect(registry.settings[0].pages.map((p) => p.name)).not.toEqual(expect.arrayContaining(["More", "Advanced", "Other"]));
  });

  it("marks one permission mode as elevated", () => {
    expect(PERMISSION_MODES.filter((m) => m.elevated).map((m) => m.id)).toEqual(["full_access"]);
  });

  it("shows the branch on each row, and the checkout only when it differs from the default of the group", () => {
    const api = { state: STATE, pref };
    expect(rowFacets(registry, THREADS[0], api).map((f) => f.value)).toEqual(["wt/race"]);
    expect(rowFacets(registry, THREADS[1], api).map((f) => f.value)).toEqual(["release/0.9", "main checkout"]);
    const checkoutDefault = { state: STATE, pref: <T,>(key: string) => (key === "code.worktree" ? "checkout" : PREFS[key]) as T };
    expect(rowFacets(registry, THREADS[0], checkoutDefault).map((f) => f.value)).toEqual(["wt/race", "worktree"]);
  });

  it("shows the count of changed files on a row only, and only when files changed", () => {
    const dirty = state({ projects: STATE.projects, threads: THREADS }, { wt: { worktree: true, branch: "wt/race", dirty: 3 } });
    expect(rowFacets(registry, THREADS[0], { state: dirty, pref }).map((f) => f.value)).toEqual(["wt/race", "3 changed"]);
    expect(threadFacts(registry, THREADS[0], dirty).map((f) => f.key)).toEqual(["project", "branch", "checkout"]);
  });

  it("gives the project, the branch, and the checkout to the target strip of a thread", () => {
    expect(threadFacts(registry, THREADS[0], STATE).map((f) => f.value)).toEqual(["helyx", "wt/race", "worktree"]);
    expect(threadFacts(registry, thread({ session: "none" }), STATE)).toEqual([]);
  });

  it("starts a new thread from the project of `helyx code [dir]` with the default modes", () => {
    expect(initialStripValues(registry, { state: STATE, pref })).toEqual({ project: "/code/helyx", base: "main", tree: "worktree", interaction: "default", permission: "auto_accept_edits" });
  });

  it("folds the strip into the start request: folder, worktree, base, and modes", () => {
    const values = { project: "/code/helyx", base: "release/0.9", tree: "worktree", interaction: "plan", permission: "supervised" };
    expect(applyStrip(registry, { state: STATE, values, pref }, REQUEST)).toEqual({ ...REQUEST, cwd: "/code/helyx", worktree: { base: "release/0.9" }, modes: { interaction: "plan", permission: "supervised" } });
    const checkout = applyStrip(registry, { state: STATE, values: { ...values, tree: "checkout" }, pref }, REQUEST);
    expect(checkout.worktree).toBeUndefined();
  });

  it("still starts a thread when no project has a folder", () => {
    const request = applyStrip(registry, { state: STATE, values: { project: "/gone", tree: "worktree", permission: "auto" }, pref }, REQUEST);
    expect(request.cwd).toBeUndefined();
    expect(request.worktree).toBeUndefined();
    expect(request.modes).toEqual({ permission: "auto" });
  });

  it("defaults base branch to auto (null) when code.base preference is empty", () => {
    const autoPref = <T,>(key: string): T => ({ ...PREFS, "code.base": "" })[key] as T;
    const values = initialStripValues(registry, { state: STATE, pref: autoPref });
    expect(values.base).toBe("");
    const request = applyStrip(registry, { state: STATE, values, pref: autoPref }, REQUEST);
    expect(request.worktree).toEqual({ base: null });
  });

  it("says what changed in a turn, and opens Changes on that turn", () => {
    const api = { state: STATE, pref } as unknown as ShellApi;
    expect(turnFacts(registry, turns[0], api)).toEqual([{ id: "changes", text: "2 files changed", arg: { scope: "turn", turn: "u1" } }]);
    expect(turnFacts(registry, turns[1], api)).toEqual([]);
  });

  it("shows its thread commands only for a thread with a folder", () => {
    const ids = (api: Partial<ShellApi>) => visibleCommands({ name: "Helyx", commands: [] }, registry, { state: STATE, pref, turns: [], view: null, ...api } as ShellApi).flatMap((g) => g.commands.map((c) => c.id));
    expect(ids({ thread: null })).toEqual(["code.thread.worktree", "code.project.add"]);
    expect(ids({ thread: THREADS[0], turns })).toEqual(["code.thread.worktree", "code.project.add", "code.changes", "code.runs", "code.folder.reveal", "code.branch.copy"]);
  });
});

describe("the Workspace helpers", () => {
  it("reads the facts of a thread", () => {
    expect(workspaceOf(STATE, THREADS[0])?.branch).toBe("wt/race");
    expect(workspaceOf(STATE, null)).toBeNull();
  });

  it("offers the default branch and the branch of each checkout as a base", () => {
    expect(baseBranches(STATE, "/code/helyx", "main")).toEqual(["main", "release/0.9"]);
    expect(baseBranches(STATE, "/other", "main")).toEqual(["main"]);
  });

  it("joins the diff blocks of a turn by file", () => {
    const files = turnFiles(turns[0]);
    expect(files.map((f) => [f.path, f.added, f.removed, f.hunks.length])).toEqual([
      ["lib/helyx/session.ex", 6, 1, 2],
      ["test/helyx/session_test.exs", 5, 0, 1],
    ]);
    expect(totals(files)).toEqual({ added: 11, removed: 1 });
    expect(filesChanged(1)).toBe("1 file changed");
    expect(filesChanged(3)).toBe("3 files changed");
  });

  it("reads the status of a file from a diff", () => {
    const files = filesOfDiffText("diff --git a/new.ex b/new.ex\n--- /dev/null\n+++ b/new.ex\n@@ -0,0 +1,1 @@\n+hello\ndiff --git a/old.ex b/old.ex\n--- a/old.ex\n+++ b/old.ex\n@@ -1,1 +1,1 @@\n-a\n+b\n");
    expect(files.map((f) => [f.path, f.status])).toEqual([
      ["new.ex", "added"],
      ["old.ex", "modified"],
    ]);
  });

  it("drafts a conventional commit message from the files", () => {
    expect(draftCommitMessage([{ path: "lib/helyx/session.ex" }, { path: "lib/helyx/checkpoint.ex" }])).toBe("feat(helyx): update session.ex, checkpoint.ex");
    expect(draftCommitMessage([{ path: "test/helyx/a_test.exs" }])).toBe("test(helyx): update a_test.exs");
    expect(draftCommitMessage([{ path: "README.md" }])).toBe("docs: update README.md");
    expect(draftCommitMessage([])).toBe("");
  });

  it("reads the plan of a thread: done steps, then the current step while a turn runs", () => {
    expect(planOf(turns, false)?.map((s) => s.state)).toEqual(["done", "open", "open"]);
    expect(planOf(turns, true)?.map((s) => s.state)).toEqual(["done", "current", "open"]);
    expect(planOf(foldTurns([user("u", "x")], NONE, false), false)).toBeNull();
  });

  it("lists the command runs with their output", () => {
    const runs = runsOf(turns);
    expect(runs.map(commandOf)).toEqual(["mix test"]);
    expect(runLog(runs)).toBe("$ mix test\n3 tests, 0 failures");
  });

  it("finds the text of a file that the agent read", () => {
    expect(fileTextOf(turns, "lib/helyx/session.ex")).toContain("defmodule Helyx.Session");
    expect(fileTextOf(turns, "session.ex")).toContain("defmodule Helyx.Session");
    expect(fileTextOf(turns, "lib/helyx/other.ex")).toBeNull();
  });
});
