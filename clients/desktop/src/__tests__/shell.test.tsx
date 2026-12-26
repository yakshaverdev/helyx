// The shell with zero contributions, and with Helyx Code, drawn to markup.

import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { renderToStaticMarkup as render } from "react-dom/server";
import { afterEach, describe, expect, it, vi } from "vitest";
import { codeFontStack, codeSize } from "../lib/appearance";
import { sidebarSections } from "../lib/attention";
import { createMockBridge } from "../lib/mock";
import { modelCatalog, pickerView, providerEntries, type ModelEntry } from "../lib/models";
import { noticesOf } from "../lib/notify";
import type { DesktopState, Provider, Thread } from "../lib/types";
import { contextUse, sessionUse, weekUse } from "../lib/usage";
import { codingAgent } from "../../../../apps/coding_agent/clients/desktop";
import { seedWorktrees } from "../../../../apps/coding_agent/clients/desktop/workspace";
import { BrandMark } from "../shell/BrandMark";
import { Composer } from "../shell/Composer";
import { ModeTrigger, TargetStrip } from "../shell/ContextStrip";
import { InspectorRail, type InspectorRow } from "../shell/Inspector";
import { ModelList, ModelPicker } from "../shell/ModelPicker";
import { ProviderIcon } from "../shell/providerIcons";
import { createRegistry, modesAt, prefDefaults, rowFacets, threadFacts, type Product, type Registry } from "../shell/regions";
import type { ServerChoice } from "../shell/ServerMenu";
import { Settings, matchPages } from "../shell/Settings";
import { shellSettings } from "../shell/settingsPages";
import { Frame } from "../shell/Shell";
import { Sidebar } from "../shell/Sidebar";
import { ThemePreviews } from "../shell/ThemePreviews";
import { Titlebar } from "../shell/Titlebar";
import { UiBlockView } from "../shell/Transcript";
import { Usage } from "../shell/Usage";
import { keys } from "../shell/ui";
import { NOW, state, thread, view } from "./fixtures";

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
seedWorktrees(SEED_WORKTREES);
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
const TESSERA: Provider = { id: "tessera", name: "Tessera", harness: true, available: true, limit: { text: "Limit reached", reached: true }, models: ["code-3"] };
const PROVIDERS = [OPENAI, KESTREL, TESSERA];
const CATALOG = modelCatalog(PROVIDERS);
const ENTRIES = providerEntries(PROVIDERS);
const model = (ref: string) => CATALOG.find((m) => m.ref === ref)!;

const LOCAL: ServerChoice = { active: { kind: "local" }, paired: [], status: { kind: "connected", remote: null }, onSelect: noop, onPair: noop };
const REMOTE: ServerChoice = { ...LOCAL, active: { kind: "paired", name: "terminator-silver", address: "100.64.0.7:4000" }, paired: [{ name: "terminator-silver", address: "100.64.0.7:4000" }] };
const TOKENS_CSS = readFileSync(join(__dirname, "..", "styles", "tokens.css"), "utf8");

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
const titlebar = (inspector: { open: boolean; toggle: () => void } | null, sidebarOpen = true) =>
  render(<Titlebar inset={false} place="helyx" title="Wire checkpoints" signal={null} sidebarOpen={sidebarOpen} onToggleSidebar={noop} onNewThread={noop} inspector={inspector} />);
const strip = (registry: Registry, over: { values?: Record<string, string> | null; modes?: Record<string, string>; facts?: Thread; meter?: string; server?: ServerChoice } = {}) => {
  const values = over.values === undefined ? {} : over.values;
  return render(<TargetStrip registry={registry} server={over.server ?? LOCAL} picking={values ? { ctx: { state: STATE, values, pref }, set: noop, run: noop } : null} facts={over.facts ? threadFacts(registry, over.facts, STATE) : []} modes={over.modes ?? {}} onMode={noop} meter={over.meter} />);
};
const picker = (over: Partial<Parameters<typeof ModelPicker>[0]> = {}) =>
  render(<ModelPicker catalog={CATALOG} providers={ENTRIES} memory={{ pinned: [] }} current={model("openai/gpt-5.1")} effort="High" onPick={noop} onEffort={noop} onPin={noop} onProviders={noop} onClose={noop} {...over} />);
const modelList = ({ tab = "openai", query = "", pinned = [], ...rest }: Partial<Parameters<typeof ModelList>[0]> & { tab?: string; query?: string; pinned?: string[] } = {}) => render(
  <ModelList view={pickerView({ catalog: CATALOG, providers: ENTRIES, memory: { pinned }, query, tab })} open={false} onToggle={noop} numbered={tab === "favorites" && !query} empty="Nothing here." current="openai/gpt-5.1" favorites={pinned} active={0} onActive={noop} onPick={noop} onPin={noop} {...rest} />,
);
const COMPOSER_DEFAULTS: Parameters<typeof Composer>[0] = {
  draft: "", setDraft: noop, cites: [], onCite: noop, onUncite: noop, onSubmit: noop, onStop: noop, running: false, placeholder: "Describe the work", sendKey: "enter",
  catalog: CATALOG, providers: ENTRIES, memory: { pinned: [] }, model: model("kestrel/large-4"), effort: "High", onModel: noop, onEffort: noop, onPin: noop, onProviders: noop,
  pickerOpen: false, setPickerOpen: noop, stashed: false, queued: 0, onSaveLargePaste: () => Promise.resolve(""), onAttach: noop, elevated: [],
};
const composer = (over: Partial<Parameters<typeof Composer>[0]> = {}) => render(<Composer {...COMPOSER_DEFAULTS} {...over} />);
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

afterEach(() => {
  vi.unstubAllGlobals();
  seedWorktrees(SEED_WORKTREES);
});

