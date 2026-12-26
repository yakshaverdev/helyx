// Helyx Code rendered in the desktop shell: sidebar projects & facets,
// target strip, Inspector rail, stage, and Code settings page.

import { renderToStaticMarkup as render } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { sidebarSections } from "../../../../../clients/desktop/src/lib/attention";
import { createMockBridge } from "../../../../../clients/desktop/src/lib/mock";
import { modelCatalog, providerEntries } from "../../../../../clients/desktop/src/lib/models";
import type { DesktopState, Provider, Thread } from "../../../../../clients/desktop/src/lib/types";
import { contextUse } from "../../../../../clients/desktop/src/lib/usage";
import { ModeTrigger, TargetStrip } from "../../../../../clients/desktop/src/shell/ContextStrip";
import { InspectorRail, type InspectorRow } from "../../../../../clients/desktop/src/shell/Inspector";
import { ModelPicker } from "../../../../../clients/desktop/src/shell/ModelPicker";
import { createRegistry, modesAt, prefDefaults, rowFacets, threadFacts, type Product, type Registry } from "../../../../../clients/desktop/src/shell/regions";
import type { ServerChoice } from "../../../../../clients/desktop/src/shell/ServerMenu";
import { Settings, matchPages } from "../../../../../clients/desktop/src/shell/Settings";
import { shellSettings } from "../../../../../clients/desktop/src/shell/settingsPages";
import { Frame } from "../../../../../clients/desktop/src/shell/Shell";
import { Sidebar } from "../../../../../clients/desktop/src/shell/Sidebar";
import { ThemePreviews } from "../../../../../clients/desktop/src/shell/ThemePreviews";
import { keys } from "../../../../../clients/desktop/src/shell/ui";
import { NOW, state, thread, view } from "../../../../../clients/desktop/src/__tests__/fixtures";
import { codingAgent } from "../index";
import { clearWorktreeCache, seedWorktrees } from "../workspace";

const BARE = createRegistry([]);
const CODE = createRegistry([codingAgent]);
const PREFS: Record<string, unknown> = { "code.worktree": "worktree", "code.permission": "auto_accept_edits", "code.base": "" };
const pref = <T,>(key: string) => PREFS[key] as T;
const noop = () => {};

const PROJECTS = [{ id: "/code/helyx", name: "helyx" }, { id: "/code/ledger-api", name: "ledger-api" }];
const THREADS = [
  thread({ session: "ask", title: "Fix the race", project: "/code/helyx", cwd: "/code/helyx/.worktrees/race", status: "waiting" }),
  thread({ session: "wt", title: "Wire checkpoints", project: "/code/helyx", cwd: "/code/helyx/.worktrees/checkpoints", status: "running" }),
  thread({ session: "main", title: "Callback retries", project: "/code/ledger-api", cwd: "/code/ledger-api", inbox: { unread: true } }),
];
const SEED_WORKTREES = [
  { path: "/code/helyx", branch: "main", head: "a0", dirty: 0, ahead: 0, behind: 0 },
  { path: "/code/helyx/.worktrees/race", branch: "wt/race", head: "a1", dirty: 0, ahead: 0, behind: 0 },
  { path: "/code/helyx/.worktrees/checkpoints", branch: "wt/checkpoints", head: "a2", dirty: 2, ahead: 0, behind: 0 },
  { path: "/code/ledger-api", branch: "main", head: "b1", dirty: 0, ahead: 0, behind: 0 },
];
const STATE = state({
  projects: PROJECTS,
  folders: { "/code/helyx": "/code/helyx", "/code/ledger-api": "/code/ledger-api" },
  threads: THREADS,
});

const KESTREL: Provider = {
  id: "kestrel", name: "Kestrel", harness: true, available: true, billing: "Subscription", models: ["large-4", "small-4"],
  model_info: { "large-4": { name: "Kestrel Large 4", context_window: 400_000, efforts: ["Low", "Medium", "High"] }, "small-4": { name: "Kestrel Small 4" } },
};
const OPENAI: Provider = { id: "openai", name: "OpenAI", harness: false, available: true, models: ["gpt-5.1", "gpt-5.1-codex", "gpt-4.1", "gpt-4o"], model_info: { "gpt-5.1": { efforts: ["Low", "High"] } } };
const PROVIDERS = [OPENAI, KESTREL];
const CATALOG = modelCatalog(PROVIDERS);
const ENTRIES = providerEntries(PROVIDERS);
const model = (ref: string) => CATALOG.find((m) => m.ref === ref)!;

