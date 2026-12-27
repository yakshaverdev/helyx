import { describe, expect, it, vi } from "vitest";
import { foldTurns } from "../lib/turns";
import { readPref } from "../lib/prefs";
import type { StartRequest } from "../lib/types";
import {
  INSPECTOR_ROWS,
  REGIONS,
  applyStrip,
  createRegistry,
  initialStripValues,
  inspectorBlocks,
  isEmpty,
  pathOpener,
  prefDefaults,
  rowFacets,
  safely,
  searchSettings,
  stripModes,
  threadFacts,
  turnFacts,
  visibleCommands,
  type CommandGroup,
  type Product,
  type ShellApi,
} from "../shell/regions";
import { state, text, thread, user } from "./fixtures";

const EMPTY = createRegistry([]);
const REQUEST: StartRequest = { prompt: "Do it", model: "kestrel/large-4", effort: null };
const SHELL: CommandGroup = { name: "Helyx", commands: [{ id: "thread.new", title: "New thread", run: () => {} }] };
const pref = <T,>(key: string) => ({ "crm.view": "table" } as Record<string, unknown>)[key] as T;
const api = { state: state(), pref, thread: null } as unknown as ShellApi;
const ctx = () => ({ state: state(), pref });
const NoView = () => null;

/** A second product: the shell knows nothing of its words. */
const crm: Product = {
  id: "crm",
  name: "Personal CRM",
  screens: [{ id: "people", title: "People", icon: "table", component: NoView }],
  stageView: [{ id: "contacts", title: "Contacts", icon: "table", count: () => 48, component: NoView }],
  threadFacets: [
    { key: "list", label: "List", value: (t) => (t.session === "t-vip" ? "VIP" : "All contacts"), groupDefault: () => "All contacts" },
    { key: "owner", label: "Owner", value: () => "Amara" },
  ],
  contextStrip: [
    { key: "list", kind: "pick", label: "List", options: () => [{ value: "all", label: "All contacts" }], initial: () => "all", apply: (values, request) => ({ ...request, prompt: `[${values.list}] ${request.prompt}` }) },
    { key: "notify", kind: "toggle", label: "Notify", initial: () => "off" },
    { key: "access", kind: "mode", label: "Access", options: [{ id: "read", label: "Read", detail: "" }, { id: "write", label: "Write", detail: "", elevated: true }], initial: () => "read" },
  ],
  inspector: [
    { id: "records", label: "Records", icon: "table", detail: { kind: "sheets", sheets: () => [], empty: "None" }, turnFact: (turn) => (turn.index === 1 ? { text: "4 records changed" } : null), showsBlocks: ["todo"] },
    { id: "note", label: "Note", icon: "file", detail: NoView, opensPaths: true },
  ],
  settings: [{ id: "crm-lists", name: "Lists", lede: "How lists look.", rows: [{ title: "Default view", sentence: "A list opens in this view.", control: { kind: "select", key: "crm.view", default: "table", options: [] } }] }],
  commands: [
    { id: "crm.contacts", title: "Go to Contacts", shortcut: "⌘1", run: () => {} },
    { id: "crm.merge", title: "Merge the selection", when: () => false, run: () => {} },
  ],
};

const REGISTRY = createRegistry([crm]);

describe("the regions and the Zero Rule", () => {
  it("registers each product contribution across the regions within the 8-row inspector cap", () => {
    expect(REGIONS).toEqual(["screens", "stageView", "threadFacets", "contextStrip", "inspector", "settings", "commands"]);
    expect(INSPECTOR_ROWS).toBe(8);
    expect(EMPTY.workspace).toBe("canvas");
    expect(createRegistry([{ id: "t", name: "T", workspace: "threads" }]).workspace).toBe("threads");
    for (const region of REGIONS) expect(isEmpty(REGISTRY, region), region).toBe(false);
    expect(REGISTRY.screens.map((s) => s.id)).toEqual(["people"]);
    expect(REGISTRY.stageView.map((v) => v.id)).toEqual(["contacts"]);
    expect(REGISTRY.inspector.map((c) => c.id)).toEqual(["records", "note"]);
    expect(REGISTRY.settings).toEqual([{ name: "Personal CRM", pages: crm.settings }]);
    expect(REGISTRY.commands.map((g) => g.name)).toEqual(["Personal CRM"]);
  });

  it("draws nothing in any region and falls back to shell defaults when empty", () => {
    const t = thread({ session: "t1" });
    for (const region of REGIONS) expect(isEmpty(EMPTY, region), region).toBe(true);
    expect(rowFacets(EMPTY, t, api)).toEqual([]);
    expect(threadFacts(EMPTY, t, state())).toEqual([]);
    expect(stripModes(EMPTY)).toEqual([]);
    expect(turnFacts(EMPTY, foldTurns([user("u", "x")], new Set(), false)[0], api)).toEqual([]);
    expect(pathOpener(EMPTY)).toBeNull();
    expect(inspectorBlocks(EMPTY).size).toBe(0);
    expect(initialStripValues(EMPTY, ctx())).toEqual({});
    expect(applyStrip(EMPTY, { ...ctx(), values: {} }, REQUEST)).toEqual(REQUEST);
    expect(visibleCommands(SHELL, EMPTY, api)).toEqual([SHELL]);
  });
});