describe("the bare shell", () => {
  it("omits product chrome from target strip, inspector rail, titlebar, settings, and model popover foot", () => {
    const picking = strip(BARE);
    expect([count(picking, /<button/g), text(picking)]).toEqual([1, "Runs onLocal"]);
    const inThread = strip(BARE, { values: null });
    expect(inThread).not.toContain("<button");
    expect(text(inThread)).toBe("Local");
    expect(captures(render(<InspectorRail rows={[]} server={LOCAL} context={null} onOpen={noop} onUsage={noop} />), /<section class="card" aria-label="([^"]+)"/g)).toEqual(["Server", "Usage"]);
    expect(titlebar(null)).not.toContain("Inspector");
    const groups = shellSettings(settingsInput);
    expect(groups.map((g) => g.name)).toEqual(["Workspace", "App", "Connections"]);
    expect(groups.flatMap((g) => g.pages.map((p) => p.name))).toEqual(["Usage", "Scheduled", "Appearance", "Notifications", "Desktop app", "Providers", "Servers & Devices"]);
    expect(modesAt(BARE, "foot", { permission: "full_access" })).toEqual([]);
    expect(between(picker(), 'class="mp-foot"')).not.toContain("<button");
  });

  it("renders a flat sidebar list without product groups, empty labels, or ungrouped headers", () => {
    const html = sidebar(BARE);
    inOrder(html, ["New thread", "Search", "Scheduled", ">Threads<", "Fix the race", 'aria-label="Settings"']);
    expect(html).not.toMatch(/Projects|Add project|add-proj|class="facet/);
    const free = sidebar(BARE, { threads: [thread({ session: "free", title: "A free thread" })], projects: [] });
    expect(free).toContain("A free thread");
    expect(free).not.toMatch(/class="grp"|No project/);
    expect(sidebar(CODE, { threads: [thread({ session: "free" })], projects: [] })).toContain("No project");
    expect(sidebar(BARE, { threads: [], projects: [] })).not.toContain("sb-label");
  });
});

describe("the sidebar", () => {
  const html = sidebar(CODE);

  it("grounds nav, Projects controls, empty-project hint, and omits legacy chrome", () => {
    inOrder(html, ['class="new-btn"', 'class="sb-nav"', "Search", "Scheduled", 'class="sb-list', "Projects", "helyx", "ledger-api", 'class="sb-foot"', 'class="srv"', 'aria-label="Settings"']);
    expect(text(between(html, 'class="sb-nav"', 'class="sb-list')).replace(keys("⌘K"), "")).toBe("SearchScheduled");
    expect(html).toContain(`title="Settings  ${keys("⌘,")}"`);
    expect(html).not.toMatch(/plugin|skill/i);
    expect(html).not.toMatch(/Needs you|Inbox|Welcome|Recent/);
    hasAll(between(html, 'class="sb-label"', 'class="grp-wrap"'), ['aria-label="Activity filter"', 'aria-pressed="false"', 'aria-label="Add project"']);
    expect(html).not.toContain("add-proj");
    const empty = sidebar(CODE, { threads: [], projects: [] });
    inOrder(empty, ["Projects", 'class="add-proj"', 'class="sb-hint"', "Open a folder to start a thread."]);
    expect(text(between(empty, 'class="add-proj"', 'class="sb-hint"'))).toBe("Add project");
    expect(sidebar(CODE, { threads: [thread({ session: "free" })], projects: [] })).toContain('class="add-proj"');
  });

  it("renders two-line rows with statuses, provider logos, product facets, and conditional Snoozed/Settled links", () => {
    expect([count(html, /class="row[ "]/g), count(html, /class="sub"/g), count(html, /class="plogo/g)]).toEqual([3, 3, 3]);
    hasAll(html, ['<span class="st you">Waiting</span>', '<span class="st agent">Running</span>', '<span class="st ">Done</span>', 'class="row unread"', 'aria-current="true"', "main checkout"]);
    inOrder(between(html, "Wire checkpoints", "Callback retries"), ['class="plogo', 'class="facet mono"', "wt/checkpoints", "2 changed"]);
    expect(sidebar(BARE)).not.toContain("wt/checkpoints");
    expect(html).not.toContain("sb-links");
    const marked = sidebar(CODE, {
      threads: [...THREADS, thread({ session: "z", title: "Later", project: "/code/helyx", inbox: { snoozed_until: NOW + 3600 } }), thread({ session: "s", title: "Old", project: "/code/helyx", inbox: { state: "settled", settled_at: NOW - 5 } })],
    });
    inOrder(marked, ["ledger-api", 'class="sb-links"', "Snoozed", "Settled", 'class="sb-foot"']);
    expect(marked).not.toContain("Later");
  });

  it("renders the server pill and Settings gear in the foot for local, remote, and reconnecting states", () => {
    for (const [label, registry] of [["bare", BARE], ["code", CODE]] as const) {
      expect(text(between(sidebar(registry, { threads: [], projects: [] }), 'class="sb-foot"')), label).toBe("LocalConnected · This computer");
    }
    const pill = between(sidebar(CODE, { server: REMOTE }), 'class="srv"');
    expect(pill).toContain('<span class="sdot"></span>');
    expect(text(pill)).toBe("terminator-silverConnected · 100.64.0.7:4000");
    hasAll(sidebar(CODE, { server: { ...REMOTE, status: { kind: "reconnecting" } } }), ['class="sdot off"', "Reconnecting"]);
  });
});

describe("chrome primitives", () => {
  it("renders BrandMark tones and micro/standard viewBoxes", () => {
    hasAll(render(<BrandMark />), ['class="brandmark ink"', 'fill-rule="evenodd"']);
    hasAll(render(<BrandMark tone="brand" />), ['class="brandmark brand"', 'class="eyes"']);
    expect(render(<BrandMark size={16} />)).toContain('viewBox="0 0 16 16"');
    expect(render(<BrandMark size={24} />)).toContain('viewBox="0 0 24 24"');
  });

  it("renders Titlebar icon buttons only, toggles New thread with sidebar state, and omits Settings/provider logos", () => {
    const html = titlebar({ open: true, toggle: noop });
    expect(captures(html, /aria-label="([^"]+)"/g)).toEqual(["Sidebar", "Inspector"]);
    expect(text(html)).toBe("helyxWire checkpoints");
    lacksAll(html, ["Settings", "plogo"]);
    expect(titlebar(null, true)).not.toContain("New thread");
    expect(titlebar(null, false)).toContain('aria-label="New thread"');
  });

  it("renders distinct vendor/API provider logos, Gemini gradients, custom plug fallback, and Settings provider icons", () => {
    const logo = (id: string) => render(<ProviderIcon id={id} />);
    expect(logo("claude-code")).toContain("#D97757");
    for (const [harness, api] of [["claude-code", "anthropic"], ["codex", "openai"], ["grok-build", "grok"]] as const) expect(logo(harness), `${harness} == ${api}`).toBe(logo(api));
    const logos = ["claude-code", "codex", "antigravity", "grok-build", "opencode", "openrouter", "gemini"].map(logo);
    expect(new Set(logos).size).toBe(7);
    logos.forEach((svg, i) => expect(svg, `vendor #${i}`).not.toContain("plug"));
    const stripIds = (svg: string) => svg.replace(/id="[^"]+"|url\(#[^)]+\)/g, "");
    expect(logo("gemini")).toContain("<linearGradient");
    for (const alias of ["gemini-cli", "google"]) expect(stripIds(logo(alias)), alias).toBe(stripIds(logo("gemini")));
    expect(logo("custom")).toContain("plug");
    expect(logo("local")).toBe(logo("custom"));
    const providersPage = shellSettings({
      ...settingsInput,
      state: { ...STATE, providers: [KESTREL, { id: "opencode", harness: true, available: true, models: [] }] },
    }).flatMap((g) => g.pages).find((p) => p.id === "providers")!;
    expect(providersPage.lede).toContain("CLI providers manage their own sign-in and billing");
    expect(providersPage.rows.filter((r) => r.provider).map((r) => [r.provider, r.head, r.sentence, r.control])).toEqual([
      ["kestrel", "Providers", "Subscription.", { kind: "value", text: "2 models" }],
      ["opencode", undefined, "Managed by provider.", { kind: "value", text: "Ready" }],
    ]);
  });
});

describe("the model popover", () => {
  it("renders three panes, icon-only rail, current provider tab, product foot modes, and Favorites tab/hints", () => {
    const html = picker();
    inOrder(html, ['role="dialog" aria-label="Model and thinking level"', 'class="mp-rail"', 'class="mp-mid"', 'class="mp-right"', 'class="mp-foot"']);
    hasAll(html, ['class="pop mp fresh"', 'role="tab" class="rb" aria-selected="true" aria-label="OpenAI"', 'aria-selected="false" aria-label="Favorites"', 'placeholder="Search models..."', '<div class="mp-head">OpenAI · Pay per token</div>']);
    const rail = between(html, 'class="mp-rail"', 'class="mp-mid"');
    expect(captures(rail, /data-tip="([^"]+)"/g)).toEqual(["Favorites", "OpenAI", "Kestrel", "Tessera", "Add a provider"]);
    expect([count(rail, /class="plogo/g), count(rail, /role="tab"/g), text(rail)]).toEqual([3, 4, ""]);

    const [access] = modesAt(CODE, "foot", { permission: "auto_accept_edits" });
    const foot = (permission: string) => between(picker({ foot: <ModeTrigger item={access} modes={{ permission }} onMode={noop} className="perm" /> }), 'class="mp-foot"');
    inOrder(foot("auto_accept_edits"), ['class="mp-hint"', 'class="perm "', "Accept edits"]);
    expect(foot("auto_accept_edits")).toContain('aria-label="Access: Accept edits"');
    expect(foot("full_access")).toContain('class="perm elev"');

    hasAll(picker({ memory: { pinned: ["kestrel/small-4", "openai/gpt-5.1"] } }), ['aria-selected="true" aria-label="Favorites"', '<div class="mp-head">Favorites</div>', `${keys("⌘1")} to ${keys("⌘2")} pick a favorite`]);
    expect(picker({ memory: { pinned: ["openai/gpt-5.1"] } })).toContain(`${keys("⌘1")} picks the favorite`);
    hasAll(picker({ catalog: [], providers: [], current: null, effort: null }), ["No favorites yet. Open a provider and select the star of a model.", "A star adds a model to Favorites"]);
  });

  it("collapses earlier generations behind Show more/less and marks current and starred rows", () => {
    const collapsed = modelList();
    expect(captures(collapsed, /class="mn">([^<]+)</g)).toEqual(["GPT-5.1", "GPT-5.1 Codex"]);
    hasAll(collapsed, ['class="mp-more" aria-expanded="false"', 'class="mr cur kb " role="option" aria-selected="true"']);
    lacksAll(collapsed, ["GPT-4", 'class="mq"', "<kbd>"]);
    expect(text(between(collapsed, 'class="mp-more"'))).toBe("Show more2 earlier");

    const expanded = modelList({ open: true });
    inOrder(expanded, ["GPT-5.1<", "GPT-5.1 Codex<", 'aria-expanded="true"', "Show less", "GPT-4.1<", "GPT-4o<"]);
    expect([count(expanded, /class="mr [^"]*old/g), count(expanded, /role="option"/g)]).toEqual([2, 4]);
    const singleGen = modelList({ tab: "kestrel" });
    expect(singleGen).not.toContain("mp-more");
    expect(count(singleGen, /role="option"/g)).toBe(2);
    hasAll(modelList({ pinned: ["openai/gpt-5.1"] }), ['class="star on" aria-pressed="true" aria-label="Remove GPT-5.1 from favorites"', 'class="star " aria-pressed="false" aria-label="Add GPT-5.1 Codex to favorites"']);
  });

  it("renders Favorites shortcuts capped at 9, cross-provider search, rate-limited providers, and empty state", () => {
    const favs = modelList({ tab: "favorites", pinned: ["kestrel/small-4", "openai/gpt-5.1", "openai/gpt-4o"] });
    expect(captures(favs, /class="mn">([^<]+)</g)).toEqual(["Kestrel Small 4", "GPT-5.1", "GPT-4o"]);
    expect(captures(favs, /<kbd>([^<]+)<\/kbd>/g)).toEqual([1, 2, 3].map((n) => keys(`⌘${n}`)));
    expect(captures(favs, /class="mq">([^<]+)</g)).toEqual(["Kestrel", "OpenAI", "Earlier"]);
    expect(count(favs, /class="star on"/g)).toBe(3);
    expect(favs).not.toContain("mp-more");

    const many: ModelEntry[] = Array.from({ length: 11 }, (_, i) => ({ ...model("kestrel/small-4"), ref: `kestrel/m${i}`, name: `M ${i}` }));
    expect(count(modelList({ view: { head: "Favorites", models: many, earlier: [], mixed: true }, numbered: true, current: null, favorites: many.map((m) => m.ref) }), /<kbd>/g)).toBe(9);
    const searched = modelList({ tab: "kestrel", query: "4" });
    expect(captures(searched, /class="mn">([^<]+)</g)).toEqual(["GPT-4.1", "GPT-4o", "Kestrel Large 4", "Kestrel Small 4"]);
    lacksAll(searched, ["mp-more", "<kbd>"]);
    hasAll(modelList({ tab: "tessera" }), ['aria-disabled="true"', "Limit reached"]);
    expect(modelList({ tab: "favorites" })).toContain('<p class="mp-none">Nothing here.</p>');
  });

  it("lists thinking levels for the active model or shows an explanatory empty state", () => {
    const right = (over: Parameters<typeof picker>[0]) => between(picker(over), 'class="mp-right"', 'class="mp-foot"');
    const kestrel = right({ current: model("kestrel/large-4"), effort: "Medium" });
    hasAll(kestrel, ["<span>Thinking level</span>", '<b title="Kestrel Large 4">Large 4</b>', "A balance for daily work.", "400k context"]);
    expect([...kestrel.matchAll(/role="menuitemradio" aria-checked="(true|false)" class="lv">([^<]+)</g)].map((m) => [m[2], m[1]])).toEqual([["Low", "false"], ["Medium", "true"], ["High", "false"]]);
    const openai = right({ current: model("openai/gpt-5.1"), effort: "High" });
    expect(count(openai, /role="menuitemradio"/g)).toBe(2);
    lacksAll(openai, [">Medium<", "context"]);
    expect(right({ current: model("kestrel/small-4"), effort: null })).toContain("This model has no thinking levels.");
    const none = right({ current: null, effort: null });
    expect(none).toContain("Pick a model to see its thinking levels.");
    expect(none).not.toContain('role="menuitemradio"');
  });
});

describe("the composer", () => {
  it("renders model/effort chip, elevated mode badge, hero/tray/popover, and running states", () => {
    const base = composer();
    const bar = between(base, 'class="cbar"');
    expect(bar).toContain('aria-label="Model: Kestrel Large 4, thinking level High"');
    expect([text(between(bar, 'class="mchip"', 'class="send"')), count(bar, /<button/g)]).toEqual(["Kestrel Large 4· High", 3]);
    expect(base).not.toMatch(/Effort|class="elev"/);
    expect(base).toMatch(/^<div class="composer  "/);
    inOrder(base, ['aria-label="Attach or cite files"', 'class="mchip"', 'aria-label="Send"']);

    const noEffort = composer({ model: model("kestrel/small-4"), effort: null });
    expect(noEffort).toContain('aria-label="Model: Kestrel Small 4"');
    expect(noEffort).not.toContain('class="e"');
    inOrder(composer({ elevated: [{ key: "permission", label: "Full access", detail: "Nothing asks." }] }), ['class="elev" title="Full access: Nothing asks."', "Full access", 'class="mchip"']);

    const hero = composer({ tray: <div className="c-target">TRAY</div>, hero: true, pickerOpen: true });
    expect(hero).toMatch(/^<div class="composer  tall"/);
    inOrder(hero, ["<textarea", 'class="cbar"', 'class="pop mp fresh"', 'class="c-target"']);
    expect(composer({ running: true })).toContain('class="send stop" aria-label="Interrupt"');
    expect(composer({ running: true, draft: "Wait" })).toContain('aria-label="Steer"');
  });
});

describe("the target strip of Helyx Code", () => {
  const values = { project: "/code/helyx", base: "", tree: "worktree" };
  const modes = { permission: "auto_accept_edits", interaction: "default" };

  it("renders pre-thread picking chips, remote server, disabled empty-project branch chip, and excludes access", () => {
    const html = strip(CODE, { values, modes });
    expect([text(html), count(html, /class="tchip/g)]).toEqual(["Runs onLocalhelyxCurrent branch· New worktreeBuildPlan", 3]);
    hasAll(html, ['aria-label="Start from: Current branch, Work in: New worktree"', '<div class="seg" role="group" aria-label="Mode"', '<button type="button" aria-pressed="true">Build</button>', '<button type="button" aria-pressed="false">Plan</button>']);
    expect(strip(CODE, { values, modes: { ...modes, permission: "full_access" } })).not.toMatch(/Accept edits|Full access|elev/);
    const noProj = strip(CODE, { values: { ...values, project: "" }, modes });
    expect(noProj).toMatch(/<button type="button" class="tchip"[^>]*title="Choose a Git folder[^"]*" disabled=""/);
    expect(noProj).toContain("No project");
    hasAll(strip(CODE, { values, modes, server: REMOTE }), ['aria-label="Runs on: terminator-silver"', '<span class="sdot"></span>']);
  });

  it("renders in-thread facts, context meter, declared modes, and custom elevated strip triggers", () => {
    const html = strip(CODE, { values: null, modes, facts: THREADS[1], meter: "38% of 400k" });
    expect([text(html), count(html, /class="tfact/g), count(html, /<button/g)]).toEqual(["Localhelyxwt/checkpointsworktree38% of 400kBuildPlan", 4, 2]);
    expect(html).not.toContain("tchip");
    expect(html).toContain('<span class="ctx num" title="The context of this thread">38% of 400k</span>');
    lacksAll(strip(CODE, { values: null, modes: {} }), ["<button", 'class="seg"']);
    const registry = createRegistry([{
      id: "crm", name: "CRM",
      contextStrip: [{ key: "tone", kind: "mode", label: "Tone", options: [{ id: "calm", label: "Calm", detail: "Slow." }, { id: "loud", label: "Loud", detail: "Fast.", elevated: true }], initial: () => "calm" }],
    }]);
    expect(strip(registry, { values: null, modes: { tone: "calm" } })).toContain('class="tchip "');
    expect(strip(registry, { values: null, modes: { tone: "loud" } })).toContain('class="tchip elev"');
  });
});

describe("the Inspector rail", () => {
  const card = (id: string) => CODE.inspector.find((c) => c.id === id)!;
  const rows: InspectorRow[] = [
    { contribution: card("workspace"), summary: { card: { kind: "facts", facts: [{ label: "Project", value: "helyx" }, { label: "Branch", value: "wt/checkpoints", mono: true }] } } },
    { contribution: card("changes"), summary: { added: 14, removed: 3, card: { kind: "files", files: [{ path: "lib/a.ex", added: 10, removed: 3 }, { path: "lib/b.ex", added: 4, removed: 0 }], more: 2, action: "Review changes" } } },
    { contribution: card("plan"), summary: { text: "1 of 3", card: { kind: "steps", items: [{ text: "Read", state: "done" }, { text: "Change", state: "current" }, { text: "Test", state: "open" }] } } },
    { contribution: card("runs"), summary: { live: true, text: "2 runs", card: { kind: "lines", lines: [{ text: "mix test", mono: true, state: "Failed" }, { text: "mix format", mono: true, live: true }] } } },
  ];
  const html = render(<InspectorRail rows={rows} server={REMOTE} context={contextUse({ context_tokens: 152_000, context_window: 400_000 })} onOpen={noop} onUsage={noop} />);
  const part = (label: string) => between(html, `aria-label="${label}"`, "</section>");

  it("docks Server, product cards, and Usage in order with interactive headers and card bodies", () => {
    expect(html).toMatch(/^<aside class="rail scroll" aria-label="Inspector">/);
    expect(captures(html, /<section class="card" aria-label="([^"]+)"/g)).toEqual(["Server", "Workspace", "Changes", "Plan", "Runs", "Usage"]);
    for (const [label, expected] of [
      ["Server", "ServerConnectedterminator-silver100.64.0.7:4000"],
      ["Workspace", "WorkspaceProjecthelyxBranchwt/checkpoints"],
      ["Plan", "Plan1 of 3ReadChangeTest"],
      ["Runs", "Runs2 runsmix testFailedmix format"],
      ["Usage", "Usage38%Context 38% of 400kThis week"],
    ] as const) expect(text(part(label)), label).toBe(expected);

    expect(part("Server")).toContain('class="sdot"');
    expect(part("Server")).not.toContain("<button");
    hasAll(part("Workspace"), ['<div class="card-h">', '<dd class="mono" title="wt/checkpoints">']);
    expect(count(part("Changes"), /class="frow"/g)).toBe(2);
    expect(text(part("Changes"))).toContain("+14−3");
    hasAll(part("Changes"), ['<button type="button" class="card-h">', "and 2 more", 'class="btn quiet sm">Review changes</button>']);
    hasAll(part("Plan"), ['<button type="button" class="card-h">', 'class="step done"', 'class="step cur"']);
    expect(part("Runs")).toContain('class="cline live"');
    expect(part("Usage")).toContain('<i style="width:38%"></i>');

    const unknown = render(<InspectorRail rows={[]} server={LOCAL} context={null} onOpen={noop} onUsage={noop} />);
    expect(unknown).toContain("The context is not known yet");
    expect(unknown).not.toContain('class="bar"');
  });
});

describe("the stage", () => {
  const EMPTY = state({ providers: [KESTREL] });
  const OPEN = state({
    providers: [KESTREL],
    projects: PROJECTS,
    folders: { "/code/helyx": "/code/helyx", "/code/ledger-api": "/code/ledger-api" },
    threads: THREADS,
    followed: view([], { session: "wt", usage: { context_tokens: 152_000, context_window: 400_000 }, modes: { interaction: "plan", permission: "full_access" }, effort: "High" }),
  });

  it("renders the coding-product new-thread hero, composer target strip, empty sidebar, and no inspector", () => {
    const empty = frame([codingAgent], EMPTY);
    const stage = between(empty, '<main class="stage">', "</main>");
    inOrder(stage, ['<div class="hero">', '<div class="hero-in">', 'class="brandmark brand" width="40" height="40"', "<h1>What should we build?</h1>", '<div class="hero-slot">', 'class="composer  tall"', 'class="quick"']);
    expect([text(between(stage, 'class="quick"')), count(stage, /<h1>/g)]).toEqual(["Add a project folderPair a remote serverSchedule a recurring task", 1]);
    expect(stage).not.toContain('class="dock"');
    expect(empty).not.toMatch(/class="rail|class="pane|aria-label="Inspector"/);
    expect(empty).toContain('data-right="0"');
    inOrder(empty, ['class="new-btn"', "Projects", 'class="add-proj"', "Open a folder to start a thread.", 'class="sb-foot"', '<main class="stage">']);

    const card = between(frame([codingAgent], state({ providers: [KESTREL], projects: PROJECTS })), 'class="composer  tall"', 'class="quick"');
    inOrder(card, ["<textarea", 'class="cbar"', "Kestrel Large 4", "· High", 'class="c-target"', "Runs on", "helyx", "Current branch", "New worktree", "Build", "Plan"]);
    expect(card).not.toContain("Accept edits");
  });

  it("renders the bare-shell hero and #open=model popover with or without product foot access", () => {
    const bare = frame([], EMPTY);
    expect(bare).toContain("<h1>What should we work on?</h1>");
    expect(text(between(bare, 'class="quick"', "</main>"))).toBe("Pair a remote serverSchedule a recurring task");
    expect(text(between(bare, 'class="c-target"', 'class="quick"'))).toBe("Runs onLocal");
    expect(bare).not.toMatch(/Projects|Add project|Build|Plan</);
    inOrder(frame([codingAgent], EMPTY, "#open=model"), ['class="composer  tall"', 'class="pop mp fresh"', 'class="mp-foot"', 'aria-label="Access: Accept edits"', 'class="c-target"']);
    expect(frame([], EMPTY, "#open=model")).not.toContain('class="perm');
  });

  it("docks composer and Inspector rail for an open thread, and hides the rail at 1100 px or less", () => {
    const wide = frame([codingAgent], OPEN, "#thread=wt");
    const stage = between(wide, '<main class="stage">', "</main>");
    inOrder(stage, ['class="transcript scroll"', '<div class="dock">', 'class="composer  "', 'class="c-target"', "wt/checkpoints", "38% of 400k", '<button type="button" aria-pressed="true">Plan</button>']);
    expect(stage).not.toContain('class="hero"');
    expect(stage).toContain('class="elev" title="Full access');
    inOrder(wide, ['aria-label="Inspector" aria-pressed="true"', "</main>", '<aside class="rail scroll" aria-label="Inspector">', 'aria-label="Server"', 'aria-label="Usage"']);
    hasAll(wide, ['data-right="1"', "Context 38% of 400k"]);
    const narrow = frame([codingAgent], OPEN, "#thread=wt", ["(max-width: 1100px)"]);
    expect(narrow).not.toMatch(/class="rail|aria-label="Inspector"/);
    expect(narrow).toContain('data-right="0"');
  });
});

describe("Settings", () => {
  it("renders the modal dialog over scrim, nav groups, product pages, extras, fallback, and floats over #open=settings", () => {
    const html = settings(CODE, "appearance");
    const nav = between(html, 'class="sm-nav"', 'class="sm-page');
    expect(html).toMatch(/^<div class="modal-scrim"><div class="dialog fresh" role="dialog" aria-modal="true" aria-label="Settings">/);
    expect(html).toContain(`aria-label="Close settings" title="Close settings  ${keys("esc")}"`);
    expect(text(nav.slice(0, nav.indexOf('class="sm-groups')))).toBe("Helyx Code0.1.0/");
    hasAll(nav, ['placeholder="Search settings"', "<kbd>/</kbd>"]);
    expect(captures(nav, /class="sm-g">([^<]+)</g)).toEqual(["Workspace", "App", "Products", "Connections"]);
    expect(captures(nav, /class="sm-item"[^>]*>(?:<svg.*?<\/svg>)?([^<]+)</g)).toEqual(["Usage", "Scheduled", "Appearance", "Notifications", "Desktop app", "Code", "Providers", "Servers &amp; Devices"]);
    expect(count(nav, /aria-current="true"/g)).toBe(1);
    expect(nav).toMatch(/aria-current="true">(<svg.*?<\/svg>)?Appearance</);

    const win = frame([codingAgent], state({ providers: [KESTREL] }), "#open=settings");
    inOrder(win, ['class="sidebar"', '<div class="hero">', "</main>", '<div class="modal-scrim">', 'role="dialog" aria-modal="true" aria-label="Settings"', "<h2>Appearance</h2>"]);
    expect(win).toContain('class="tp t-light"');
    const bare = settings(BARE, "appearance");
    expect(captures(bare, /class="sm-g">([^<]+)</g)).toEqual(["Workspace", "App", "Connections"]);
    expect(bare).not.toMatch(/>Code</);
    for (const page of ["usage", "scheduled", "appearance", "notifications", "desktop", "code", "providers", "servers"]) expect(settings(CODE, page), page).not.toMatch(/plugin|skill|connector/i);

    inOrder(settings(CODE, "code"), ["<h2>Code</h2>", "Worktree policy", "Base branch", 'placeholder="Auto — current branch"', "Default access", "Review scope"]);
    expect(settings(CODE, "usage")).toContain("<p>USAGE PANEL</p>");
    expect(html).not.toContain("USAGE PANEL");
    expect(settings(CODE, "gone")).toContain("<h2>Usage</h2>");
  });

  it("matches settings pages by name, row text, group, and handles blank or unmatched queries", () => {
    const groups = shellSettings({ ...settingsInput, products: CODE.settings });
    const found = (query: string) => matchPages(groups, query).map((g) => [g.name, g.pages.map((p) => p.id)]);
    expect(matchPages(groups, "  ")).toBe(groups);
    for (const [query, expected] of [
      ["appear", [["App", ["appearance"]]]], ["FONT", [["App", ["appearance"]]]],
      ["worktree", [["Products", ["code"]]]], ["connections", [["Connections", ["providers", "servers"]]]], ["zzzz", []],
    ] as const) expect(found(query), query).toEqual(expected);
    expect(found("paired")[0]).toEqual(["Connections", ["servers"]]);
  });

  it("configures Appearance controls, stepper bounds, ThemePreviews, font/size helpers, and theme CSS tokens", () => {
    const page = shellSettings(settingsInput).flatMap((g) => g.pages).find((p) => p.id === "appearance")!;
    expect(page.rows.map((r) => r.title)).toEqual(["Theme", "Accent", "Monospace font", "Monospace font size", "Text size", "Motion"]);
    expect(page.rows[0]).toMatchObject({ slot: "themePreviews", control: { kind: "segmented", key: "appearance.theme", default: "system", options: [{ label: "Light" }, { label: "Dark" }, { label: "System" }] } });
    expect(page.rows[2].control).toMatchObject({ kind: "select", key: "appearance.codeFont", default: "commit" });
    expect(page.rows[3].control).toEqual({ kind: "stepper", key: "appearance.codeSize", default: 12, min: 10, max: 16, unit: "px" });

    const rendered = settings(CODE, "appearance", { "appearance.theme": "dark", "appearance.codeSize": 14 });
    inOrder(rendered, ["<h2>Appearance</h2>", ">Light</button>", ">Dark</button>", ">System</button>", 'class="tp-pair"', 'class="tp t-light"', 'class="tp t-dark"', "Monospace font", "Commit Mono", "Monospace font size", 'class="stepper"', "14 px"]);
    hasAll(rendered, ['<button type="button" aria-pressed="true">Dark</button>', 'aria-label="Smaller"', 'aria-label="Larger"']);
    expect(settings(CODE, "appearance", { "appearance.codeSize": 10 })).toMatch(/aria-label="Smaller"[^>]*disabled=""/);
    expect(settings(CODE, "appearance", { "appearance.codeSize": 16 })).toMatch(/aria-label="Larger"[^>]*disabled=""/);
    expect(settings(CODE, "appearance", { "appearance.codeSize": 99 })).toContain("16 px");

    const previews = render(<ThemePreviews theme="light" onPick={noop} />);
    expect([...previews.matchAll(/<button type="button" class="tp-wrap" aria-pressed="(true|false)" aria-label="([^"]+)"/g)].map((m) => [m[2], m[1]])).toEqual([["Light theme", "true"], ["Dark theme", "false"]]);
    const [light, dark] = previews.split('class="tp t-dark"');
    expect([count(light, /class="dl a"/g), count(light, /class="dl d"/g)]).toEqual([1, 1]);
    expect(text(dark).replace("Dark", "")).toBe(text(between(light, 'class="tp t-light"')).replace("Light", ""));
    expect(render(<ThemePreviews theme="system" onPick={noop} />)).not.toContain('aria-pressed="true"');

    expect(codeFontStack("commit")).toMatch(/^"Commit Mono", ui-monospace/);
    expect(codeFontStack("system")).toMatch(/^ui-monospace/);
    expect(codeFontStack("gone")).toBe(codeFontStack("commit"));
    expect([12, 3, 40, 13.4, Number.NaN].map(codeSize)).toEqual([12, 10, 16, 13, 12]);
    expect(TOKENS_CSS).toMatch(/:root,\n\.t-light \{/);
    expect(TOKENS_CSS).toMatch(/:root\[data-theme="dark"\],\n\.t-dark \{/);
  });

  it("configures page metadata, product group placement, preference defaults, and remaining settings pages", () => {
    const pages = (input = settingsInput) => Object.fromEntries(shellSettings(input).flatMap((g) => g.pages).map((p) => [p.id, p]));
    const withCode = shellSettings({ ...settingsInput, products: CODE.settings });
    expect([withCode.map((g) => g.name), withCode[2].pages.map((p) => p.id)]).toEqual([["Workspace", "App", "Products", "Connections"], ["code"]]);
    expect(Object.values(pages()).map((p) => p.icon)).toEqual(["chart", "clock", "contrast", "bell", "monitor", "plug", "server"]);
    expect(prefDefaults(shellSettings(settingsInput) as Parameters<typeof prefDefaults>[0])).toMatchObject({ "appearance.theme": "system", "appearance.codeFont": "commit", "appearance.codeSize": 12, "notifications.asks": true, "keyboard.send": "enter" });

    expect(pages().notifications.rows.map((r) => r.control)).toEqual([{ kind: "switch", key: "notifications.asks", default: true }, { kind: "switch", key: "notifications.done", default: false }]);
    expect(pages({ ...settingsInput, notifications: false }).notifications.rows.map((r) => r.control)).toEqual([{ kind: "value", text: "Not available in this build" }, { kind: "value", text: "Not available in this build" }]);

    const bareDesktop = pages().desktop.rows;
    expect([bareDesktop.slice(0, 2).map((r) => r.title), bareDesktop[0].control, bareDesktop.find((r) => r.head)?.head]).toEqual([["Version", "Send"], { kind: "value", text: "0.1.0" }, "Keyboard shortcuts"]);
    expect(bareDesktop.map((r) => r.title)).toEqual(expect.arrayContaining(["Settings", "Inspector", "New thread"]));
    const codeDesktop = pages({ ...settingsInput, commands: CODE.commands }).desktop.rows;
    expect(codeDesktop.find((r) => r.title === "Add project")).toMatchObject({ sentence: "A command of Helyx Code.", control: { kind: "key", keys: "⌘O" } });

    const providerRows = pages({ ...settingsInput, state: { ...STATE, providers: PROVIDERS } }).providers.rows;
    expect(providerRows.map((r) => r.title)).toEqual(["Default model", "Default thinking level", "OpenAI", "Kestrel", "Tessera"]);
    const reasonRows = pages({
      ...settingsInput,
      state: {
        ...STATE,
        providers: [
          { id: "agy-auth", harness: true, available: false, models: [], reason: "unauthenticated" },
          { id: "agy-empty", harness: true, available: true, models: [], reason: "no_models" },
          { id: "agy-down", harness: true, available: true, models: [], reason: "unavailable" },
        ],
      },
    }).providers.rows.slice(2);
    expect(reasonRows.map((r) => [r.sentence, r.control])).toEqual([
      ["Not signed in. Run the CLI login command on the server.", { kind: "value", text: "Sign in required" }],
      ["Managed by provider. No models available for this account.", { kind: "value", text: "Ready" }],
      ["Managed by provider. Could not check models right now. Try again.", { kind: "value", text: "Check failed" }],
    ]);
    const modelOpts = (providerRows[0].control as { options: { value: string }[] }).options.map((o) => o.value);
    expect(modelOpts).toContain("openai/gpt-5.1");
    expect(modelOpts).not.toContain("openai/gpt-4.1");
    expect(pages().scheduled.rows[0].control).toEqual({ kind: "button", label: "Draft a scheduled task", command: "schedule.draft" });
  });
});

describe("Usage and notices", () => {
  const threads = [
    thread({ session: "a", model: "kestrel/large-4", status: "running", active_at: NOW - 60 }),
    thread({ session: "b", model: "kestrel/large-4", status: "waiting", active_at: NOW - 3600 }),
    thread({ session: "c", model: "openai/gpt-5.1", active_at: NOW - 2 * 86_400 }),
    thread({ session: "old", model: "openai/gpt-4.1", active_at: NOW - 30 * 86_400 }),
  ];

  it("computes context, 7-day model activity, and open-session usage, and renders Usage meters", () => {
    expect(contextUse({ context_tokens: 152_000, context_window: 400_000 })).toEqual({ tokens: 152_000, window: 400_000, percent: 38 });
    expect([contextUse({ context_tokens: 500_000, context_window: 400_000 })?.percent, contextUse({ context_tokens: 10, context_window: 0 }), contextUse(null)]).toEqual([100, null, null]);
    expect(weekUse(threads, NOW)).toEqual({ threads: 3, running: 1, waiting: 1, models: [{ model: "kestrel/large-4", threads: 2 }, { model: "openai/gpt-5.1", threads: 1 }] });
    expect(weekUse([], NOW)).toEqual({ threads: 0, running: 0, waiting: 0, models: [] });
    const open = state({ threads: [thread({ session: "s1", title: "Wire checkpoints" })], followed: view([], { usage: { context_tokens: 100_000, context_window: 200_000 } }) });
    expect([sessionUse(open), sessionUse(state())]).toEqual([{ title: "Wire checkpoints", context: { tokens: 100_000, window: 200_000, percent: 50 } }, null]);

    const html = render(<Usage session={{ title: "Wire checkpoints", context: contextUse({ context_tokens: 152_000, context_window: 400_000 }) }} week={weekUse(threads, NOW)} nameOf={(ref) => CATALOG.find((m) => m.ref === ref)?.name ?? ref} />);
    inOrder(html, ["Context of this thread", "38", "Wire checkpoints", 'style="width:38%"', "152k used", "400k window", "This week", "1 running · 1 waiting for you", "Kestrel Large 4", "2 threads", "GPT-5.1", "1 thread"]);
    expect(html).toContain("does not send token totals or cost");
    expect(html).not.toMatch(/\$|USD/);
    hasAll(render(<Usage session={null} week={weekUse([], NOW)} nameOf={(ref) => ref} />), ["No thread is open.", "No thread had activity in the last 7 days."]);
  });

  it("emits asks/done notices only on status transitions of top-level threads", () => {
    const before = [thread({ session: "a", status: "running" }), thread({ session: "b", status: "running" }), thread({ session: "c" })];
    const after = [thread({ session: "a", title: "Fix", status: "waiting" }), thread({ session: "b", title: "Build", status: "idle" }), thread({ session: "c" }), thread({ session: "new", status: "waiting" })];
    expect(noticesOf(before, after)).toEqual([{ kind: "asks", session: "a", title: "Fix" }, { kind: "done", session: "b", title: "Build" }]);
    expect(noticesOf(before, before)).toEqual([]);
    expect(noticesOf(before, [thread({ session: "a", status: "waiting", parent: { session: "x", kind: "child" } })])).toEqual([]);
  });

  it("renders the composer slash-command popover for a leading /query and hides it after a space", () => {
    const commands = [
      { name: "btw", description: "Side chat", hint: "<question>", source: "builtin" as const },
      { name: "ship", description: "Ship changes", source: "skill" as const },
    ];
    const open = composer({ draft: "/", commands });
    hasAll(open, ['role="listbox"', 'aria-label="Slash commands"', "/btw", "&lt;question&gt;", "/ship", "Ship changes", "helyx", "skill"]);
    const filtered = composer({ draft: "/sh", commands });
    hasAll(filtered, ["/ship"]);
    lacksAll(filtered, ["/btw"]);
    const closed = composer({ draft: "/ship ", commands });
    lacksAll(closed, ['role="listbox"']);
  });

  it("renders cut diff markers and falls back to block text when hunks or counts are absent", () => {
    const cutHtml = render(
      <UiBlockView
        block={{
          kind: "diff",
          text: "--- a/a.ex\n+++ b/a.ex\n@@ -1,1 +1,1 @@\n+x\n",
          path: "a.ex",
          added: 80,
          removed: 0,
          cut: true,
          hunks: [{ header: "@@ -1,1 +1,1 @@", old_start: 1, new_start: 1, lines: [{ kind: "added", text: "x", old: null, new: 1 }] }],
        }}
      />,
    );
    hasAll(cutHtml, ["a.ex", "+80", "[cut]"]);

    const fallbackHtml = render(
      <UiBlockView
        block={{
          kind: "diff",
          text: "big.ex: 2500 lines written, the diff is not shown over 2000 lines",
          path: "big.ex",
          hunks: [],
          cut: true,
        }}
      />,
    );
    hasAll(fallbackHtml, ["big.ex: 2500 lines written", "[cut]"]);
    lacksAll(fallbackHtml, ["+undefined", "undefined"]);
  });
});

describe("the shell sources", () => {
  const dir = join(__dirname, "..", "shell");
  const sources = readdirSync(dir).filter((f) => f !== "icons.tsx").map((f) => [f, readFileSync(join(dir, f), "utf8")] as const);
  const css = readFileSync(join(dir, "..", "styles", "app.css"), "utf8");

  it("keeps product terms, checkpoints, and Plugins & Skills out of shell sources", () => {
    // DiffLines and Transcript render core `diff` UI blocks, which are product-neutral.
    const drawsBlocks = new Set(["DiffLines.tsx", "Transcript.tsx"]);
    for (const [file, source] of sources) {
      expect(source, `${file} product assumptions`).not.toMatch(/\b(cwd|worktree|workspaces|branch|gitDiff|gitCommit|gitPush|permission_mode|interaction_mode)\b/i);
      expect(source, `${file} product import`).not.toMatch(/products\//);
      expect(source, `${file} product words`).not.toMatch(/\b(git|worktree|branch|checkout|commit|permissions?)\b/i);
      // Ignore Array.prototype.push calls while rejecting git push copy/identifiers.
      expect(source.replace(/\.push\(/g, ".add("), `${file} push`).not.toMatch(/\bpush\b/i);
      if (!drawsBlocks.has(file)) expect(source, `${file} diff`).not.toMatch(/\bdiff\b/i);
      expect(source, `${file} checkpoint`).not.toMatch(/checkpoint/i);
      // Only .tsx UI files are scanned for product-specific UI labels.
      if (file.endsWith(".tsx")) expect(source, `${file} product UI`).not.toMatch(/Projects|Add project|\bBuild\b|"Plan"|Accept edits|Full access|"Code"/);
    }
    expect(readFileSync(join(dir, "..", "lib", "turns.ts"), "utf8"), "lib/turns.ts").not.toMatch(/checkpoint/i);
    const walk = (at: string): string[] => readdirSync(at).flatMap((f) => (statSync(join(at, f)).isDirectory() ? (f === "__tests__" ? [] : walk(join(at, f))) : [join(at, f)]));
    for (const file of walk(join(dir, ".."))) {
      const content = readFileSync(file, "utf8");
      expect(content, file).not.toMatch(/plugins?\s*(&|&amp;|and)\s*skills?/i);
      if (/\.(ts|tsx)$/.test(file)) {
        expect(content, `${file} coding product leaks`).not.toMatch(/\b(worktree|worktrees|checkpoint|checkpoints|gitDiff|gitCommit|gitPush|coding_agent|Helyx Code)\b/i);
      }
    }
  });

  it("enforces version 2 CSS tokens, layout sizes, and no-blur rule", () => {
    expect(css).not.toMatch(/backdrop-filter|blur\(/);
    for (const token of ["--tray", "--live", "--seg-on", "--scrim", "--dot", "--shadow-hero"]) expect(count(TOKENS_CSS, new RegExp(`^\\s*${token}:`, "gm")), token).toBe(2);
    for (const [label, pattern] of [
      ["sidebar", /\.sidebar \{[^}]*width: 260px/], ["rail", /\.rail \{[^}]*width: 264px/],
      ["rail responsive", /@media \(max-width: 1100px\) \{ \.rail \{ display: none; \} \}/],
      ["model popover", /\.mp \{[^}]*width: min\(462px[^}]*height: 348px[^}]*grid-template-columns: 44px minmax\(0, 250px\) minmax\(0, 1fr\)/],
      ["dialog", /\.dialog \{[^}]*width: min\(820px[^}]*height: min\(560px/], ["scrim", /\.modal-scrim \{[^}]*background: var\(--scrim\)/],
      ["hero", /\.hero \{[^}]*align-items: center; justify-content: center/], ["target tray", /\.c-target \{[^}]*background: var\(--tray\)/],
    ] as const) expect(css, label).toMatch(pattern);
  });
});