const LOCAL: ServerChoice = { active: { kind: "local" }, paired: [], status: { kind: "connected", remote: null }, onSelect: noop, onPair: noop };
const REMOTE: ServerChoice = { ...LOCAL, active: { kind: "paired", name: "terminator-silver", address: "100.64.0.7:4000" }, paired: [{ name: "terminator-silver", address: "100.64.0.7:4000" }] };

const text = (html: string) => html.replace(/^[^<>]*>/, "").replace(/<[^>]*$/, "").replace(/<[^>]+>/g, "");
const count = (html: string, pattern: RegExp) => html.match(pattern)?.length ?? 0;
const captures = (html: string, pattern: RegExp) => [...html.matchAll(pattern)].map((m) => m[1]);
const hasAll = (html: string, parts: string[], label = "") => { for (const p of parts) expect(html, label ? `${label}: ${p}` : p).toContain(p); };
const lacksAll = (html: string, parts: string[], label = "") => { for (const p of parts) expect(html, label ? `${label}: !${p}` : `!${p}`).not.toContain(p); };
const between = (html: string, start: string, end?: string) => {
  const i = html.indexOf(start);
  expect(i, `missing ${start}`).toBeGreaterThanOrEqual(0);
  if (end === undefined) return html.slice(i);
  const j = html.indexOf(end, i + start.length);
  expect(j, `missing ${end} after ${start}`).toBeGreaterThanOrEqual(0);
  return html.slice(i, j);
};
const inOrder = (html: string, parts: string[]) => {
  const at = parts.map((p) => html.indexOf(p));
  expect(at, parts.join(" < ")).not.toContain(-1);
  expect(at).toEqual([...at].sort((a, b) => a - b));
};

const sidebar = (registry: Registry, over: { threads?: Thread[]; projects?: typeof PROJECTS; server?: ServerChoice } = {}) => render(
  <Sidebar sections={sidebarSections(over.threads ?? THREADS, over.projects ?? PROJECTS, NOW)} selected="wt" now={NOW} onSelect={noop} onMark={noop} onNew={noop} onSearch={noop} scheduled={{ count: null, open: noop }} onNewIn={noop} facetsOf={(t) => rowFacets(registry, t, { state: STATE, pref })} groupSection={registry.threadGroups} onCommand={noop} views={[]} openView={null} onView={noop} server={over.server ?? LOCAL} onSettings={noop} />,
);
const strip = (registry: Registry, over: { values?: Record<string, string> | null; modes?: Record<string, string>; facts?: Thread; meter?: string; server?: ServerChoice } = {}) => {
  const values = over.values === undefined ? {} : over.values;
  return render(<TargetStrip registry={registry} server={over.server ?? LOCAL} picking={values ? { ctx: { state: STATE, values, pref }, set: noop, run: noop } : null} facts={over.facts ? threadFacts(registry, over.facts, STATE) : []} modes={over.modes ?? {}} onMode={noop} meter={over.meter} />);
};
const settingsInput: Parameters<typeof shellSettings>[0] = { state: STATE, catalog: CATALOG, products: [], commands: [], preview: false, notifications: true, version: "0.1.0", copy: noop, reveal: noop };
const settings = (registry: Registry, page: string, prefs: Record<string, unknown> = {}) => {
  const groups = shellSettings({ ...settingsInput, products: registry.settings, commands: registry.commands });
  const defaults = prefDefaults(groups as Parameters<typeof prefDefaults>[0]);
  const read = <T,>(key: string) => (key in prefs ? prefs[key] : defaults[key]) as T;
  return render(<Settings name="Helyx Code" version="0.1.0" groups={groups} page={page} setPage={noop} api={{ state: STATE, pref: read, setPref: noop, run: noop }} extras={{ usage: <p>USAGE PANEL</p> }} slots={{ themePreviews: <ThemePreviews theme={read<string>("appearance.theme")} onPick={noop} /> }} onClose={noop} />);
};
const frame = (products: Product[], snapshot: DesktopState, hash = "", matching: string[] = []) => {
  vi.stubGlobal("window", { matchMedia: (query: string) => ({ matches: matching.includes(query), addEventListener: noop, removeEventListener: noop }), location: { hash } });
  return render(<Frame bridge={createMockBridge()} products={products} state={snapshot} receivedAt={NOW * 1000} menu={{ current: noop }} onState={noop} />);
};

