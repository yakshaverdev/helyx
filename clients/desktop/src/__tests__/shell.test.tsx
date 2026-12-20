// The shell with zero contributions, and with Helyx Code, drawn to markup.

import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, describe, expect, it, vi } from "vitest";
import { codeFontStack, codeSize } from "../lib/appearance";
import { sidebarSections } from "../lib/attention";
import { createMockBridge } from "../lib/mock";
import { modelCatalog, pickerView, providerEntries, type ModelEntry } from "../lib/models";
import { noticesOf } from "../lib/notify";
import type { ActiveServer, DesktopState, Provider, Thread } from "../lib/types";
import { contextUse, sessionUse, weekUse } from "../lib/usage";
import { codingAgent } from "../products/coding_agent";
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
import { Usage } from "../shell/Usage";
import { keys } from "../shell/ui";
import { NOW, state, thread, view } from "./fixtures";

const BARE = createRegistry([]);
const CODE = createRegistry([codingAgent]);
const PREFS: Record<string, unknown> = { "code.worktree": "worktree", "code.permission": "auto_accept_edits", "code.base": "" };
const pref = <T,>(key: string) => PREFS[key] as T;
const noop = () => {};

const PROJECTS = [
  { id: "/code/helyx", name: "helyx" },
  { id: "/code/ledger-api", name: "ledger-api" },
];
const THREADS = [
  thread({ session: "ask", title: "Fix the race", project: "/code/helyx", status: "waiting" }),
  thread({ session: "wt", title: "Wire checkpoints", project: "/code/helyx", status: "running" }),
  thread({ session: "main", title: "Callback retries", project: "/code/ledger-api", inbox: { unread: true } }),
];
const STATE = state({ projects: PROJECTS, threads: THREADS }, { ask: { worktree: true, branch: "wt/race" }, wt: { worktree: true, branch: "wt/checkpoints", dirty: 2 }, main: { worktree: false, branch: "main" } });

const KESTREL: Provider = {
  id: "kestrel",
  name: "Kestrel",
  harness: true,
  available: true,
  billing: "Subscription",
  models: ["large-4", "small-4"],
  model_info: { "large-4": { name: "Kestrel Large 4", context_window: 400_000, efforts: ["Low", "Medium", "High"] }, "small-4": { name: "Kestrel Small 4" } },
};
/** Two generations. The server gives no display name and no `legacy` flag. */
const OPENAI: Provider = { id: "openai", name: "OpenAI", harness: false, available: true, models: ["gpt-5.1", "gpt-5.1-codex", "gpt-4.1", "gpt-4o"], model_info: { "gpt-5.1": { efforts: ["Low", "High"] } } };
const TESSERA: Provider = { id: "tessera", name: "Tessera", harness: true, available: true, limit: { text: "Limit reached", reached: true }, models: ["code-3"] };
const PROVIDERS = [OPENAI, KESTREL, TESSERA];
const CATALOG = modelCatalog(PROVIDERS);
const ENTRIES = providerEntries(PROVIDERS);
const model = (ref: string) => CATALOG.find((m) => m.ref === ref)!;

const LOCAL: ServerChoice = { active: { kind: "local" }, paired: [], status: { kind: "connected", remote: null }, onSelect: noop, onPair: noop };
const SILVER: ActiveServer = { kind: "paired", name: "terminator-silver", address: "100.64.0.7:4000" };
const REMOTE: ServerChoice = { ...LOCAL, active: SILVER, paired: [{ name: "terminator-silver", address: "100.64.0.7:4000" }] };

/** The text of the markup. A slice can start or end in a tag: that part of a tag is not text. */
const text = (html: string) => html.replace(/^[^<>]*>/, "").replace(/<[^>]*$/, "").replace(/<[^>]+>/g, "");
const count = (html: string, pattern: RegExp) => html.match(pattern)?.length ?? 0;
/** The parts of the markup in the order of the document. */
const inOrder = (html: string, parts: string[]) => {
  const at = parts.map((p) => html.indexOf(p));
  expect(at, parts.join(" < ")).not.toContain(-1);
  expect(at).toEqual([...at].sort((a, b) => a - b));
};

function sidebar(registry: Registry, over: { threads?: Thread[]; projects?: typeof PROJECTS; server?: ServerChoice } = {}) {
  const threads = over.threads ?? THREADS;
  return renderToStaticMarkup(
    <Sidebar
      sections={sidebarSections(threads, over.projects ?? PROJECTS, NOW)}
      selected="wt"
      now={NOW}
      onSelect={noop}
      onMark={noop}
      onNew={noop}
      onSearch={noop}
      scheduled={{ count: null, open: noop }}
      onNewIn={noop}
      facetsOf={(t) => rowFacets(registry, t, { state: STATE, pref })}
      groupSection={registry.threadGroups}
      onCommand={noop}
      views={[]}
      openView={null}
      onView={noop}
      server={over.server ?? LOCAL}
      onSettings={noop}
    />,
  );
}

function titlebar(inspector: { open: boolean; toggle: () => void } | null, sidebarOpen = true) {
  return renderToStaticMarkup(<Titlebar inset={false} place="helyx" title="Wire checkpoints" signal={null} sidebarOpen={sidebarOpen} onToggleSidebar={noop} onNewThread={noop} inspector={inspector} />);
}

function strip(registry: Registry, over: { values?: Record<string, string> | null; modes?: Record<string, string>; facts?: Thread; meter?: string; server?: ServerChoice }) {
  const values = over.values === undefined ? {} : over.values;
  return renderToStaticMarkup(
    <TargetStrip
      registry={registry}
      server={over.server ?? LOCAL}
      picking={values ? { ctx: { state: STATE, values, pref }, set: noop, run: noop } : null}
      facts={over.facts ? threadFacts(registry, over.facts, STATE) : []}
      modes={over.modes ?? {}}
      onMode={noop}
      meter={over.meter}
    />,
  );
}

function picker(over: Partial<Parameters<typeof ModelPicker>[0]> = {}) {
  return renderToStaticMarkup(
    <ModelPicker catalog={CATALOG} providers={ENTRIES} memory={{ pinned: [] }} current={model("openai/gpt-5.1")} effort="High" onPick={noop} onEffort={noop} onPin={noop} onProviders={noop} onClose={noop} {...over} />,
  );
}

function modelList(over: Partial<Parameters<typeof ModelList>[0]> & { tab?: string; query?: string; pinned?: string[] } = {}) {
  const pinned = over.pinned ?? [];
  const tab = over.tab ?? "openai";
  const shown = pickerView({ catalog: CATALOG, providers: ENTRIES, memory: { pinned }, query: over.query ?? "", tab });
  return renderToStaticMarkup(
    <ModelList view={shown} open={false} onToggle={noop} numbered={tab === "favorites" && !over.query} empty="Nothing here." current="openai/gpt-5.1" favorites={pinned} active={0} onActive={noop} onPick={noop} onPin={noop} {...over} />,
  );
}

function composer(over: Partial<Parameters<typeof Composer>[0]> = {}) {
  return renderToStaticMarkup(
    <Composer
      draft=""
      setDraft={noop}
      cites={[]}
      onCite={noop}
      onUncite={noop}
      onSubmit={noop}
      onStop={noop}
      running={false}
      placeholder="Describe the work"
      sendKey="enter"
      catalog={CATALOG}
      providers={ENTRIES}
      memory={{ pinned: [] }}
      model={model("kestrel/large-4")}
      effort="High"
      onModel={noop}
      onEffort={noop}
      onPin={noop}
      onProviders={noop}
      pickerOpen={false}
      setPickerOpen={noop}
      stashed={false}
      queued={0}
      onSaveLargePaste={() => Promise.resolve("")}
      onAttach={noop}
      elevated={[]}
      {...over}
    />,
  );
}