describe("product contributions", () => {
  it("shows row facets only when differing from groupDefault, and exposes all thread facts", () => {
    expect(rowFacets(REGISTRY, thread({ session: "t-vip" }), api).map((f) => f.value)).toEqual(["VIP"]);
    expect(rowFacets(REGISTRY, thread({ session: "t-all" }), api)).toEqual([]);
    expect(threadFacts(REGISTRY, thread({ session: "t-all" }), state()).map((f) => [f.key, f.value])).toEqual([
      ["list", "All contacts"],
      ["owner", "Amara"],
    ]);
  });

  it("initializes context strip values with overrides, applies them to start requests, and exposes modes", () => {
    expect(initialStripValues(REGISTRY, ctx())).toEqual({ list: "all", notify: "off", access: "read" });
    expect(initialStripValues(REGISTRY, ctx(), { access: "write" }).access).toBe("write");
    const request = applyStrip(REGISTRY, { ...ctx(), values: { list: "all", notify: "off", access: "write" } }, REQUEST);
    expect(request.prompt).toBe("[all] Do it");
    expect(request.modes).toEqual({ access: "write" });
    const [mode] = stripModes(REGISTRY);
    expect(mode.key).toBe("access");
    expect(mode.options.filter((o) => o.elevated).map((o) => o.id)).toEqual(["write"]);
  });

  it("surfaces inspector turn facts, path opener, blocks, and filtered commands with shell first", () => {
    const turns = foldTurns([user("u1", "a"), text("a1", "b"), user("u2", "c"), text("a2", "d")], new Set(), false);
    expect(turnFacts(REGISTRY, turns[0], api)).toEqual([{ id: "records", text: "4 records changed" }]);
    expect(turnFacts(REGISTRY, turns[1], api)).toEqual([]);
    expect(pathOpener(REGISTRY)?.id).toBe("note");
    expect([...inspectorBlocks(REGISTRY)]).toEqual(["todo"]);
    expect(visibleCommands(SHELL, REGISTRY, api).map((g) => [g.name, g.commands.map((c) => c.id)])).toEqual([
      ["Helyx", ["thread.new"]],
      ["Personal CRM", ["crm.contacts"]],
    ]);
  });

  it("derives preference defaults with type checks and searches settings across pages", () => {
    const defaults = prefDefaults(REGISTRY.settings);
    expect(defaults).toEqual({ "crm.view": "table" });
    const cases: [string, Record<string, unknown>, string][] = [
      ["default", defaults, "table"],
      ["override", { "crm.view": "board" }, "board"],
      ["wrong type", { "crm.view": 5 }, "table"],
    ];
    for (const [label, stored, want] of cases) expect(readPref(stored, defaults, "crm.view"), label).toBe(want);
    expect(searchSettings(REGISTRY.settings, "view").map((h) => [h.group, h.page.name, h.row.title])).toEqual([["Personal CRM", "Lists", "Default view"]]);
    expect(searchSettings(REGISTRY.settings, "  ")).toEqual([]);
  });
});

describe("safe mode: a failing contribution never breaks the shell", () => {
  const boom = () => {
    throw new Error("the product failed");
  };
  const broken: Product = {
    id: "broken",
    name: "Broken",
    threadFacets: [{ key: "bad", label: "Bad", value: boom, groupDefault: boom }],
    contextStrip: [{ key: "bad", kind: "pick", label: "Bad", options: boom, initial: boom, apply: boom }],
    inspector: [{ id: "bad", label: "Bad", icon: "file", detail: NoView, turnFact: boom }],
    commands: [{ id: "bad", title: "Bad", when: boom, run: boom }],
  };

  it("returns fallbacks via safely and isolates throwing product contributions", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      expect(safely(boom, "fallback")).toBe("fallback");
      expect(warn).toHaveBeenCalled();
      const registry = createRegistry([broken, crm]);
      const t = thread({ session: "t-vip" });
      expect(rowFacets(registry, t, api).map((f) => f.key)).toEqual(["list"]);
      expect(threadFacts(registry, t, state()).map((f) => f.key)).toEqual(["list", "owner"]);
      expect(initialStripValues(registry, ctx())).toEqual({ list: "all", notify: "off", access: "read" });
      expect(applyStrip(registry, { ...ctx(), values: { list: "all" } }, REQUEST).prompt).toBe("[all] Do it");
      expect(turnFacts(registry, foldTurns([user("u", "x")], new Set(), false)[0], api)).toEqual([{ id: "records", text: "4 records changed" }]);
      expect(visibleCommands(SHELL, registry, api).flatMap((g) => g.commands.map((c) => c.id))).toEqual(["thread.new", "crm.contacts"]);
    } finally {
      warn.mockRestore();
    }
  });
});