beforeEach(() => {
  clearWorktreeCache();
  seedWorktrees(SEED_WORKTREES);
});
afterEach(() => {
  vi.unstubAllGlobals();
  clearWorktreeCache();
});

describe("Helyx Code in the desktop shell", () => {
  it("grounds sidebar nav, Projects controls, empty-project hint, facets, and server pill", () => {
    const html = sidebar(CODE);
    inOrder(html, ['class="new-btn"', 'class="sb-nav"', "Search", "Scheduled", 'class="sb-list', "Projects", "helyx", "ledger-api", 'class="sb-foot"', 'class="srv"', 'aria-label="Settings"']);
    expect(text(between(html, 'class="sb-nav"', 'class="sb-list')).replace(keys("⌘K"), "")).toBe("SearchScheduled");
    expect(html).toContain(`title="Settings  ${keys("⌘,")}"`);
    expect(html).not.toMatch(/plugin|skill/i);
    hasAll(between(html, 'class="sb-label"', 'class="grp-wrap"'), ['aria-label="Activity filter"', 'aria-pressed="false"', 'aria-label="Add project"']);
    expect(html).not.toContain("add-proj");
    const empty = sidebar(CODE, { threads: [], projects: [] });
    inOrder(empty, ["Projects", 'class="add-proj"', 'class="sb-hint"', "Open a folder to start a thread."]);
    expect(sidebar(CODE, { threads: [thread({ session: "free" })], projects: [] })).toContain("No project");

    expect([count(html, /class="row[ "]/g), count(html, /class="sub"/g), count(html, /class="plogo/g)]).toEqual([3, 3, 3]);
    hasAll(html, ['<span class="st you">Waiting</span>', '<span class="st agent">Running</span>', '<span class="st ">Done</span>', 'class="row unread"', 'aria-current="true"', "main checkout"]);
    inOrder(between(html, "Wire checkpoints", "Callback retries"), ['class="plogo', 'class="facet mono"', "wt/checkpoints", "2 changed"]);
    expect(sidebar(BARE)).not.toContain("wt/checkpoints");

    const pill = between(sidebar(CODE, { server: REMOTE }), 'class="srv"');
    expect(text(pill)).toBe("terminator-silverConnected · 100.64.0.7:4000");
    hasAll(sidebar(CODE, { server: { ...REMOTE, status: { kind: "reconnecting" } } }), ['class="sdot off"', "Reconnecting"]);
  });

  it("renders model popover access foot and target strip picks/facts", () => {
    const [access] = modesAt(CODE, "foot", { permission: "auto_accept_edits" });
    const foot = (permission: string) =>
      between(
        render(<ModelPicker catalog={CATALOG} providers={ENTRIES} memory={{ pinned: [] }} current={model("openai/gpt-5.1")} effort="High" onPick={noop} onEffort={noop} onPin={noop} onProviders={noop} onClose={noop} foot={<ModeTrigger item={access} modes={{ permission }} onMode={noop} className="perm" />} />),
        'class="mp-foot"',
      );
    inOrder(foot("auto_accept_edits"), ['class="mp-hint"', 'class="perm "', "Accept edits"]);
    expect(foot("full_access")).toContain('class="perm elev"');

    const values = { project: "/code/helyx", base: "", tree: "worktree" };
    const modes = { permission: "auto_accept_edits", interaction: "default" };
    const html = strip(CODE, { values, modes });
    expect([text(html), count(html, /class="tchip/g)]).toEqual(["Runs onLocalhelyxCurrent branch· New worktreeBuildPlan", 3]);
    hasAll(html, ['aria-label="Start from: Current branch, Work in: New worktree"', '<div class="seg" role="group" aria-label="Mode"']);
    const noProj = strip(CODE, { values: { ...values, project: "" }, modes });
    expect(noProj).toMatch(/<button type="button" class="tchip"[^>]*title="Choose a Git folder[^"]*" disabled=""/);

    const inThread = strip(CODE, { values: null, modes, facts: THREADS[1], meter: "38% of 400k" });
    expect([text(inThread), count(inThread, /class="tfact/g), count(inThread, /<button/g)]).toEqual(["Localhelyxwt/checkpointsworktree38% of 400kBuildPlan", 4, 2]);
    lacksAll(strip(CODE, { values: null, modes: {} }), ["<button", 'class="seg"']);
  });

  it("docks Server, coding inspector cards, and Usage in order", () => {
    const card = (id: string) => CODE.inspector.find((c) => c.id === id)!;
    const rows: InspectorRow[] = [
      { contribution: card("workspace"), summary: { card: { kind: "facts", facts: [{ label: "Project", value: "helyx" }, { label: "Branch", value: "wt/checkpoints", mono: true }] } } },
      { contribution: card("changes"), summary: { added: 14, removed: 3, card: { kind: "files", files: [{ path: "lib/a.ex", added: 10, removed: 3 }, { path: "lib/b.ex", added: 4, removed: 0 }], more: 2, action: "Review changes" } } },
      { contribution: card("plan"), summary: { text: "1 of 3", card: { kind: "steps", items: [{ text: "Read", state: "done" }, { text: "Change", state: "current" }, { text: "Test", state: "open" }] } } },
      { contribution: card("runs"), summary: { live: true, text: "2 runs", card: { kind: "lines", lines: [{ text: "mix test", mono: true, state: "Failed" }, { text: "mix format", mono: true, live: true }] } } },
    ];
    const html = render(<InspectorRail rows={rows} server={REMOTE} context={contextUse({ context_tokens: 152_000, context_window: 400_000 })} onOpen={noop} onUsage={noop} />);
    expect(captures(html, /<section class="card" aria-label="([^"]+)"/g)).toEqual(["Server", "Workspace", "Changes", "Plan", "Runs", "Usage"]);
    hasAll(between(html, 'aria-label="Changes"', "</section>"), ['<button type="button" class="card-h">', "and 2 more", 'class="btn quiet sm">Review changes</button>']);
  });

  it("renders coding stage hero, open thread with inspector, and Code settings page", () => {
    const EMPTY = state({ providers: [KESTREL] });
    const OPEN = state({
      providers: [KESTREL],
      projects: PROJECTS,
      folders: { "/code/helyx": "/code/helyx", "/code/ledger-api": "/code/ledger-api" },
      threads: THREADS,
      followed: view([], { session: "wt", usage: { context_tokens: 152_000, context_window: 400_000 }, modes: { interaction: "plan", permission: "full_access" }, effort: "High" }),
    });

    const empty = frame([codingAgent], EMPTY);
    const stage = between(empty, '<main class="stage">', "</main>");
    inOrder(stage, ['<div class="hero">', "<h1>What should we build?</h1>", 'class="composer  tall"', 'class="quick"']);
    expect(text(between(stage, 'class="quick"'))).toBe("Add a project folderPair a remote serverSchedule a recurring task");
    inOrder(frame([codingAgent], EMPTY, "#open=model"), ['class="composer  tall"', 'class="pop mp fresh"', 'class="mp-foot"', 'aria-label="Access: Accept edits"', 'class="c-target"']);

    const wide = frame([codingAgent], OPEN, "#thread=wt");
    inOrder(between(wide, '<main class="stage">', "</main>"), ['class="transcript scroll"', '<div class="dock">', 'class="composer  "', 'class="c-target"', "wt/checkpoints", "38% of 400k", '<button type="button" aria-pressed="true">Plan</button>']);
    hasAll(wide, ['data-right="1"', "Context 38% of 400k"]);
    expect(frame([codingAgent], OPEN, "#thread=wt", ["(max-width: 1100px)"])).toContain('data-right="0"');

    const html = settings(CODE, "code");
    inOrder(html, ["<h2>Code</h2>", "Worktree policy", "Base branch", 'placeholder="Auto — current branch"', "Default access", "Review scope"]);
    const groups = shellSettings({ ...settingsInput, products: CODE.settings, commands: CODE.commands });
    expect(groups.map((g) => g.name)).toEqual(["Workspace", "App", "Products", "Connections"]);
    expect(matchPages(shellSettings({ ...settingsInput, products: CODE.settings }), "worktree").map((g) => [g.name, g.pages.map((p) => p.id)])).toEqual([["Products", ["code"]]]);
    const codeDesktop = groups.flatMap((g) => g.pages).find((p) => p.id === "desktop")!.rows;
    expect(codeDesktop.find((r) => r.title === "Add project")).toMatchObject({ sentence: "A command of Helyx Code.", control: { kind: "key", keys: "⌘O" } });
  });
});