const settingsInput: Parameters<typeof shellSettings>[0] = { state: STATE, catalog: CATALOG, products: [], commands: [], preview: false, notifications: true, version: "0.1.0", copy: noop, reveal: noop };

function settings(registry: Registry, page: string, prefs: Record<string, unknown> = {}) {
  const groups = shellSettings({ ...settingsInput, products: registry.settings, commands: registry.commands });
  const defaults = prefDefaults(groups as Parameters<typeof prefDefaults>[0]);
  const read = <T,>(key: string) => (key in prefs ? prefs[key] : defaults[key]) as T;
  return renderToStaticMarkup(
    <Settings
      name="Helyx Code"
      version="0.1.0"
      groups={groups}
      page={page}
      setPage={noop}
      api={{ state: STATE, pref: read, setPref: noop, run: noop }}
      extras={{ usage: <p>USAGE PANEL</p> }}
      slots={{ themePreviews: <ThemePreviews theme={read<string>("appearance.theme")} onPick={noop} /> }}
      onClose={noop}
    />,
  );
}

/** A window for the render of the whole frame: the media queries that match, and the hash of Browser Preview Mode. */
function fakeWindow(hash = "", matching: string[] = []) {
  vi.stubGlobal("window", { matchMedia: (query: string) => ({ matches: matching.includes(query), addEventListener: noop, removeEventListener: noop }), location: { hash } });
}

function frame(products: Product[], snapshot: DesktopState) {
  return renderToStaticMarkup(<Frame bridge={createMockBridge()} products={products} state={snapshot} receivedAt={NOW * 1000} menu={{ current: noop }} onState={noop} />);
}

afterEach(() => vi.unstubAllGlobals());

