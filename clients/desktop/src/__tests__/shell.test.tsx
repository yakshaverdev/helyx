// The shell with zero contributions, and with Helyx Code, drawn to markup.

import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { sidebarSections } from "../lib/attention";
import { codingAgent } from "../products/coding_agent";
import { ContextStrip } from "../shell/ContextStrip";
import { InspectorCard } from "../shell/Inspector";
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
