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
} from "../lib/models";

const catalog = modelCatalog(MOCK_PROVIDERS);

describe("models", () => {
  it("builds the catalog from available providers, rail rules, billing, and Settings states", () => {
    expect(catalog.some((m) => m.provider === "fake")).toBe(false);
    expect(catalog.some((m) => m.provider === "lumen")).toBe(false);
    expect(catalog[0]).toMatchObject({ ref: "kestrel/large-4", name: "Kestrel Large 4", context: 1_000_000, efforts: ["low", "medium", "high", "max"] });

    const entries = providerEntries(MOCK_PROVIDERS);
    expect(entries.map((e) => e.id)).toEqual(["kestrel", "orrery", "tessera", "local"]);
    expect(showRail(entries)).toBe(true);
    expect(showRail(entries.slice(0, 2))).toBe(false);
    expect(entries[0].billing).toBe("Subscription");
    expect(entries[1].billing).toBe("Managed by provider");
    expect(entries[2].billing).toBe("Pay per token");

    const states = providerStates(MOCK_PROVIDERS);
    expect(states.find((p) => p.id === "orrery")?.state).toBe("Ready · Managed by provider");
    expect(states.find((p) => p.id === "lumen")?.state).toBe("Not installed on the server.");

    // Old server responses (no modelInfo), partial modelInfo, and legacy native binaries (subscription boolean only).
    const compat = providerEntries([
      { id: "old-harness", harness: true, available: true, models: ["m"], modelInfo: [] },
      { id: "old-api", harness: false, available: true, models: ["m"], modelInfo: [] },
      { id: "partial-harness", harness: true, available: true, models: ["m1", "m2"], modelInfo: [{ id: "m1", displayName: "M1", billing: "subscription", contextWindow: null, effortLevels: [], defaultEffort: null }] },
      { id: "legacy-bin-harness", harness: true, available: true, models: ["m"], modelInfo: [{ id: "m", displayName: "M", subscription: true, contextWindow: null, effortLevels: [], defaultEffort: null }] },
      { id: "legacy-bin-api", harness: true, available: true, models: ["m"], modelInfo: [{ id: "m", displayName: "M", subscription: false, contextWindow: null, effortLevels: [], defaultEffort: null }] },
    ]);
    expect(compat.map((e) => [e.id, e.billing])).toEqual([
      ["old-harness", "Managed by provider"],
      ["old-api", "Pay per token"],
      ["partial-harness", "Managed by provider"],
      ["legacy-bin-harness", "Managed by provider"],
      ["legacy-bin-api", "Pay per token"],
    ]);
    expect(providerStates([{ id: "opencode", harness: true, available: true, models: [], modelInfo: [] }])).toEqual([
      { id: "opencode", name: "Opencode", state: "Ready · Managed by provider" },
    ]);

    // Antigravity harness with discovered models flows into Mobile picker cleanly.
    const agy = {
      id: "antigravity",
      harness: true,
      available: true,
      models: ["gemini-4-carbon", "gemini-4-neon"],
      modelInfo: [
        { id: "gemini-4-carbon", displayName: "Gemini 4 Carbon", billing: "unknown" as const, contextWindow: null, effortLevels: ["low", "high"], defaultEffort: "high" },
        { id: "gemini-4-neon", displayName: "Gemini 4 Neon", billing: "unknown" as const, contextWindow: null, effortLevels: ["low", "high"], defaultEffort: "high" },
      ],
    };
    expect(providerEntries([agy])).toEqual([
      { id: "antigravity", name: "Antigravity", count: 2, billing: "Managed by provider", available: true },
    ]);
    expect(modelCatalog([agy]).map((m) => [m.ref, m.name, m.defaultEffort])).toEqual([
      ["antigravity/gemini-4-carbon", "Gemini 4 Carbon", "high"],
      ["antigravity/gemini-4-neon", "Gemini 4 Neon", "high"],
    ]);
    expect(
      providerStates([
        { id: "agy-auth", harness: true, available: false, models: [], modelInfo: [], reason: "unauthenticated" },
        { id: "agy-missing", harness: true, available: false, models: [], modelInfo: [], reason: "notFound" },
        { id: "agy-empty", harness: true, available: true, models: [], modelInfo: [], reason: "noModels" },
        { id: "agy-down", harness: true, available: true, models: [], modelInfo: [], reason: "unavailable" },
      ]).map((s) => [s.id, s.state]),
    ).toEqual([
      ["agy-auth", "Not signed in. Run the CLI login command on the server."],
      ["agy-missing", "Not installed on the server."],
      ["agy-empty", "Ready · Managed by provider · No models available for this account."],
      ["agy-down", "Ready · Managed by provider · Could not check models right now. Try again."],
    ]);
  });

  it("matches search words across model and provider names and flattens into one mixed picker section", () => {
    expect(searchModels(catalog, "orrery flash").map((m) => m.ref)).toEqual(["orrery/flash-2"]);
    expect(searchModels(catalog, "code mini").map((m) => m.ref)).toEqual(["tessera/code-mini"]);
    expect(searchModels(catalog, "   ")).toHaveLength(catalog.length);

    const s = pickerSections({ catalog, memory: EMPTY_MODEL_MEMORY, query: "4", tab: "orrery", rail: true });
    expect(s).toHaveLength(1);
    expect(s[0].showProvider).toBe(true);
    expect(s[0].models.length).toBeGreaterThan(0);
    expect(s[0].models.every((m) => m.name.includes("4"))).toBe(true);
  });

  it("orders pinned before recent on the Recent tab and filters single-provider tabs", () => {
    let memory = touchRecent(EMPTY_MODEL_MEMORY, "orrery/pro-2");
    memory = touchRecent(memory, "kestrel/large-4");
    memory = togglePin(memory, "tessera/code-3");
    const recent = pickerSections({ catalog, memory, query: "", tab: RECENT_TAB, rail: true });
    expect(recent.map((x) => x.label)).toEqual(["Pinned", "Recent"]);
    expect(recent[0].models.map((m) => m.ref)).toEqual(["tessera/code-3"]);
    expect(recent[1].models.map((m) => m.ref)).toEqual(["kestrel/large-4", "orrery/pro-2"]);

    const provider = pickerSections({ catalog, memory: EMPTY_MODEL_MEMORY, query: "", tab: "tessera", rail: true });
    expect(provider[0].models.map((m) => m.ref)).toEqual(["tessera/code-3", "tessera/code-mini"]);
    expect(provider[0].showProvider).toBe(false);
  });

  it("toggles pins, caps recent history, and sanitizes corrupt memory", () => {
    expect(togglePin(togglePin(EMPTY_MODEL_MEMORY, "a/b"), "a/b").pinned).toEqual([]);
    let memory = EMPTY_MODEL_MEMORY;
    for (let i = 0; i < 10; i++) memory = touchRecent(memory, `p/m${i}`);
    expect(memory.recent).toHaveLength(6);
    expect(memory.recent[0]).toBe("p/m9");

    expect(parseModelMemory("{not json")).toEqual(EMPTY_MODEL_MEMORY);
    expect(parseModelMemory(JSON.stringify({ pinned: ["a/b", 3] }))).toEqual({ pinned: ["a/b"], recent: [] });
  });

  it("resolves effort levels, model defaults, and context size labels", () => {
    expect(effortLevels(catalog, "orrery/pro-2")).toEqual(["minimal", "low", "medium", "high"]);
    expect(effortLevels(catalog, "orrery/flash-2")).toEqual([]);
    expect(effortLevels(catalog, "nope/x")).toEqual([]);

    const large = catalog.find((m) => m.ref === "kestrel/large-4");
    expect(effortFor(large, "max")).toBe("max");
    expect(effortFor(large, "minimal")).toBe("high");
    expect(effortFor(catalog.find((m) => m.ref === "kestrel/small-4"), "high")).toBeNull();

    expect(formatContext(1_000_000)).toBe("1M");
    expect(formatContext(400_000)).toBe("400k");
  });
});
