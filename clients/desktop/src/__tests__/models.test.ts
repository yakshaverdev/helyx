import { describe, expect, it } from "vitest";
import {
  EMPTY_MODEL_MEMORY,
  RECENT_LIMIT,
  RECENT_TAB,
  defaultModel,
  effortFor,
  formatContext,
  modelCatalog,
  pickerSections,
  providerEntries,
  providerName,
  searchModels,
  showRail,
  togglePin,
  touchRecent,
  withThreadModels,
} from "../lib/models";
import type { Provider } from "../lib/types";

const PROVIDERS: Provider[] = [
  {
    id: "kestrel",
    name: "Kestrel",
    harness: true,
    available: true,
    billing: "Subscription",
    limit: { text: "62% of weekly limit", reached: false },
    models: ["large-4", "small-4"],
    model_info: { "large-4": { name: "Kestrel Large 4", context_window: 400_000, efforts: ["Low", "Medium", "High"] }, "small-4": { name: "Kestrel Small 4", context_window: 200_000 } },
  },
  { id: "orrery", name: "Orrery", harness: false, available: true, models: ["flash-2"], model_info: { "flash-2": { name: "Orrery Flash 2", context_window: 1_000_000, efforts: ["Off", "Low"] } } },
  { id: "tessera", name: "Tessera", harness: true, available: true, limit: { text: "Limit reached", reached: true }, models: ["code-3"] },
  { id: "lumen", harness: true, available: false, models: [] },
  { id: "fake", harness: false, available: true, models: ["echo"] },
];
const catalog = modelCatalog(PROVIDERS);
const refs = (models: { ref: string }[]) => models.map((m) => m.ref);

describe("the model catalogue", () => {
  it("lists the models of ready providers and hides the test provider", () => {
    expect(refs(catalog)).toEqual(["kestrel/large-4", "kestrel/small-4", "orrery/flash-2", "tessera/code-3"]);
  });

  it("reads the optional model info and works with none", () => {
    expect(catalog[0]).toMatchObject({ name: "Kestrel Large 4", providerName: "Kestrel", context: 400_000, efforts: ["Low", "Medium", "High"], limited: false });
    expect(catalog[3]).toMatchObject({ name: "code-3", context: null, efforts: [], limited: true });
  });

  it("names a provider from its id when the server gives no name", () => {
    expect(providerName({ id: "open_router-two" })).toBe("Open Router Two");
    expect(providerName({ id: "x", name: "On this machine" })).toBe("On this machine");
  });

  it("gives the text rail: name, model count, billing kind, and limit state", () => {
    const entries = providerEntries(PROVIDERS);
    expect(entries[0]).toEqual({ id: "kestrel", name: "Kestrel", count: 2, billing: "Subscription", limit: "62% of weekly limit", limited: false });
    expect(entries[1]).toMatchObject({ billing: "Pay per token", limit: null });
    expect(entries[2]).toMatchObject({ limited: true });
  });

  it("hides the rail with two providers or fewer", () => {
    expect(showRail(providerEntries(PROVIDERS))).toBe(true);
    expect(showRail(providerEntries(PROVIDERS.slice(0, 2)))).toBe(false);
  });

  it("picks the preferred model, else the first model that is not at its limit", () => {
    expect(defaultModel(PROVIDERS, "orrery/flash-2")).toBe("orrery/flash-2");
    expect(defaultModel(PROVIDERS, "gone/model")).toBe("kestrel/large-4");
    expect(defaultModel([PROVIDERS[2], PROVIDERS[1]])).toBe("orrery/flash-2");
    expect(defaultModel([])).toBeNull();
  });

  it("formats a context window", () => {
    expect(formatContext(400_000)).toBe("400k");
    expect(formatContext(1_000_000)).toBe("1M");
    expect(formatContext(32_000)).toBe("32k");
  });
});

describe("the effort chip", () => {
  it("shows no chip for a model with no levels", () => {
    expect(effortFor(catalog[1], "High")).toBeNull();
    expect(effortFor(undefined, "High")).toBeNull();
  });

  it("keeps a level that the model has, else takes its highest level", () => {
    expect(effortFor(catalog[0], "Medium")).toBe("Medium");
    expect(effortFor(catalog[2], "High")).toBe("Low");
    expect(effortFor(catalog[0], null)).toBe("High");
  });
});

describe("recent and pinned", () => {
  it("puts a picked model first, once, and bounds the list", () => {
    let memory = EMPTY_MODEL_MEMORY;
    for (const ref of ["a/1", "b/2", "a/1"]) memory = touchRecent(memory, ref);
    expect(memory.recent).toEqual(["a/1", "b/2"]);
    for (let i = 0; i < 20; i++) memory = touchRecent(memory, `m/${i}`);
    expect(memory.recent).toHaveLength(RECENT_LIMIT);
  });

  it("pins and unpins", () => {
    const pinned = togglePin(EMPTY_MODEL_MEMORY, "a/1");
    expect(pinned.pinned).toEqual(["a/1"]);
    expect(togglePin(pinned, "a/1").pinned).toEqual([]);
  });

  it("fills the recent list from the models of the threads, newest first", () => {
    const memory = withThreadModels({ pinned: [], recent: ["orrery/flash-2"] }, [
      { model: "kestrel/small-4", active_at: 10 },
      { model: "kestrel/large-4", active_at: 20 },
      { model: "orrery/flash-2", active_at: 30 },
    ]);
    expect(memory.recent).toEqual(["orrery/flash-2", "kestrel/large-4", "kestrel/small-4"]);
  });
});

describe("the search of the picker", () => {
  it("matches model names and provider names", () => {
    expect(refs(searchModels(catalog, "flash"))).toEqual(["orrery/flash-2"]);
    expect(refs(searchModels(catalog, "kestrel"))).toEqual(["kestrel/large-4", "kestrel/small-4"]);
    expect(refs(searchModels(catalog, "KESTREL small"))).toEqual(["kestrel/small-4"]);
    expect(searchModels(catalog, "no such model")).toEqual([]);
  });
});

describe("pickerSections", () => {
  const memory = { pinned: ["orrery/flash-2"], recent: ["kestrel/small-4", "orrery/flash-2", "gone/model"] };

  it("opens on pinned models, then recent models", () => {
    const sections = pickerSections({ catalog, memory, query: "", tab: RECENT_TAB, rail: true });
    expect(sections.map((s) => [s.label, refs(s.models)])).toEqual([
      ["Pinned", ["orrery/flash-2"]],
      ["Recent", ["kestrel/small-4"]],
    ]);
  });

  it("adds all other models when the rail is hidden", () => {
    const sections = pickerSections({ catalog, memory, query: "", tab: RECENT_TAB, rail: false });
    expect(sections.map((s) => s.label)).toEqual(["Pinned", "Recent", "All models"]);
    expect(refs(sections[2].models)).toEqual(["kestrel/large-4", "tessera/code-3"]);
  });

  it("shows the models of one provider on its tab", () => {
    const [section] = pickerSections({ catalog, memory, query: "", tab: "kestrel", rail: true });
    expect(refs(section.models)).toEqual(["kestrel/large-4", "kestrel/small-4"]);
    expect(section.showProvider).toBe(false);
  });

  it("searches all models from each tab", () => {
    const [section] = pickerSections({ catalog, memory, query: "orrery", tab: "kestrel", rail: true });
    expect(refs(section.models)).toEqual(["orrery/flash-2"]);
    expect(section.label).toBeNull();
  });
});
