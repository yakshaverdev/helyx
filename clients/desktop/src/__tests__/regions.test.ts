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
const NoView = () => null;

/** A second product: the shell knows nothing of its words. */
const crm: Product = {
  id: "crm",
  name: "Personal CRM",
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

describe("the six regions", () => {
  it("has six named regions", () => {
    expect(REGIONS).toEqual(["stageView", "threadFacets", "contextStrip", "inspector", "settings", "commands"]);
  });

  it("puts each contribution of a product in its region", () => {
    const registry = createRegistry([crm]);
    for (const region of REGIONS) expect(isEmpty(registry, region)).toBe(false);
    expect(registry.stageView.map((v) => v.id)).toEqual(["contacts"]);
    expect(registry.inspector.map((c) => c.id)).toEqual(["records", "note"]);
    expect(registry.settings).toEqual([{ name: "Personal CRM", pages: crm.settings }]);
    expect(registry.commands.map((g) => g.name)).toEqual(["Personal CRM"]);
  });

  it("holds 8 Inspector rows at most", () => {
    expect(INSPECTOR_ROWS).toBe(8);
  });
});

describe("the Zero Rule: a region with no contribution draws nothing", () => {
  const t = thread({ session: "t1" });

  it("is empty in each region", () => {
    for (const region of REGIONS) expect(isEmpty(EMPTY, region)).toBe(true);
  });

  it("gives no facet line, no fact, no mode, and no turn fact", () => {
    expect(rowFacets(EMPTY, t, api)).toEqual([]);
    expect(threadFacts(EMPTY, t, state())).toEqual([]);
    expect(stripModes(EMPTY)).toEqual([]);
    expect(turnFacts(EMPTY, foldTurns([user("u", "x")], new Set(), false)[0], api)).toEqual([]);
    expect(pathOpener(EMPTY)).toBeNull();
    expect(inspectorBlocks(EMPTY).size).toBe(0);
  });

  it("starts a thread with the request of the shell only", () => {
    expect(initialStripValues(EMPTY, { state: state(), pref })).toEqual({});
    expect(applyStrip(EMPTY, { state: state(), values: {}, pref }, REQUEST)).toEqual(REQUEST);
  });

  it("shows the shell commands only", () => {
    expect(visibleCommands(SHELL, EMPTY, api)).toEqual([SHELL]);
  });
});

describe("thread facets", () => {
  const registry = createRegistry([crm]);

  it("shows a facet in a row only when it differs from the default of the group", () => {
    expect(rowFacets(registry, thread({ session: "t-vip" }), api).map((f) => f.value)).toEqual(["VIP"]);
    expect(rowFacets(registry, thread({ session: "t-all" }), api)).toEqual([]);
  });

  it("gives each fact of a thread to its Context strip", () => {
    expect(threadFacts(registry, thread({ session: "t-all" }), state()).map((f) => [f.key, f.value])).toEqual([
      ["list", "All contacts"],
      ["owner", "Amara"],
    ]);
  });
});

describe("the Context strip", () => {
  const registry = createRegistry([crm]);
  const ctx = { state: state(), pref };

  it("starts each item at its initial value, and a given value wins", () => {
    expect(initialStripValues(registry, ctx)).toEqual({ list: "all", notify: "off", access: "read" });
    expect(initialStripValues(registry, ctx, { access: "write" }).access).toBe("write");
  });

  it("folds the values into the start request, and each mode into `modes`", () => {
    const request = applyStrip(registry, { ...ctx, values: { list: "all", notify: "off", access: "write" } }, REQUEST);
    expect(request.prompt).toBe("[all] Do it");
    expect(request.modes).toEqual({ access: "write" });
  });

  it("declares the modes of a session as data", () => {
    const [mode] = stripModes(registry);
    expect(mode.key).toBe("access");
    expect(mode.options.filter((o) => o.elevated).map((o) => o.id)).toEqual(["write"]);
  });
});

describe("the Inspector, the Settings, and the Commands", () => {
  const registry = createRegistry([crm]);

  it("lets a product say what changed in a turn in its own words", () => {
    const turns = foldTurns([user("u1", "a"), text("a1", "b"), user("u2", "c"), text("a2", "d")], new Set(), false);
    expect(turnFacts(registry, turns[0], api)).toEqual([{ id: "records", text: "4 records changed" }]);
    expect(turnFacts(registry, turns[1], api)).toEqual([]);
  });

  it("finds the contribution that opens a path, and the blocks that the Inspector shows", () => {
    expect(pathOpener(registry)?.id).toBe("note");
    expect([...inspectorBlocks(registry)]).toEqual(["todo"]);
  });

  it("hides a command whose `when` is false, and puts the shell group first", () => {
    const groups = visibleCommands(SHELL, registry, api);
    expect(groups.map((g) => [g.name, g.commands.map((c) => c.id)])).toEqual([
      ["Helyx", ["thread.new"]],
      ["Personal CRM", ["crm.contacts"]],
    ]);
  });

  it("takes the default of each preference from its settings row", () => {
    const defaults = prefDefaults(registry.settings);
    expect(defaults).toEqual({ "crm.view": "table" });
    expect(readPref(defaults, defaults, "crm.view")).toBe("table");
    expect(readPref({ "crm.view": "board" }, defaults, "crm.view")).toBe("board");
    expect(readPref({ "crm.view": 5 }, defaults, "crm.view")).toBe("table");
  });

  it("searches the rows of all pages, each with its group and its page", () => {
    const hits = searchSettings(registry.settings, "view");
    expect(hits.map((h) => [h.group, h.page.name, h.row.title])).toEqual([["Personal CRM", "Lists", "Default view"]]);
    expect(searchSettings(registry.settings, "  ")).toEqual([]);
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

  it("gives the fallback when the code of a contribution throws", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    expect(safely(boom, "fallback")).toBe("fallback");
    expect(warn).toHaveBeenCalled();
    warn.mockRestore();
  });

  it("draws the good contributions and leaves the failed ones out", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const registry = createRegistry([broken, crm]);
    const t = thread({ session: "t-vip" });
    expect(rowFacets(registry, t, api).map((f) => f.key)).toEqual(["list"]);
    expect(threadFacts(registry, t, state()).map((f) => f.key)).toEqual(["list", "owner"]);
    expect(initialStripValues(registry, { state: state(), pref })).toEqual({ list: "all", notify: "off", access: "read" });
    expect(applyStrip(registry, { state: state(), values: { list: "all" }, pref }, REQUEST).prompt).toBe("[all] Do it");
    expect(turnFacts(registry, foldTurns([user("u", "x")], new Set(), false)[0], api)).toEqual([{ id: "records", text: "4 records changed" }]);
    expect(visibleCommands(SHELL, registry, api).flatMap((g) => g.commands.map((c) => c.id))).toEqual(["thread.new", "crm.contacts"]);
    warn.mockRestore();
  });
});
