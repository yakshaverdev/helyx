// The shell with zero contributions, and with Helyx Code, drawn to markup.

import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { sidebarSections } from "../lib/attention";
import { codingAgent } from "../products/coding_agent";
import { ContextStrip } from "../shell/ContextStrip";
import { BrandMark } from "../shell/BrandMark";
import { InspectorCard } from "../shell/Inspector";
import { ModelPicker } from "../shell/ModelPicker";
import { ProviderIcon } from "../shell/providerIcons";
import { createRegistry, rowFacets, threadFacts, visibleCommands } from "../shell/regions";
import { shellSettings } from "../shell/settingsPages";
import { Sidebar } from "../shell/Sidebar";
import { Titlebar } from "../shell/Titlebar";
import type { ShellApi } from "../shell/regions";
import { NOW, state, thread } from "./fixtures";

const BARE = createRegistry([]);
const CODE = createRegistry([codingAgent]);
const PREFS: Record<string, unknown> = { "code.worktree": "worktree", "code.permission": "auto_accept_edits", "code.base": "main" };
const pref = <T,>(key: string) => PREFS[key] as T;
const noop = () => {};

const PROJECTS = [
  { id: "/code/helyx", name: "helyx" },
  { id: "/code/ledger-api", name: "ledger-api" },
];
const THREADS = [
  thread({ session: "ask", title: "Fix the race", project: "/code/helyx", status: "waiting" }),
  thread({ session: "wt", title: "Wire checkpoints", project: "/code/helyx" }),
  thread({ session: "main", title: "Callback retries", project: "/code/ledger-api" }),
];
const STATE = state({ projects: PROJECTS, threads: THREADS }, { ask: { worktree: true, branch: "wt/race" }, wt: { worktree: true, branch: "wt/checkpoints" }, main: { worktree: false, branch: "main" } });

function sidebar(registry: typeof BARE) {
  const api = { state: STATE, pref, thread: null, view: null, turns: [] } as unknown as ShellApi;
  const commands = visibleCommands({ name: "Helyx", commands: [] }, registry, api).flatMap((g) => g.commands);
  return renderToStaticMarkup(
    <Sidebar
      sections={sidebarSections(THREADS, PROJECTS, NOW)}
      projects={PROJECTS}
      selected="wt"
      now={NOW}
      onSelect={noop}
      onMark={noop}
      onSearch={noop}
      onNewIn={noop}
      facetsOf={(t) => rowFacets(registry, t, { state: STATE, pref })}
      headCommands={commands.filter((c) => c.sidebar)}
      onCommand={noop}
      views={[]}
      openView={null}
      onView={noop}
    />,
  );
}

function titlebar(inspector: { open: boolean; toggle: () => void } | null) {
  return renderToStaticMarkup(
    <Titlebar inset={false} plain={false} place="helyx" title="Wire checkpoints" signal={null} sidebarOpen onToggleSidebar={noop} onNewThread={noop} inspector={inspector} onSettings={noop} />,
  );
}

describe("the bare shell", () => {
  it("draws no Context strip", () => {
    expect(renderToStaticMarkup(<ContextStrip registry={BARE} picking={null} facts={[]} modes={{}} onMode={noop} />)).toBe("");
    expect(renderToStaticMarkup(<ContextStrip registry={BARE} picking={{ ctx: { state: STATE, values: {}, pref }, set: noop, run: noop }} facts={[]} modes={{}} onMode={noop} />)).toBe("");
  });

  it("draws no Inspector card and no Inspector toggle", () => {
    expect(renderToStaticMarkup(<InspectorCard rows={[]} onOpen={noop} />)).toBe("");
    expect(titlebar(null)).not.toContain("Inspector");
  });

  it("draws one line for each thread row, and no command of a product", () => {
    const html = sidebar(BARE);
    expect(html).not.toContain("facet");
    expect(html).not.toContain("Add project");
    expect(html).not.toContain('aria-label="Views"');
  });

  it("has the shell settings groups only", () => {
    const groups = shellSettings({ state: STATE, catalog: [], commands: [], preview: false, now: NOW, copy: noop, reveal: noop });
    expect(groups.map((g) => g.name)).toEqual(["General", "Agent", "Server"]);
  });
});

describe("the sidebar", () => {
  const html = sidebar(CODE);

  it("is one list: the queue, then the project groups, with no mode toggle and no footer button", () => {
    expect(html.indexOf("Needs you")).toBeLessThan(html.indexOf("ledger-api</span>"));
    expect(html).not.toMatch(/Inbox|Projects<|Welcome|Recent/);
    expect(html.match(/Add project/g)).toHaveLength(2); // the label and the title of one icon button
  });

  it("shows a second line only for a facet that differs from the default of the group", () => {
    expect(html.match(/class="facet"/g)).toHaveLength(1);
    expect(html).toContain("main checkout");
    expect(html).not.toContain("wt/checkpoints");
  });

  it("shows the project of a thread in the queue in place of its time", () => {
    const queue = html.slice(html.indexOf("Needs you"), html.indexOf("grp-wrap"));
    expect(queue).toContain("Fix the race");
    expect(queue).toContain(">helyx<");
  });
});

