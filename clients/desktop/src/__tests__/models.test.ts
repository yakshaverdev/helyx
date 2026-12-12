import { describe, expect, it } from "vitest";
import {
  EMPTY_MODEL_MEMORY,
  FAVORITES_TAB,
  defaultModel,
  effortFor,
  effortNote,
  favoriteModels,
  formatContext,
  formatModelName,
  initialTab,
  legacyModels,
  modelCatalog,
  pickerView,
  providerEntries,
  providerName,
  searchModels,
  shortModelName,
  showRail,
  togglePin,
  unknownModel,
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

/** A provider with two generations. The server gives no display name and no `legacy` flag. */
const GENERATIONS: Provider = {
  id: "openai",
  name: "OpenAI",
  harness: false,
  available: true,
  models: ["gpt-5.1", "gpt-5.1-codex", "gpt-4.1", "gpt-4o", "o3-mini"],
  model_info: { "gpt-5.1": { name: "gpt-5.1", efforts: ["Low", "High"] } },
};
const twoGenerations = modelCatalog([GENERATIONS, PROVIDERS[0]]);
const twoProviders = providerEntries([GENERATIONS, PROVIDERS[0]]);

describe("the model catalogue", () => {
  it("lists the models of ready providers and hides the test provider", () => {
    expect(refs(catalog)).toEqual(["kestrel/large-4", "kestrel/small-4", "orrery/flash-2", "tessera/code-3"]);
  });

  it("reads the optional model info and works with none", () => {
    expect(catalog[0]).toMatchObject({ name: "Kestrel Large 4", short: "Large 4", providerName: "Kestrel", context: 400_000, efforts: ["Low", "Medium", "High"], limited: false, legacy: false });
    expect(catalog[3]).toMatchObject({ name: "Code 3", context: null, efforts: [], limited: true, legacy: false });
  });

  it("names a provider from its id when the server gives no name", () => {
    expect(providerName({ id: "open_router-two" })).toBe("Open Router Two");
    expect(providerName({ id: "x", name: "On this machine" })).toBe("On this machine");
  });

  it("gives each provider its name, model count, billing kind, and limit state", () => {
    const entries = providerEntries(PROVIDERS);
    expect(entries[0]).toEqual({ id: "kestrel", name: "Kestrel", count: 2, billing: "Subscription", limit: "62% of weekly limit", limited: false });
    expect(entries[1]).toMatchObject({ billing: "Pay per token", limit: null });
    expect(entries[2]).toMatchObject({ limited: true });
  });

  it("shows the rail as soon as one provider is ready", () => {
    expect(showRail(providerEntries(PROVIDERS))).toBe(true);
    expect(showRail(providerEntries(PROVIDERS.slice(0, 1)))).toBe(true);
    expect(showRail(providerEntries([PROVIDERS[3]]))).toBe(false);
  });

  it("picks the preferred model, else the first model that is not at its limit", () => {
    expect(defaultModel(PROVIDERS, "orrery/flash-2")).toBe("orrery/flash-2");
    expect(defaultModel(PROVIDERS, "gone/model")).toBe("kestrel/large-4");
    expect(defaultModel([PROVIDERS[2], PROVIDERS[1]])).toBe("orrery/flash-2");
    expect(defaultModel([])).toBeNull();
  });

  it("picks a current model before an earlier generation", () => {
    const earlierFirst: Provider = { ...GENERATIONS, models: ["gpt-4.1", "gpt-5.1"] };
    expect(defaultModel([earlierFirst])).toBe("openai/gpt-5.1");
  });

  it("formats a context window", () => {
    expect(formatContext(400_000)).toBe("400k");
    expect(formatContext(1_000_000)).toBe("1M");
    expect(formatContext(32_000)).toBe("32k");
  });
});

describe("the display name of a model", () => {
  it("makes a name for a person from a model id", () => {
    expect(formatModelName("claude-opus-4-5-20251101")).toBe("Claude Opus 4.5");
    expect(formatModelName("claude-sonnet-4-latest")).toBe("Claude Sonnet 4");
    expect(formatModelName("gpt-5.1-codex")).toBe("GPT-5.1 Codex");
    expect(formatModelName("gemini-2.5-pro")).toBe("Gemini 2.5 Pro");
    expect(formatModelName("deepseek-v4.1-flash")).toBe("DeepSeek V4.1 Flash");
    expect(formatModelName("llama-3-70b")).toBe("Llama 3 70B");
  });

  it("keeps the spelling of a vendor, and ignores the provider part of a ref", () => {
    expect(formatModelName("o3-mini")).toBe("o3-mini");
    expect(formatModelName("openrouter/glm-4.6")).toBe("GLM-4.6");
  });

  it("is used when the server gives no name, or gives the id again", () => {
    const byRef = Object.fromEntries(twoGenerations.map((m) => [m.ref, m.name]));
    expect(byRef["openai/gpt-5.1"]).toBe("GPT-5.1");
    expect(byRef["openai/gpt-4o"]).toBe("GPT-4o");
    expect(byRef["kestrel/large-4"]).toBe("Kestrel Large 4");
  });

  it("gives a short name for a narrow head", () => {
    expect(shortModelName("Claude Fable 5.2")).toBe("Fable 5.2");
    expect(shortModelName("GPT-5.1 Codex")).toBe("GPT-5.1 Codex");
    expect(shortModelName("Halcyon")).toBe("Halcyon");
  });

  it("names the model of an old thread that no provider lists", () => {
    expect(unknownModel("anthropic/claude-opus-4-1")).toMatchObject({ name: "Claude Opus 4.1", short: "Opus 4.1", provider: "anthropic", providerName: "Anthropic", efforts: [], legacy: false });
  });
});

describe("the generations of a provider", () => {
  it("finds the earlier generation of a family by its major version", () => {
    expect([...legacyModels(["gpt-5.1", "gpt-5.1-codex", "gpt-4.1", "gpt-4o", "o3-mini"])].sort()).toEqual(["gpt-4.1", "gpt-4o"]);
    expect([...legacyModels(["claude-opus-4-5-20251101", "claude-3-5-haiku-20241022", "claude-sonnet-4-5"])]).toEqual(["claude-3-5-haiku-20241022"]);
  });

  it("keeps a model with no version, a date, and a size out of the comparison", () => {
    expect(legacyModels(["halcyon", "finch"]).size).toBe(0);
    expect(legacyModels(["llama-3-70b", "llama-3-8b"]).size).toBe(0);
    expect(legacyModels(["kestrel-20250101", "kestrel-20260101"]).size).toBe(0);
  });

  it("marks the entries of the catalogue", () => {
    expect(twoGenerations.filter((m) => m.legacy).map((m) => m.ref)).toEqual(["openai/gpt-4.1", "openai/gpt-4o"]);
  });

  it("lets the flag of the server win over the guess", () => {
    const flagged: Provider = { ...GENERATIONS, model_info: { "gpt-4.1": { legacy: false }, "gpt-5.1": { legacy: true } } };
    const byRef = Object.fromEntries(modelCatalog([flagged]).map((m) => [m.ref, m.legacy]));
    expect(byRef["openai/gpt-4.1"]).toBe(false);
    expect(byRef["openai/gpt-5.1"]).toBe(true);
    expect(byRef["openai/gpt-4o"]).toBe(true);
  });
});

describe("the thinking level", () => {
  it("is not there for a model with no levels", () => {
    expect(effortFor(catalog[1], "High")).toBeNull();
    expect(effortFor(undefined, "High")).toBeNull();
  });

  it("keeps a level that the model has, else prefers defaultEffort, else takes its highest level", () => {
    expect(effortFor(catalog[0], "Medium")).toBe("Medium");
    expect(effortFor(catalog[2], "High")).toBe("Low");
    expect(effortFor(catalog[0], null)).toBe("High");
    expect(effortFor({ efforts: ["low", "medium", "high", "max"], defaultEffort: "medium" }, null)).toBe("medium");
    expect(effortFor({ efforts: ["low", "medium", "high", "max"], defaultEffort: "medium" }, "")).toBe("medium");
    expect(effortFor({ efforts: ["low", "medium", "high", "max"], defaultEffort: "medium" }, "max")).toBe("max");
  });

  it("has one sentence for a known level, in any case, and none for an unknown level", () => {
    expect(effortNote("High")).toBe("Thinks longer on the hard steps.");
    expect(effortNote("low")).toBe("Fast answers with the least thinking.");
    expect(effortNote("Turbo")).toBeNull();
    expect(effortNote(null)).toBeNull();
  });
});

describe("the favorites", () => {
  it("adds a model with the star, and removes it with the same star", () => {
    const one = togglePin(EMPTY_MODEL_MEMORY, "a/1");
    expect(one.pinned).toEqual(["a/1"]);
    expect(togglePin(one, "b/2").pinned).toEqual(["a/1", "b/2"]);
    expect(togglePin(one, "a/1").pinned).toEqual([]);
    expect(EMPTY_MODEL_MEMORY.pinned).toEqual([]);
  });

  it("lists the favorites in the order of ⌘1 to ⌘9, and drops a model that no provider lists", () => {
    const memory = { pinned: ["orrery/flash-2", "gone/model", "kestrel/small-4"] };
    expect(refs(favoriteModels(catalog, memory))).toEqual(["orrery/flash-2", "kestrel/small-4"]);
  });

  it("opens the popover on Favorites when the current model is a favorite, else on its provider", () => {
    const entries = providerEntries(PROVIDERS);
    expect(initialTab(catalog[0], { pinned: ["kestrel/large-4"] }, entries)).toBe(FAVORITES_TAB);
    expect(initialTab(catalog[2], { pinned: ["kestrel/large-4"] }, entries)).toBe("orrery");
    expect(initialTab(null, { pinned: ["kestrel/large-4"] }, entries)).toBe(FAVORITES_TAB);
    expect(initialTab(null, EMPTY_MODEL_MEMORY, entries)).toBe("kestrel");
    expect(initialTab(null, EMPTY_MODEL_MEMORY, [])).toBe(FAVORITES_TAB);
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

describe("the middle pane of the model popover", () => {
  const memory = { pinned: ["kestrel/small-4", "openai/gpt-5.1", "gone/model"] };
  const view = (tab: string, query = "") => pickerView({ catalog: twoGenerations, providers: twoProviders, memory, query, tab });

  it("shows the favorites of all providers on the Favorites tab", () => {
    const favorites = view(FAVORITES_TAB);
    expect(favorites.head).toBe("Favorites");
    expect(refs(favorites.models)).toEqual(["kestrel/small-4", "openai/gpt-5.1"]);
    expect(favorites.earlier).toEqual([]);
    expect(favorites.mixed).toBe(true);
  });

  it("shows only the current generation on a provider tab, and keeps the earlier ones for `Show more`", () => {
    const tab = view("openai");
    expect(refs(tab.models)).toEqual(["openai/gpt-5.1", "openai/gpt-5.1-codex", "openai/o3-mini"]);
    expect(refs(tab.earlier)).toEqual(["openai/gpt-4.1", "openai/gpt-4o"]);
    expect(tab.mixed).toBe(false);
    expect(tab.head).toBe("OpenAI · Pay per token");
  });

  it("puts the billing and the limit of the provider in the head", () => {
    expect(view("kestrel").head).toBe("Kestrel · Subscription · 62% of weekly limit");
    expect(view("kestrel").earlier).toEqual([]);
  });

  it("shows the models at once when a provider has earlier generations only", () => {
    const old: Provider = { ...GENERATIONS, models: ["gpt-4.1", "gpt-4o"], model_info: { "gpt-4.1": { legacy: true }, "gpt-4o": { legacy: true } } };
    const only = pickerView({ catalog: modelCatalog([old]), providers: providerEntries([old]), memory: EMPTY_MODEL_MEMORY, query: "", tab: "openai" });
    expect(refs(only.models)).toEqual(["openai/gpt-4.1", "openai/gpt-4o"]);
    expect(only.earlier).toEqual([]);
  });

  it("searches all providers and all generations from each tab", () => {
    const found = view("kestrel", " gpt ");
    expect(refs(found.models)).toEqual(["openai/gpt-5.1", "openai/gpt-5.1-codex", "openai/gpt-4.1", "openai/gpt-4o"]);
    expect(found.earlier).toEqual([]);
    expect(found.mixed).toBe(true);
    expect(found.head).toBe("4 models in all generations");
    expect(view(FAVORITES_TAB, "large").head).toBe("1 model in all generations");
  });

  it("gives an empty list for a tab that is not there", () => {
    expect(view("gone")).toEqual({ head: "", models: [], earlier: [], mixed: false });
  });
});