describe("the bare shell", () => {
  it("has a target strip that says only where the next prompt runs", () => {
    const picking = strip(BARE, {});
    expect(count(picking, /<button/g)).toBe(1);
    expect(text(picking)).toBe("Runs onLocal");
    const inThread = strip(BARE, { values: null });
    expect(inThread).not.toContain("<button");
    expect(text(inThread)).toBe("Local");
  });

  it("draws an Inspector rail with the cards of the shell only, and no toggle when no thread is open", () => {
    const html = renderToStaticMarkup(<InspectorRail rows={[]} server={LOCAL} context={null} onOpen={noop} onUsage={noop} />);
    expect(html.match(/<section class="card" aria-label="([^"]+)"/g)).toEqual(['<section class="card" aria-label="Server"', '<section class="card" aria-label="Usage"']);
    expect(titlebar(null)).not.toContain("Inspector");
  });

  it("draws a sidebar with the nav and the foot, and no part of a product", () => {
    const html = sidebar(BARE);
    inOrder(html, ["New thread", "Search", "Scheduled", ">Threads<", "Fix the race", 'aria-label="Settings"']);
    expect(html).not.toMatch(/Projects|Add project|add-proj|class="facet/);
  });

  it("draws the threads of no project as one plain list, with no group head", () => {
    const html = sidebar(BARE, { threads: [thread({ session: "free", title: "A free thread" })], projects: [] });
    expect(html).toContain("A free thread");
    expect(html).not.toMatch(/class="grp"|No project/);
    expect(sidebar(CODE, { threads: [thread({ session: "free" })], projects: [] })).toContain("No project");
  });

  it("shows no label over a list with no thread", () => {
    expect(sidebar(BARE, { threads: [], projects: [] })).not.toContain("sb-label");
  });

  it("has the settings groups of the shell only", () => {
    const groups = shellSettings(settingsInput);
    expect(groups.map((g) => g.name)).toEqual(["Workspace", "App", "Connections"]);
    expect(groups.flatMap((g) => g.pages.map((p) => p.name))).toEqual(["Usage", "Scheduled", "Appearance", "Notifications", "Desktop app", "Providers", "Servers & Devices"]);
  });

  it("puts nothing in the foot of the model popover", () => {
    expect(modesAt(BARE, "foot", { permission: "full_access" })).toEqual([]);
    const html = picker();
    expect(html.slice(html.indexOf('class="mp-foot"'))).not.toContain("<button");
  });
});

describe("the sidebar", () => {
  const html = sidebar(CODE);

  it("is grounded: New thread and the nav at the top, the Projects section, and the foot", () => {
    inOrder(html, ['class="new-btn"', 'class="sb-nav"', "Search", "Scheduled", 'class="sb-list', "Projects", "helyx", "ledger-api", 'class="sb-foot"', 'class="srv"', 'aria-label="Settings"']);
    expect(text(html.slice(html.indexOf('class="sb-nav"'), html.indexOf('class="sb-list'))).replace(keys("⌘K"), "")).toBe("SearchScheduled");
    expect(html).toContain(`title="Settings  ${keys("⌘,")}"`);
  });

  it("has no Plugins and Skills item, and no queue apart from the groups", () => {
    expect(html).not.toMatch(/plugin|skill/i);
    expect(html).not.toMatch(/Needs you|Inbox|Welcome|Recent/);
  });

  it("gives the Projects label the Activity filter and the `+` of the product", () => {
    const label = html.slice(html.indexOf('class="sb-label"'), html.indexOf('class="grp-wrap"'));
    expect(label).toContain('aria-label="Activity filter"');
    expect(label).toContain('aria-pressed="false"');
    expect(label).toContain('aria-label="Add project"');
    expect(html).not.toContain("add-proj");
  });

  it("shows a dashed `Add project` row and a hint while no project exists", () => {
    const empty = sidebar(CODE, { threads: [], projects: [] });
    inOrder(empty, ["Projects", 'class="add-proj"', 'class="sb-hint"', "Open a folder to start a thread."]);
    expect(text(empty.slice(empty.indexOf('class="add-proj"'), empty.indexOf('class="sb-hint"')))).toBe("Add project");
    // A thread with no project is not a project.
    expect(sidebar(CODE, { threads: [thread({ session: "free" })], projects: [] })).toContain('class="add-proj"');
  });

  it("draws a thread row with two lines: the mark, the title, and the status word, then the facts", () => {
    expect(count(html, /class="row[ "]/g)).toBe(3);
    expect(count(html, /class="sub"/g)).toBe(3);
    expect(html).toContain('<span class="st you">Waiting</span>');
    expect(html).toContain('<span class="st agent">Running</span>');
    expect(html).toContain('<span class="st ">Done</span>');
    expect(html).toContain('class="row unread"');
    expect(html).toContain('aria-current="true"');
  });

  it("puts the logo of the provider and the facts of the product on the second line", () => {
    expect(count(html, /class="plogo/g)).toBe(3);
    const row = html.slice(html.indexOf("Wire checkpoints"), html.indexOf("Callback retries"));
    inOrder(row, ['class="plogo', 'class="facet mono"', "wt/checkpoints", "2 changed"]);
    expect(html).toContain("main checkout");
    expect(sidebar(BARE)).not.toContain("wt/checkpoints");
  });

  it("puts Snoozed and Settled below the groups, only when such a thread exists", () => {
    expect(html).not.toContain("sb-links");
    const marked = sidebar(CODE, {
      threads: [...THREADS, thread({ session: "z", title: "Later", project: "/code/helyx", inbox: { snoozed_until: NOW + 3600 } }), thread({ session: "s", title: "Old", project: "/code/helyx", inbox: { state: "settled", settled_at: NOW - 5 } })],
    });
    inOrder(marked, ["ledger-api", 'class="sb-links"', "Snoozed", "Settled", 'class="sb-foot"']);
    expect(marked).not.toContain("Later");
  });

  it("always has the foot: the server pill with its state, and the Settings gear", () => {
    for (const registry of [BARE, CODE]) {
      const foot = sidebar(registry, { threads: [], projects: [] });
      expect(text(foot.slice(foot.indexOf('class="sb-foot"')))).toBe("LocalConnected · This computer");
    }
    const remote = sidebar(CODE, { server: REMOTE });
    const pill = remote.slice(remote.indexOf('class="srv"'));
    expect(pill).toContain('<span class="sdot"></span>');
    expect(text(pill)).toBe("terminator-silverConnected · 100.64.0.7:4000");
    const down = sidebar(CODE, { server: { ...REMOTE, status: { kind: "reconnecting" } } });
    expect(down).toContain('class="sdot off"');
    expect(down).toContain("Reconnecting");
  });
});

describe("the mark of Helyx", () => {
  it("cuts out the eyes in the chrome and colors them on brand surfaces", () => {
    const plain = renderToStaticMarkup(<BrandMark />);
    const brand = renderToStaticMarkup(<BrandMark tone="brand" />);
    expect(plain).toContain('class="brandmark ink"');
    expect(plain).toContain('fill-rule="evenodd"');
    expect(brand).toContain('class="brandmark brand"');
    expect(brand).toContain('class="eyes"');
  });

  it("uses the micro drawing below 20 px", () => {
    expect(renderToStaticMarkup(<BrandMark size={16} />)).toContain('viewBox="0 0 16 16"');
    expect(renderToStaticMarkup(<BrandMark size={24} />)).toContain('viewBox="0 0 24 24"');
  });
});

describe("the titlebar", () => {
  it("has icon buttons only, and no Settings button: Settings is in the foot of the sidebar", () => {
    const html = titlebar({ open: true, toggle: noop });
    expect(html.match(/aria-label="([^"]+)"/g)).toEqual(['aria-label="Sidebar"', 'aria-label="Inspector"']);
    expect(text(html)).toBe("helyxWire checkpoints");
    expect(html).not.toContain("Settings");
  });

  it("shows `New thread` only while the sidebar is closed", () => {
    expect(titlebar(null, true)).not.toContain("New thread");
    expect(titlebar(null, false)).toContain('aria-label="New thread"');
  });
});

describe("the provider logos", () => {
  const logo = (id: string) => renderToStaticMarkup(<ProviderIcon id={id} />);

  it("shows the official logo of the vendor for a harness and for its API", () => {
    expect(logo("claude-code")).toContain("#D97757");
    expect(logo("claude-code")).toBe(logo("anthropic"));
    expect(logo("codex")).toBe(logo("openai"));
    expect(logo("grok-build")).toBe(logo("grok"));
    const logos = ["claude-code", "codex", "antigravity", "grok-build", "opencode", "openrouter", "gemini"].map(logo);
    expect(new Set(logos).size).toBe(7);
    logos.forEach((html) => expect(html).not.toContain("plug"));
  });

  it("shows the Gemini spark for Gemini, for its CLI, and for Google", () => {
    const strip = (html: string) => html.replace(/id="[^"]+"|url\(#[^)]+\)/g, "");
    expect(logo("gemini")).toContain("<linearGradient");
    expect(strip(logo("gemini-cli"))).toBe(strip(logo("gemini")));
    expect(strip(logo("google"))).toBe(strip(logo("gemini")));
  });

  it("shows a plug for a provider with no known logo", () => {
    expect(logo("custom")).toContain("plug");
    expect(logo("local")).toBe(logo("custom"));
  });

  it("stays out of the titlebar", () => {
    expect(titlebar(null)).not.toContain("plogo");
  });

  it("is on each provider row of Settings", () => {
    const groups = shellSettings({ ...settingsInput, state: { ...STATE, providers: [KESTREL] } });
    const rows = groups.flatMap((g) => g.pages).find((p) => p.id === "providers")!.rows;
    expect(rows.filter((r) => r.provider).map((r) => [r.provider, r.head])).toEqual([["kestrel", "Providers"]]);
  });
});

describe("the model popover", () => {
  it("has three panes and a foot", () => {
    const html = picker();
    inOrder(html, ['role="dialog" aria-label="Model and thinking level"', 'class="mp-rail"', 'class="mp-mid"', 'class="mp-right"', 'class="mp-foot"']);
    expect(html).toContain('class="pop mp fresh"');
  });

  it("has a rail with Favorites, one tab for each provider with its logo, and `+`", () => {
    const html = picker();
    const rail = html.slice(html.indexOf('class="mp-rail"'), html.indexOf('class="mp-mid"'));
    expect(rail.match(/data-tip="([^"]+)"/g)).toEqual(['data-tip="Favorites"', 'data-tip="OpenAI"', 'data-tip="Kestrel"', 'data-tip="Tessera"', 'data-tip="Add a provider"']);
    expect(count(rail, /class="plogo/g)).toBe(3);
    expect(count(rail, /role="tab"/g)).toBe(4);
    // The rail has logos and tooltips only: no name, no count, and no billing text.
    expect(text(rail)).toBe("");
  });

  it("opens on the provider of the current model, with a search field over the list", () => {
    const html = picker();
    expect(html).toContain('role="tab" class="rb" aria-selected="true" aria-label="OpenAI"');
    expect(html).toContain('aria-selected="false" aria-label="Favorites"');
    expect(html).toContain('placeholder="Search models..."');
    expect(html).toContain('<div class="mp-head">OpenAI · Pay per token</div>');
  });

  it("opens on Favorites when the current model is a favorite", () => {
    const html = picker({ memory: { pinned: ["kestrel/small-4", "openai/gpt-5.1"] } });
    expect(html).toContain('aria-selected="true" aria-label="Favorites"');
    expect(html).toContain('<div class="mp-head">Favorites</div>');
    expect(html).toContain(`${keys("⌘1")} to ${keys("⌘2")} pick a favorite`);
  });

  it("says how to make a favorite when no favorite exists", () => {
    const html = picker({ catalog: [], providers: [], current: null, effort: null });
    expect(html).toContain("No favorites yet. Open a provider and select the star of a model.");
    expect(html).toContain("A star adds a model to Favorites");
    expect(picker({ memory: { pinned: ["openai/gpt-5.1"] } })).toContain(`${keys("⌘1")} picks the favorite`);
  });

  it("takes what a product gives to its foot, after the key hint", () => {
    const [access] = modesAt(CODE, "foot", { permission: "auto_accept_edits" });
    const foot = (permission: string) => {
      const html = picker({ foot: <ModeTrigger item={access} modes={{ permission }} onMode={noop} className="perm" /> });
      return html.slice(html.indexOf('class="mp-foot"'));
    };
    inOrder(foot("auto_accept_edits"), ['class="mp-hint"', 'class="perm "', "Accept edits"]);
    expect(foot("auto_accept_edits")).toContain('aria-label="Access: Accept edits"');
    expect(foot("full_access")).toContain('class="perm elev"');
  });
});

describe("the models of the popover", () => {
  it("shows only the current generation of a provider, with `Show more` for the earlier ones", () => {
    const html = modelList();
    expect(html.match(/class="mn">([^<]+)</g)).toEqual(['class="mn">GPT-5.1<', 'class="mn">GPT-5.1 Codex<']);
    expect(html).toContain('class="mp-more" aria-expanded="false"');
    expect(text(html.slice(html.indexOf('class="mp-more"')))).toBe("Show more2 earlier");
    expect(html).not.toContain("GPT-4");
  });

  it("opens the earlier generations in place, after the current ones, with `Show less`", () => {
    const html = modelList({ open: true });
    inOrder(html, ["GPT-5.1<", "GPT-5.1 Codex<", 'aria-expanded="true"', "Show less", "GPT-4.1<", "GPT-4o<"]);
    expect(count(html, /class="mr [^"]*old/g)).toBe(2);
    expect(count(html, /role="option"/g)).toBe(4);
  });

  it("has no `Show more` for a provider with one generation", () => {
    const html = modelList({ tab: "kestrel" });
    expect(html).not.toContain("mp-more");
    expect(count(html, /role="option"/g)).toBe(2);
  });

  it("marks the current model, and names no provider on a provider tab", () => {
    const html = modelList();
    expect(html).toContain('class="mr cur kb " role="option" aria-selected="true"');
    expect(html).not.toContain('class="mq"');
  });

  it("gives each row a star that adds the model to Favorites or removes it", () => {
    const html = modelList({ pinned: ["openai/gpt-5.1"] });
    expect(html).toContain('class="star on" aria-pressed="true" aria-label="Remove GPT-5.1 from favorites"');
    expect(html).toContain('class="star " aria-pressed="false" aria-label="Add GPT-5.1 Codex to favorites"');
  });

  it("lists the favorites of all providers with the keys ⌘1 to ⌘9", () => {
    const html = modelList({ tab: "favorites", pinned: ["kestrel/small-4", "openai/gpt-5.1", "openai/gpt-4o"] });
    expect(html.match(/class="mn">([^<]+)</g)).toEqual(['class="mn">Kestrel Small 4<', 'class="mn">GPT-5.1<', 'class="mn">GPT-4o<']);
    expect(html.match(/<kbd>([^<]+)<\/kbd>/g)).toEqual([1, 2, 3].map((n) => `<kbd>${keys(`⌘${n}`)}</kbd>`));
    expect(html.match(/class="mq">([^<]+)</g)).toEqual(['class="mq">Kestrel<', 'class="mq">OpenAI<', 'class="mq">Earlier<']);
    expect(count(html, /class="star on"/g)).toBe(3);
    expect(html).not.toContain("mp-more");
  });

  it("has no key for a tenth favorite, and no key on a provider tab", () => {
    const many: ModelEntry[] = Array.from({ length: 11 }, (_, i) => ({ ...model("kestrel/small-4"), ref: `kestrel/m${i}`, name: `M ${i}` }));
    const html = renderToStaticMarkup(
      <ModelList view={{ head: "Favorites", models: many, earlier: [], mixed: true }} open={false} onToggle={noop} numbered empty="" current={null} favorites={many.map((m) => m.ref)} active={0} onActive={noop} onPick={noop} onPin={noop} />,
    );
    expect(count(html, /<kbd>/g)).toBe(9);
    expect(modelList()).not.toContain("<kbd>");
  });

  it("finds a model of an earlier generation and of a second provider with the search", () => {
    const html = modelList({ tab: "kestrel", query: "4" });
    expect(html.match(/class="mn">([^<]+)</g)).toEqual(['class="mn">GPT-4.1<', 'class="mn">GPT-4o<', 'class="mn">Kestrel Large 4<', 'class="mn">Kestrel Small 4<']);
    expect(html).not.toContain("mp-more");
    expect(html).not.toContain("<kbd>");
  });

  it("does not offer a model of a provider at its limit", () => {
    const html = modelList({ tab: "tessera" });
    expect(html).toContain('aria-disabled="true"');
    expect(html).toContain("Limit reached");
  });

  it("says why the list is empty", () => {
    expect(modelList({ tab: "favorites" })).toContain('<p class="mp-none">Nothing here.</p>');
  });
});

describe("the thinking level of the popover", () => {
  const right = (over: Parameters<typeof picker>[0]) => {
    const html = picker(over);
    return html.slice(html.indexOf('class="mp-right"'), html.indexOf('class="mp-foot"'));
  };

  it("lists the levels of the current model only, with a check on the current level", () => {
    const pane = right({ current: model("kestrel/large-4"), effort: "Medium" });
    expect(pane).toContain("<span>Thinking level</span>");
    expect(pane).toContain('<b title="Kestrel Large 4">Large 4</b>');
    expect(pane.match(/role="menuitemradio" aria-checked="(true|false)" class="lv">([^<]+)</g)).toEqual([
      'role="menuitemradio" aria-checked="false" class="lv">Low<',
      'role="menuitemradio" aria-checked="true" class="lv">Medium<',
      'role="menuitemradio" aria-checked="false" class="lv">High<',
    ]);
    expect(pane).toContain("A balance for daily work.");
    expect(pane).toContain("400k context");
  });

  it("follows the model: a second model has its own levels", () => {
    const pane = right({ current: model("openai/gpt-5.1"), effort: "High" });
    expect(count(pane, /role="menuitemradio"/g)).toBe(2);
    expect(pane).not.toContain(">Medium<");
    expect(pane).not.toContain("context");
  });

  it("says that a model has no thinking levels, and asks for a model when none is picked", () => {
    expect(right({ current: model("kestrel/small-4"), effort: null })).toContain("This model has no thinking levels.");
    const none = right({ current: null, effort: null });
    expect(none).toContain("Pick a model to see its thinking levels.");
    expect(none).not.toContain('role="menuitemradio"');
  });
});

describe("the composer", () => {
  it("has one Model chip with the thinking level, and no chip of its own for the level", () => {
    const html = composer();
    const bar = html.slice(html.indexOf('class="cbar"'));
    expect(bar).toContain('aria-label="Model: Kestrel Large 4, thinking level High"');
    expect(text(bar.slice(bar.indexOf('class="mchip"'), bar.indexOf('class="send"')))).toBe("Kestrel Large 4· High");
    expect(count(bar, /<button/g)).toBe(3); // Attach, the Model chip, and Send
    expect(html).not.toMatch(/Effort/);
  });

  it("shows no level for a model with no thinking levels", () => {
    const html = composer({ model: model("kestrel/small-4"), effort: null });
    expect(html).toContain('aria-label="Model: Kestrel Small 4"');
    expect(html).not.toContain('class="e"');
  });

  it("has `+` at the left and Send at the right, and a dictation button only when dictation is wired", () => {
    inOrder(composer(), ['aria-label="Attach or cite files"', 'class="mchip"', 'aria-label="Send"']);
    expect(composer()).not.toContain("Dictation");
    inOrder(composer({ onDictate: noop }), ['class="mchip"', 'aria-label="Dictation"', 'aria-label="Send"']);
  });

  it("shows an elevated mode of the popover foot in the bar, so the risk is never hidden", () => {
    expect(composer()).not.toContain('class="elev"');
    const html = composer({ elevated: [{ key: "permission", label: "Full access", detail: "Nothing asks." }] });
    inOrder(html, ['class="elev" title="Full access: Nothing asks."', "Full access", 'class="mchip"']);
  });

  it("holds the target strip in the lower part of its card, and the open popover", () => {
    const html = composer({ tray: <div className="c-target">TRAY</div>, hero: true, pickerOpen: true });
    expect(html).toMatch(/^<div class="composer  tall"/);
    inOrder(html, ["<textarea", 'class="cbar"', 'class="pop mp fresh"', 'class="c-target"']);
    expect(composer()).toMatch(/^<div class="composer  "/);
  });

  it("stops the turn while it runs and the draft is empty", () => {
    expect(composer({ running: true })).toContain('class="send stop" aria-label="Interrupt"');
    expect(composer({ running: true, draft: "Wait" })).toContain('aria-label="Steer"');
  });
});

describe("the target strip of Helyx Code", () => {
  const values = { project: "/code/helyx", base: "", tree: "worktree" };
  const modes = { permission: "auto_accept_edits", interaction: "default" };

  it("shows `Runs on`, the project, the branch with the worktree, and Build or Plan before the first prompt", () => {
    const html = strip(CODE, { values, modes });
    expect(text(html)).toBe("Runs onLocalhelyxCurrent branch· New worktreeBuildPlan");
    expect(count(html, /class="tchip/g)).toBe(3);
    expect(html).toContain('aria-label="Start from: Current branch, Work in: New worktree"');
    expect(html).toContain('<div class="seg" role="group" aria-label="Mode"');
    expect(html).toContain('<button type="button" aria-pressed="true">Build</button>');
    expect(html).toContain('<button type="button" aria-pressed="false">Plan</button>');
  });

  it("keeps the access selector out of the strip: it is in the foot of the model popover", () => {
    const html = strip(CODE, { values, modes: { ...modes, permission: "full_access" } });
    expect(html).not.toMatch(/Accept edits|Full access|elev/);
  });

  it("turns the branch chip off for `No project`, and gives the reason", () => {
    const html = strip(CODE, { values: { ...values, project: "" }, modes });
    expect(html).toMatch(/<button type="button" class="tchip"[^>]*title="Choose a Git folder[^"]*" disabled=""/);
    expect(html).toContain("No project");
  });

  it("names the server that the next prompt runs on", () => {
    const html = strip(CODE, { values, modes, server: REMOTE });
    expect(html).toContain('aria-label="Runs on: terminator-silver"');
    expect(html).toContain('<span class="sdot"></span>');
  });

  it("shows the facts as plain text in a thread, then the context meter and the mode", () => {
    const html = strip(CODE, { values: null, modes, facts: THREADS[1], meter: "38% of 400k" });
    expect(text(html)).toBe("Localhelyxwt/checkpointsworktree38% of 400kBuildPlan");
    expect(html).not.toContain("tchip");
    expect(count(html, /class="tfact/g)).toBe(4);
    expect(html).toContain('<span class="ctx num" title="The context of this thread">38% of 400k</span>');
    expect(count(html, /<button/g)).toBe(2); // Build and Plan
  });

  it("shows no control for a mode that the session does not declare", () => {
    const html = strip(CODE, { values: null, modes: {} });
    expect(html).not.toContain("<button");
    expect(html).not.toContain('class="seg"');
  });

  it("shows a mode of a product that names no place as a trigger in the strip, warm when it is elevated", () => {
    const tone: Product = {
      id: "crm",
      name: "CRM",
      contextStrip: [{ key: "tone", kind: "mode", label: "Tone", options: [{ id: "calm", label: "Calm", detail: "Slow." }, { id: "loud", label: "Loud", detail: "Fast.", elevated: true }], initial: () => "calm" }],
    };
    const registry = createRegistry([tone]);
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
  const context = contextUse({ context_tokens: 152_000, context_window: 400_000 });
  const html = renderToStaticMarkup(<InspectorRail rows={rows} server={REMOTE} context={context} onOpen={noop} onUsage={noop} />);
  const part = (label: string) => {
    const from = html.indexOf(`aria-label="${label}"`);
    return html.slice(from, html.indexOf("</section>", from));
  };

  it("is a docked column: the Server card, the cards of the product, then the Usage card", () => {
    expect(html).toMatch(/^<aside class="rail scroll" aria-label="Inspector">/);
    expect(html.match(/<section class="card" aria-label="([^"]+)"/g)!.map((m) => m.split('"')[3])).toEqual(["Server", "Workspace", "Changes", "Plan", "Runs", "Usage"]);
  });

  it("names the server and its state", () => {
    expect(text(part("Server"))).toBe("ServerConnectedterminator-silver100.64.0.7:4000");
    expect(part("Server")).toContain('class="sdot"');
  });

  it("draws the body of each card from the data of the product", () => {
    expect(text(part("Workspace"))).toBe("WorkspaceProjecthelyxBranchwt/checkpoints");
    expect(part("Workspace")).toContain('<dd class="mono" title="wt/checkpoints">');
    expect(count(part("Changes"), /class="frow"/g)).toBe(2);
    expect(text(part("Changes"))).toContain("+14−3");
    expect(part("Changes")).toContain("and 2 more");
    expect(part("Changes")).toContain('class="btn quiet sm">Review changes</button>');
    expect(part("Plan")).toContain('class="step done"');
    expect(part("Plan")).toContain('class="step cur"');
    expect(text(part("Plan"))).toBe("Plan1 of 3ReadChangeTest");
    expect(text(part("Runs"))).toBe("Runs2 runsmix testFailedmix format");
    expect(part("Runs")).toContain('class="cline live"');
  });

  it("makes the head of a card a button only when the card opens a detail", () => {
    expect(part("Changes")).toContain('<button type="button" class="card-h">');
    expect(part("Plan")).toContain('<button type="button" class="card-h">');
    expect(part("Workspace")).toContain('<div class="card-h">');
    expect(part("Server")).not.toContain("<button");
  });

  it("shows the context of the thread, and a way to the Usage page", () => {
    expect(part("Usage")).toContain('<i style="width:38%"></i>');
    expect(text(part("Usage"))).toBe("Usage38%Context 38% of 400kThis week");
    const unknown = renderToStaticMarkup(<InspectorRail rows={[]} server={LOCAL} context={null} onOpen={noop} onUsage={noop} />);
    expect(unknown).toContain("The context is not known yet");
    expect(unknown).not.toContain('class="bar"');
  });
});

describe("the new-thread stage", () => {
  const EMPTY = state({ providers: [KESTREL] });

  it("is a hero at the center: the mark, one question, the composer, and quiet links", () => {
    fakeWindow();
    const html = frame([codingAgent], EMPTY);
    const stage = html.slice(html.indexOf('<main class="stage">'), html.indexOf("</main>"));
    inOrder(stage, ['<div class="hero">', '<div class="hero-in">', 'class="brandmark brand" width="40" height="40"', "<h1>What should we build?</h1>", '<div class="hero-slot">', 'class="composer  tall"', 'class="quick"']);
    expect(text(stage.slice(stage.indexOf('class="quick"')))).toBe("Add a project folderPair a remote serverSchedule a recurring task");
    expect(count(stage, /<h1>/g)).toBe(1);
    expect(stage).not.toContain('class="dock"');
  });

  it("holds the target strip inside the composer card", () => {
    fakeWindow();
    const html = frame([codingAgent], state({ providers: [KESTREL], projects: PROJECTS }));
    const card = html.slice(html.indexOf('class="composer  tall"'), html.indexOf('class="quick"'));
    inOrder(card, ["<textarea", 'class="cbar"', "Kestrel Large 4", "· High", 'class="c-target"', "Runs on", "helyx", "Current branch", "New worktree", "Build", "Plan"]);
    expect(card).not.toContain("Accept edits");
  });

  it("has no Inspector: no rail, no pane, and no toggle in the titlebar", () => {
    fakeWindow();
    const html = frame([codingAgent], EMPTY);
    expect(html).not.toMatch(/class="rail|class="pane|aria-label="Inspector"/);
    expect(html).toContain('data-right="0"');
  });

  it("shows the empty sidebar of the product next to the hero, with the foot", () => {
    fakeWindow();
    const html = frame([codingAgent], EMPTY);
    inOrder(html, ['class="new-btn"', "Projects", 'class="add-proj"', "Open a folder to start a thread.", 'class="sb-foot"', '<main class="stage">']);
  });

  it("has the question and the links of the shell when no product is there", () => {
    fakeWindow();
    const html = frame([], EMPTY);
    expect(html).toContain("<h1>What should we work on?</h1>");
    expect(text(html.slice(html.indexOf('class="quick"'), html.indexOf("</main>")))).toBe("Pair a remote serverSchedule a recurring task");
    expect(text(html.slice(html.indexOf('class="c-target"'), html.indexOf('class="quick"')))).toBe("Runs onLocal");
    expect(html).not.toMatch(/Projects|Add project|Build|Plan</);
  });

  it("opens the model popover above the Model chip, with the access selector of the product in its foot", () => {
    fakeWindow("#open=model");
    const html = frame([codingAgent], EMPTY);
    inOrder(html, ['class="composer  tall"', 'class="pop mp fresh"', 'class="mp-foot"', 'aria-label="Access: Accept edits"', 'class="c-target"']);
    fakeWindow("#open=model");
    expect(frame([], EMPTY)).not.toContain('class="perm');
  });
});

describe("a thread on the stage", () => {
  const OPEN = state(
    { providers: [KESTREL], projects: PROJECTS, threads: THREADS, followed: view([], { session: "wt", usage: { context_tokens: 152_000, context_window: 400_000 }, modes: { interaction: "plan", permission: "full_access" }, effort: "High" }) },
    { wt: { worktree: true, branch: "wt/checkpoints" } },
  );

  it("docks the composer at the bottom, with the facts of the thread in its target strip", () => {
    fakeWindow("#thread=wt");
    const html = frame([codingAgent], OPEN);
    const stage = html.slice(html.indexOf('<main class="stage">'), html.indexOf("</main>"));
    inOrder(stage, ['class="transcript scroll"', '<div class="dock">', 'class="composer  "', 'class="c-target"', "wt/checkpoints", "38% of 400k", '<button type="button" aria-pressed="true">Plan</button>']);
    expect(stage).not.toContain('class="hero"');
    expect(stage).toContain('class="elev" title="Full access');
  });

  it("docks the Inspector rail at the right, with the toggle in the titlebar", () => {
    fakeWindow("#thread=wt");
    const html = frame([codingAgent], OPEN);
    inOrder(html, ['aria-label="Inspector" aria-pressed="true"', "</main>", '<aside class="rail scroll" aria-label="Inspector">', 'aria-label="Server"', 'aria-label="Usage"']);
    expect(html).toContain('data-right="1"');
    expect(html).toContain("Context 38% of 400k");
  });

  it("hides the rail and its toggle when the window is 1100 px or less", () => {
    fakeWindow("#thread=wt", ["(max-width: 1100px)"]);
    const html = frame([codingAgent], OPEN);
    expect(html).not.toMatch(/class="rail|aria-label="Inspector"/);
    expect(html).toContain('data-right="0"');
  });
});

describe("the Settings modal", () => {
  const html = settings(CODE, "appearance");
  const nav = html.slice(html.indexOf('class="sm-nav"'), html.indexOf('class="sm-page'));

  it("is a dialog that floats over a dim layer, with a close button", () => {
    expect(html).toMatch(/^<div class="modal-scrim"><div class="dialog fresh" role="dialog" aria-modal="true" aria-label="Settings">/);
    expect(html).toContain(`aria-label="Close settings" title="Close settings  ${keys("esc")}"`);
  });

  it("floats over the window: the stage and the sidebar stay behind it", () => {
    fakeWindow("#open=settings");
    const window = frame([codingAgent], state({ providers: [KESTREL] }));
    inOrder(window, ['class="sidebar"', '<div class="hero">', "</main>", '<div class="modal-scrim">', 'role="dialog" aria-modal="true" aria-label="Settings"', "<h2>Appearance</h2>"]);
    expect(window).toContain('class="tp t-light"');
  });

  it("has the mark, the name, the version, and a search with the `/` key", () => {
    expect(text(nav.slice(0, nav.indexOf('class="sm-groups')))).toBe("Helyx Code0.1.0/");
    expect(nav).toContain('placeholder="Search settings"');
    expect(nav).toContain("<kbd>/</kbd>");
  });

  it("has the groups Workspace, App, Products, and Connections", () => {
    expect(nav.match(/class="sm-g">([^<]+)</g)!.map((m) => m.slice(13, -1))).toEqual(["Workspace", "App", "Products", "Connections"]);
    expect(nav.match(/class="sm-item"[^>]*>(?:<svg.*?<\/svg>)?([^<]+)</g)!.map((m) => m.slice(m.lastIndexOf(">") + 1, -1))).toEqual([
      "Usage",
      "Scheduled",
      "Appearance",
      "Notifications",
      "Desktop app",
      "Code",
      "Providers",
      "Servers &amp; Devices",
    ]);
    expect(count(nav, /aria-current="true"/g)).toBe(1);
    expect(nav).toMatch(/aria-current="true">(<svg.*?<\/svg>)?Appearance</);
  });

  it("has no Products group in the bare shell", () => {
    const bare = settings(BARE, "appearance");
    expect(bare.match(/class="sm-g">([^<]+)</g)!.map((m) => m.slice(13, -1))).toEqual(["Workspace", "App", "Connections"]);
    expect(bare).not.toMatch(/>Code</);
  });

  it("has no Plugins and Skills page", () => {
    for (const page of ["usage", "scheduled", "appearance", "notifications", "desktop", "code", "providers", "servers"]) {
      expect(settings(CODE, page)).not.toMatch(/plugin|skill|connector/i);
    }
  });

  it("shows the page of the product from its data", () => {
    const code = settings(CODE, "code");
    inOrder(code, ["<h2>Code</h2>", "Worktree policy", "Base branch", 'placeholder="Auto — current branch"', "Default access", "Review scope"]);
  });

  it("draws what a page of the shell puts under its rows", () => {
    expect(settings(CODE, "usage")).toContain("<p>USAGE PANEL</p>");
    expect(html).not.toContain("USAGE PANEL");
  });

  it("opens the first page when the page is not known", () => {
    expect(settings(CODE, "gone")).toContain("<h2>Usage</h2>");
  });
});

describe("the search of Settings", () => {
  const groups = shellSettings({ ...settingsInput, products: CODE.settings });
  const found = (query: string) => matchPages(groups, query).map((g) => [g.name, g.pages.map((p) => p.id)]);

  it("gives all pages for an empty query", () => {
    expect(matchPages(groups, "  ")).toBe(groups);
  });

  it("finds a page by its name, by the words of its rows, and by its group", () => {
    expect(found("appear")).toEqual([["App", ["appearance"]]]);
    expect(found("FONT")).toEqual([["App", ["appearance"]]]);
    expect(found("worktree")).toEqual([["Products", ["code"]]]);
    expect(found("connections")).toEqual([["Connections", ["providers", "servers"]]]);
    expect(found("paired")[0]).toEqual(["Connections", ["servers"]]);
  });

  it("finds nothing for words that no page has", () => {
    expect(found("zzzz")).toEqual([]);
  });
});

describe("Settings → Appearance", () => {
  const page = shellSettings(settingsInput).flatMap((g) => g.pages).find((p) => p.id === "appearance")!;

  it("has Light, Dark, and System, then the code font and the code font size", () => {
    expect(page.rows.map((r) => r.title)).toEqual(["Theme", "Accent", "Code font", "Code font size", "Text size", "Motion"]);
    expect(page.rows[0].control).toMatchObject({ kind: "segmented", key: "appearance.theme", default: "system", options: [{ label: "Light" }, { label: "Dark" }, { label: "System" }] });
    expect(page.rows[0].slot).toBe("themePreviews");
    expect(page.rows[2].control).toMatchObject({ kind: "select", key: "appearance.codeFont", default: "commit" });
    expect(page.rows[3].control).toEqual({ kind: "stepper", key: "appearance.codeSize", default: 12, min: 10, max: 16, unit: "px" });
  });

  it("draws the two previews under the Theme row, and the controls of the code font", () => {
    const html = settings(CODE, "appearance", { "appearance.theme": "dark", "appearance.codeSize": 14 });
    inOrder(html, ["<h2>Appearance</h2>", ">Light</button>", ">Dark</button>", ">System</button>", 'class="tp-pair"', 'class="tp t-light"', 'class="tp t-dark"', "Code font", "Commit Mono", "Code font size", 'class="stepper"', "14 px"]);
    expect(html).toContain('<button type="button" aria-pressed="true">Dark</button>');
    expect(html).toContain('aria-label="Smaller"');
    expect(html).toContain('aria-label="Larger"');
  });

  it("stops the stepper at the ends of its range", () => {
    expect(settings(CODE, "appearance", { "appearance.codeSize": 10 })).toMatch(/aria-label="Smaller"[^>]*disabled=""/);
    expect(settings(CODE, "appearance", { "appearance.codeSize": 16 })).toMatch(/aria-label="Larger"[^>]*disabled=""/);
    expect(settings(CODE, "appearance", { "appearance.codeSize": 99 })).toContain("16 px");
  });

  it("shows the same code in the light theme and in the dark theme, side by side", () => {
    const html = renderToStaticMarkup(<ThemePreviews theme="light" onPick={noop} />);
    expect(html.match(/<button type="button" class="tp-wrap" aria-pressed="(true|false)" aria-label="([^"]+)"/g)).toEqual([
      '<button type="button" class="tp-wrap" aria-pressed="true" aria-label="Light theme"',
      '<button type="button" class="tp-wrap" aria-pressed="false" aria-label="Dark theme"',
    ]);
    const [light, dark] = html.split('class="tp t-dark"');
    expect(count(light, /class="dl a"/g)).toBe(1);
    expect(count(light, /class="dl d"/g)).toBe(1);
    expect(text(dark).replace("Dark", "")).toBe(text(light.slice(light.indexOf('class="tp t-light"') + 19)).replace("Light", ""));
  });

  it("marks no preview while the theme follows the system", () => {
    expect(renderToStaticMarkup(<ThemePreviews theme="system" onPick={noop} />)).not.toContain('aria-pressed="true"');
  });

  it("gives the font stack and the size for the root variables", () => {
    expect(codeFontStack("commit")).toMatch(/^"Commit Mono", ui-monospace/);
    expect(codeFontStack("system")).toMatch(/^ui-monospace/);
    expect(codeFontStack("gone")).toBe(codeFontStack("commit"));
    expect([codeSize(12), codeSize(3), codeSize(40), codeSize(13.4), codeSize(Number.NaN)]).toEqual([12, 10, 16, 13, 12]);
  });

  it("keeps the previews in their own theme: each theme class sets the tokens", () => {
    const tokens = readFileSync(join(__dirname, "..", "styles", "tokens.css"), "utf8");
    expect(tokens).toMatch(/:root,\n\.t-light \{/);
    expect(tokens).toMatch(/:root\[data-theme="dark"\],\n\.t-dark \{/);
  });
});

describe("the other pages of Settings", () => {
  const pages = (input = settingsInput) => Object.fromEntries(shellSettings(input).flatMap((g) => g.pages).map((p) => [p.id, p]));

  it("puts the pages of a product in Products, between App and Connections", () => {
    const groups = shellSettings({ ...settingsInput, products: CODE.settings });
    expect(groups.map((g) => g.name)).toEqual(["Workspace", "App", "Products", "Connections"]);
    expect(groups[2].pages.map((p) => p.id)).toEqual(["code"]);
  });

  it("gives each page of the shell an icon", () => {
    expect(Object.values(pages()).map((p) => p.icon)).toEqual(["chart", "clock", "contrast", "bell", "monitor", "plug", "server"]);
  });

  it("has a switch for each notification, or says that the build has none", () => {
    expect(pages().notifications.rows.map((r) => r.control)).toEqual([
      { kind: "switch", key: "notifications.asks", default: true },
      { kind: "switch", key: "notifications.done", default: false },
    ]);
    expect(pages({ ...settingsInput, notifications: false }).notifications.rows.map((r) => r.control)).toEqual([
      { kind: "value", text: "Not available in this build" },
      { kind: "value", text: "Not available in this build" },
    ]);
  });

  it("has the version, the send key, and the keyboard shortcuts on the Desktop app page", () => {
    const rows = pages().desktop.rows;
    expect(rows.slice(0, 2).map((r) => r.title)).toEqual(["Version", "Send"]);
    expect(rows[0].control).toEqual({ kind: "value", text: "0.1.0" });
    expect(rows.find((r) => r.head)?.head).toBe("Keyboard shortcuts");
    expect(rows.map((r) => r.title)).toEqual(expect.arrayContaining(["Settings", "Inspector", "New thread"]));
  });

  it("lists the shortcuts of the commands of a product", () => {
    const rows = pages({ ...settingsInput, commands: CODE.commands }).desktop.rows;
    expect(rows.find((r) => r.title === "Add project")).toMatchObject({ sentence: "A command of Helyx Code.", control: { kind: "key", keys: "⌘O" } });
  });

  it("has the defaults of a new thread and the providers on the Providers page", () => {
    const rows = pages({ ...settingsInput, state: { ...STATE, providers: PROVIDERS } }).providers.rows;
    expect(rows.map((r) => r.title)).toEqual(["Default model", "Default thinking level", "OpenAI", "Kestrel", "Tessera"]);
    const options = (rows[0].control as { options: { value: string }[] }).options.map((o) => o.value);
    expect(options).toContain("openai/gpt-5.1");
    expect(options).not.toContain("openai/gpt-4.1");
  });

  it("has a way to draft a scheduled task", () => {
    expect(pages().scheduled.rows[0].control).toEqual({ kind: "button", label: "Draft a scheduled task", command: "schedule.draft" });
  });

  it("declares the default of each preference", () => {
    const defaults = prefDefaults(shellSettings(settingsInput) as Parameters<typeof prefDefaults>[0]);
    expect(defaults).toMatchObject({ "appearance.theme": "system", "appearance.codeFont": "commit", "appearance.codeSize": 12, "notifications.asks": true, "keyboard.send": "enter" });
  });
});

describe("the Usage page", () => {
  const threads = [
    thread({ session: "a", model: "kestrel/large-4", status: "running", active_at: NOW - 60 }),
    thread({ session: "b", model: "kestrel/large-4", status: "waiting", active_at: NOW - 3600 }),
    thread({ session: "c", model: "openai/gpt-5.1", active_at: NOW - 2 * 86_400 }),
    thread({ session: "old", model: "openai/gpt-4.1", active_at: NOW - 30 * 86_400 }),
  ];

  it("reads the context of a thread as a part of its window", () => {
    expect(contextUse({ context_tokens: 152_000, context_window: 400_000 })).toEqual({ tokens: 152_000, window: 400_000, percent: 38 });
    expect(contextUse({ context_tokens: 500_000, context_window: 400_000 })?.percent).toBe(100);
    expect(contextUse({ context_tokens: 10, context_window: 0 })).toBeNull();
    expect(contextUse(null)).toBeNull();
  });

  it("counts the threads of the last 7 days by model", () => {
    expect(weekUse(threads, NOW)).toEqual({ threads: 3, running: 1, waiting: 1, models: [{ model: "kestrel/large-4", threads: 2 }, { model: "openai/gpt-5.1", threads: 1 }] });
    expect(weekUse([], NOW)).toEqual({ threads: 0, running: 0, waiting: 0, models: [] });
  });

  it("reads the open thread of the snapshot", () => {
    const open = state({ threads: [thread({ session: "s1", title: "Wire checkpoints" })], followed: view([], { usage: { context_tokens: 100_000, context_window: 200_000 } }) });
    expect(sessionUse(open)).toEqual({ title: "Wire checkpoints", context: { tokens: 100_000, window: 200_000, percent: 50 } });
    expect(sessionUse(state())).toBeNull();
  });

  it("draws the two meters and the models, and says that it has no cost", () => {
    const html = renderToStaticMarkup(<Usage session={{ title: "Wire checkpoints", context: contextUse({ context_tokens: 152_000, context_window: 400_000 }) }} week={weekUse(threads, NOW)} nameOf={(ref) => CATALOG.find((m) => m.ref === ref)?.name ?? ref} />);
    inOrder(html, ["Context of this thread", "38", "Wire checkpoints", 'style="width:38%"', "152k used", "400k window", "This week", "1 running · 1 waiting for you", "Kestrel Large 4", "2 threads", "GPT-5.1", "1 thread"]);
    expect(html).toContain("does not send token totals or cost");
    expect(html).not.toMatch(/\$|USD/);
  });

  it("draws an empty state with no thread", () => {
    const html = renderToStaticMarkup(<Usage session={null} week={weekUse([], NOW)} nameOf={(ref) => ref} />);
    expect(html).toContain("No thread is open.");
    expect(html).toContain("No thread had activity in the last 7 days.");
  });
});

describe("the notices of a snapshot", () => {
  const before = [thread({ session: "a", status: "running" }), thread({ session: "b", status: "running" }), thread({ session: "c" })];

  it("finds a thread that now waits for you, and a turn that ended", () => {
    const after = [thread({ session: "a", title: "Fix", status: "waiting" }), thread({ session: "b", title: "Build", status: "idle" }), thread({ session: "c" }), thread({ session: "new", status: "waiting" })];
    expect(noticesOf(before, after)).toEqual([
      { kind: "asks", session: "a", title: "Fix" },
      { kind: "done", session: "b", title: "Build" },
    ]);
  });

  it("gives no notice for a subagent, and none when nothing changed", () => {
    expect(noticesOf(before, before)).toEqual([]);
    const child = [thread({ session: "a", status: "waiting", parent: { session: "x", kind: "child" } })];
    expect(noticesOf(before, child)).toEqual([]);
  });
});

describe("the shell sources", () => {
  const dir = join(__dirname, "..", "shell");
  const sources = readdirSync(dir)
    .filter((f) => f !== "icons.tsx")
    .map((f) => [f, readFileSync(join(dir, f), "utf8")] as const);
  const css = readFileSync(join(dir, "..", "styles", "app.css"), "utf8");
  const tokens = readFileSync(join(dir, "..", "styles", "tokens.css"), "utf8");

  it("hold no assumption of the coding product", () => {
    for (const [file, source] of sources) {
      expect(source, file).not.toMatch(/\b(cwd|worktree|workspaces|branch|gitDiff|gitCommit|gitPush|permission_mode|interaction_mode)\b/i);
      expect(source, file).not.toMatch(/products\//);
    }
  });

  it("hold no word of the coding product", () => {
    // The transcript draws the `diff` block of the server, which is a block kind of the wire and not a part of a product.
    const drawsBlocks = new Set(["DiffLines.tsx", "Transcript.tsx"]);
    for (const [file, source] of sources) {
      expect(source, file).not.toMatch(/\b(git|worktree|branch|checkout|commit|permissions?)\b/i);
      // `.push(` adds to a list. No other use of the word is in the shell.
      expect(source.replace(/\.push\(/g, ".add("), file).not.toMatch(/\bpush\b/i);
      if (!drawsBlocks.has(file)) expect(source, file).not.toMatch(/\bdiff\b/i);
    }
  });

  it("hold no checkpoint: the product asks for them and draws their Restore", () => {
    const turns = readFileSync(join(dir, "..", "lib", "turns.ts"), "utf8");
    for (const [file, source] of [...sources, ["lib/turns.ts", turns] as const]) {
      expect(source, file).not.toMatch(/checkpoint/i);
    }
  });

  it("draw no part that only a product can give", () => {
    // `regions.ts` is the contract. Its comments give examples in the words of a product.
    for (const [file, source] of sources.filter(([f]) => f.endsWith(".tsx"))) {
      expect(source, file).not.toMatch(/Projects|Add project|\bBuild\b|"Plan"|Accept edits|Full access|"Code"/);
    }
  });

  it("hold no Plugins and Skills surface, in the shell and in the product", () => {
    const walk = (at: string): string[] => readdirSync(at).flatMap((f) => (statSync(join(at, f)).isDirectory() ? (f === "__tests__" ? [] : walk(join(at, f))) : [join(at, f)]));
    for (const file of walk(join(dir, ".."))) {
      expect(readFileSync(file, "utf8"), file).not.toMatch(/plugins?\s*(&|&amp;|and)\s*skills?/i);
    }
  });

  it("use no blur", () => {
    expect(css).not.toMatch(/backdrop-filter|blur\(/);
  });

  it("have the tokens of version 2 in the light theme and in the dark theme", () => {
    for (const token of ["--tray", "--live", "--seg-on", "--scrim", "--dot", "--shadow-hero"]) {
      expect(count(tokens, new RegExp(`^\\s*${token}:`, "gm")), token).toBe(2);
    }
  });

  it("have the sizes of version 2", () => {
    expect(css).toMatch(/\.sidebar \{[^}]*width: 260px/);
    expect(css).toMatch(/\.rail \{[^}]*width: 264px/);
    expect(css).toMatch(/@media \(max-width: 1100px\) \{ \.rail \{ display: none; \} \}/);
    expect(css).toMatch(/\.mp \{[^}]*width: min\(462px[^}]*height: 348px[^}]*grid-template-columns: 44px minmax\(0, 250px\) minmax\(0, 1fr\)/);
    expect(css).toMatch(/\.dialog \{[^}]*width: min\(820px[^}]*height: min\(560px/);
    expect(css).toMatch(/\.modal-scrim \{[^}]*background: var\(--scrim\)/);
    expect(css).toMatch(/\.hero \{[^}]*align-items: center; justify-content: center/);
    expect(css).toMatch(/\.c-target \{[^}]*background: var\(--tray\)/);
  });
});