describe("the provider logos", () => {
  const logo = (id: string) => renderToStaticMarkup(<ProviderIcon id={id} />);

  it("shows the official logo of the vendor for a harness and for its API", () => {
    expect(logo("claude-code")).toContain("#D97757");
    expect(logo("claude-code")).toBe(logo("anthropic"));
    expect(logo("codex")).toBe(logo("openai"));
    expect(logo("grok-build")).toBe(logo("grok"));
    const logos = ["claude-code", "codex", "antigravity", "grok-build", "opencode", "openrouter"].map(logo);
    expect(new Set(logos).size).toBe(6);
    logos.forEach((html) => expect(html).not.toContain("plug"));
  });

  it("shows a plug for a provider with no known logo", () => {
    expect(logo("custom")).toContain("plug");
    expect(logo("local")).toBe(logo("custom"));
  });

  it("shows in the rail of the model popover, on rows of one line with no billing text", () => {
    const entry = (id: string, name: string) => ({ id, name, count: 1, billing: "Subscription", limit: null, limited: false });
    const providers = [entry("claude-code", "Claude Code"), entry("codex", "Codex"), { ...entry("custom", "My server"), limit: "Limit reached", limited: true }];
    const html = renderToStaticMarkup(<ModelPicker catalog={[]} providers={providers} memory={{ pinned: [], recent: [] }} current={null} onPick={noop} onPin={noop} onProviders={noop} onClose={noop} />);
    expect(html.match(/class="plogo/g)).toHaveLength(3);
    expect(html.slice(html.indexOf('<div class="rail'), html.indexOf('<div class="mlist')).replace(/<[^>]+>/g, "")).toBe("Recent and pinnedClaude Code1Codex1My server1");
  });

  it("stays out of the sidebar and the titlebar", () => {
    expect(sidebar(CODE)).not.toContain("plogo");
    expect(titlebar(null)).not.toContain("plogo");
  });

  it("is on each provider row of Settings", () => {
    const providers = [{ id: "claude-code", harness: true, available: true, models: ["m"] }];
    const groups = shellSettings({ state: { ...STATE, providers }, catalog: [], commands: [], preview: false, now: NOW, copy: noop, reveal: noop });
    const rows = groups.flatMap((g) => g.pages).find((p) => p.id === "providers")!.rows;
    expect(rows.map((r) => r.provider)).toEqual(["claude-code"]);
  });
});

describe("the mark of Helyx", () => {
  it("is one ink in the chrome and two inks on a brand surface", () => {
    expect(renderToStaticMarkup(<BrandMark />)).toContain('class="brandmark ink"');
    expect(renderToStaticMarkup(<BrandMark tone="brand" />)).toContain('class="brandmark brand"');
  });

  it("uses the micro drawing below 20 px", () => {
    expect(renderToStaticMarkup(<BrandMark size={16} />)).toContain('viewBox="0 0 16 16"');
    expect(renderToStaticMarkup(<BrandMark size={24} />)).toContain('viewBox="0 0 24 24"');
  });
});

describe("the titlebar", () => {
  it("has icon buttons only: no labeled toggle and no status text", () => {
    const html = titlebar({ open: true, toggle: noop });
    expect(html.match(/<button/g)).toHaveLength(4);
    expect(html.replace(/<[^>]+>/g, "")).toBe("helyxWire checkpoints");
  });
});

describe("the Context strip of Helyx Code", () => {
  const t = THREADS[1];

  it("shows pickers before the first prompt", () => {
    const html = renderToStaticMarkup(
      <ContextStrip registry={CODE} picking={{ ctx: { state: STATE, values: { project: "/code/helyx", base: "main", tree: "worktree" }, pref }, set: noop, run: noop }} facts={[]} modes={{ permission: "auto_accept_edits", interaction: "default" }} onMode={noop} />,
    );
    expect(html.match(/<button/g)).toHaveLength(5);
    expect(html).toContain("New worktree");
    expect(html).toContain("Accept edits");
  });

  it("shows the facts as plain text in a thread", () => {
    const html = renderToStaticMarkup(<ContextStrip registry={CODE} picking={null} facts={threadFacts(CODE, t, STATE)} modes={{ permission: "supervised", interaction: "default" }} onMode={noop} />);
    expect(html.match(/<button/g)).toHaveLength(2); // the two mode triggers
    expect(html).toContain("wt/checkpoints");
    expect(html).toContain("sbtn still");
  });

  it("is quiet at a default permission mode and warm at an elevated one", () => {
    const strip = (permission: string) => renderToStaticMarkup(<ContextStrip registry={CODE} picking={null} facts={[]} modes={{ permission }} onMode={noop} />);
    expect(strip("supervised")).not.toContain("elev");
    expect(strip("full_access")).toContain('class="sbtn elev"');
  });

  it("shows no trigger for a mode that the session does not declare", () => {
    const html = renderToStaticMarkup(<ContextStrip registry={CODE} picking={null} facts={[]} modes={{}} onMode={noop} />);
    expect(html).not.toContain("<button");
  });
});

describe("the shell sources", () => {
  const dir = join(__dirname, "..", "shell");
  const sources = readdirSync(dir)
    .filter((f) => f !== "icons.tsx")
    .map((f) => [f, readFileSync(join(dir, f), "utf8")] as const);

  it("hold no assumption of the coding product", () => {
    for (const [file, source] of sources) {
      expect(source, file).not.toMatch(/\b(cwd|worktree|workspaces|branch|gitDiff|gitCommit|gitPush|permission_mode|interaction_mode)\b/i);
      expect(source, file).not.toMatch(/products\//);
    }
  });

  it("use no blur", () => {
    const css = readFileSync(join(dir, "..", "styles", "app.css"), "utf8");
    expect(css).not.toMatch(/backdrop-filter|blur\(/);
  });
});
