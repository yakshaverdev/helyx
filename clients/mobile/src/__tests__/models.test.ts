import { describe, expect, it } from "vitest";
import { MOCK_PROVIDERS } from "../lib/mock";
import {
  EMPTY_MODEL_MEMORY,
  RECENT_TAB,
  effortFor,
  effortLevels,
  formatContext,
  modelCatalog,
  parseModelMemory,
  pickerSections,
  providerEntries,
  providerStates,
  searchModels,
  showRail,
  togglePin,
  touchRecent,
  withThreadModels,
} from "../lib/models";

const catalog = modelCatalog(MOCK_PROVIDERS);

describe("the catalog", () => {
  it("lists the models of available providers and drops the test provider", () => {
    expect(catalog.some((m) => m.provider === "fake")).toBe(false);
    expect(catalog.some((m) => m.provider === "lumen")).toBe(false);
    expect(catalog[0]).toMatchObject({ ref: "kestrel/large-4", name: "Kestrel Large 4", context: 1_000_000, efforts: ["low", "medium", "high", "max"] });
  });

  it("shows the provider row only with more than two providers", () => {
    const entries = providerEntries(MOCK_PROVIDERS);
    expect(entries.map((e) => e.id)).toEqual(["kestrel", "orrery", "tessera", "local"]);
    expect(showRail(entries)).toBe(true);
    expect(showRail(entries.slice(0, 2))).toBe(false);
    expect(entries[0].billing).toBe("Subscription");
    expect(entries[2].billing).toBe("Pay per token");
  });

  it("says the state of every provider for Settings", () => {
    const lumen = providerStates(MOCK_PROVIDERS).find((p) => p.id === "lumen");
    expect(lumen?.state).toBe("Not installed on the server.");
  });
});

describe("search", () => {
  it("matches each word against the model and the provider name", () => {
    expect(searchModels(catalog, "orrery flash").map((m) => m.ref)).toEqual(["orrery/flash-2"]);
    expect(searchModels(catalog, "code mini").map((m) => m.ref)).toEqual(["tessera/code-mini"]);
    expect(searchModels(catalog, "   ")).toHaveLength(catalog.length);
  });

  it("shows one mixed list while the query has text", () => {
    const s = pickerSections({ catalog, memory: EMPTY_MODEL_MEMORY, query: "4", tab: "orrery", rail: true });
    expect(s).toHaveLength(1);
    expect(s[0].showProvider).toBe(true);
    expect(s[0].models.every((m) => m.name.includes("4"))).toBe(true);
  });
});

describe("recent and pinned", () => {
  it("shows pinned models first, then recent ones, by default", () => {
    let memory = touchRecent(EMPTY_MODEL_MEMORY, "orrery/pro-2");
    memory = touchRecent(memory, "kestrel/large-4");
    memory = togglePin(memory, "tessera/code-3");
    const s = pickerSections({ catalog, memory, query: "", tab: RECENT_TAB, rail: true });
    expect(s.map((x) => x.label)).toEqual(["Pinned", "Recent"]);
    expect(s[0].models.map((m) => m.ref)).toEqual(["tessera/code-3"]);
    expect(s[1].models.map((m) => m.ref)).toEqual(["kestrel/large-4", "orrery/pro-2"]);
  });

  it("filters to one provider on its tab", () => {
    const s = pickerSections({ catalog, memory: EMPTY_MODEL_MEMORY, query: "", tab: "tessera", rail: true });
    expect(s[0].models.map((m) => m.ref)).toEqual(["tessera/code-3", "tessera/code-mini"]);
    expect(s[0].showProvider).toBe(false);
  });

  it("unpins on a second toggle and keeps the recent list short", () => {
    expect(togglePin(togglePin(EMPTY_MODEL_MEMORY, "a/b"), "a/b").pinned).toEqual([]);
    let memory = EMPTY_MODEL_MEMORY;
    for (let i = 0; i < 10; i++) memory = touchRecent(memory, `p/m${i}`);
    expect(memory.recent).toHaveLength(6);
    expect(memory.recent[0]).toBe("p/m9");
  });

  it("fills the recent list from the threads", () => {
    const memory = withThreadModels(EMPTY_MODEL_MEMORY, [
      { model: "orrery/pro-2", activeAt: 1 },
      { model: "kestrel/large-4", activeAt: 2 },
    ]);
    expect(memory.recent).toEqual(["kestrel/large-4", "orrery/pro-2"]);
  });

  it("reads back a damaged memory as empty", () => {
    expect(parseModelMemory("{not json")).toEqual(EMPTY_MODEL_MEMORY);
    expect(parseModelMemory(JSON.stringify({ pinned: ["a/b", 3] }))).toEqual({ pinned: ["a/b"], recent: [] });
  });
});

describe("effort", () => {
  it("gives the levels of the current model, none for a model without them", () => {
    expect(effortLevels(catalog, "orrery/pro-2")).toEqual(["minimal", "low", "medium", "high"]);
    expect(effortLevels(catalog, "orrery/flash-2")).toEqual([]);
    expect(effortLevels(catalog, "nope/x")).toEqual([]);
  });

  it("keeps a wanted level the model has, else uses its default", () => {
    const large = catalog.find((m) => m.ref === "kestrel/large-4");
    expect(effortFor(large, "max")).toBe("max");
    expect(effortFor(large, "minimal")).toBe("high");
    expect(effortFor(catalog.find((m) => m.ref === "kestrel/small-4"), "high")).toBeNull();
  });

  it("formats context sizes", () => {
    expect(formatContext(1_000_000)).toBe("1M");
    expect(formatContext(400_000)).toBe("400k");
  });
});
