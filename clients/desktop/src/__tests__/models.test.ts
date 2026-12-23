import { describe, expect, it } from "vitest";
import {
  EMPTY_MODEL_MEMORY, FAVORITES_TAB, defaultModel, effortFor, effortNote, favoriteModels,
  formatContext, formatModelName, initialTab, legacyModels, modelCatalog, pickerView,
  providerEntries, providerName, searchModels, shortModelName, showRail, togglePin, unknownModel,
} from "../lib/models";
import type { Provider } from "../lib/types";

const prov = (id: string, models: string[], extra: Partial<Provider> = {}): Provider => ({ id, harness: false, available: true, models, ...extra });
const PROVIDERS: Provider[] = [
  prov("kestrel", ["large-4", "small-4"], {
    name: "Kestrel", harness: true, billing: "Subscription", limit: { text: "62% of weekly limit", reached: false },
    model_info: { "large-4": { name: "Kestrel Large 4", context_window: 400_000, efforts: ["Low", "Medium", "High"] }, "small-4": { name: "Kestrel Small 4", context_window: 200_000 } },
  }),
  prov("orrery", ["flash-2"], { name: "Orrery", model_info: { "flash-2": { name: "Orrery Flash 2", context_window: 1_000_000, efforts: ["Off", "Low"] } } }),
  prov("tessera", ["code-3"], { name: "Tessera", harness: true, limit: { text: "Limit reached", reached: true } }),
  prov("lumen", [], { harness: true, available: false }),
  prov("fake", ["echo"]),
];
const GENERATIONS = prov("openai", ["gpt-5.1", "gpt-5.1-codex", "gpt-4.1", "gpt-4o", "o3-mini"], { name: "OpenAI", model_info: { "gpt-5.1": { name: "gpt-5.1", efforts: ["Low", "High"] } } });
const catalog = modelCatalog(PROVIDERS);
const twoGenerations = modelCatalog([GENERATIONS, PROVIDERS[0]]);
const twoProviders = providerEntries([GENERATIONS, PROVIDERS[0]]);
const refs = (models: { ref: string }[]) => models.map((m) => m.ref);

describe("the model catalogue", () => {
  it("catalogs ready providers, model info, provider entries, and rail visibility", () => {
    expect(refs(catalog)).toEqual(["kestrel/large-4", "kestrel/small-4", "orrery/flash-2", "tessera/code-3"]);
    expect(catalog[0]).toMatchObject({ name: "Kestrel Large 4", short: "Large 4", providerName: "Kestrel", context: 400_000, efforts: ["Low", "Medium", "High"], limited: false, legacy: false });
    expect(catalog[3]).toMatchObject({ name: "Code 3", context: null, efforts: [], limited: true, legacy: false });
    expect([providerName({ id: "open_router-two" }), providerName({ id: "x", name: "On this machine" })]).toEqual(["Open Router Two", "On this machine"]);

    const entries = providerEntries(PROVIDERS);
    expect(entries[0]).toEqual({ id: "kestrel", name: "Kestrel", count: 2, billing: "Subscription", limit: "62% of weekly limit", limited: false });
    expect(entries[1]).toMatchObject({ billing: "Pay per token", limit: null });
    // Harness with no billing / model_info defaults to Managed by provider, never Subscription.
    expect(entries[2]).toMatchObject({ billing: "Managed by provider", limited: true });

    // Antigravity harness with discovered models and efforts flows into Desktop picker cleanly.
    const agy: Provider = {
      id: "antigravity",
      harness: true,
      available: true,
      models: ["gemini-4-carbon", "gemini-4-neon"],
      billing: "Managed by provider",
      model_info: {
        "gemini-4-carbon": { name: "Gemini 4 Carbon", efforts: ["low", "high"], default_effort: "high" },
        "gemini-4-neon": { name: "Gemini 4 Neon", efforts: ["low", "high"], default_effort: "high" },
      },
    };
    expect(providerEntries([agy])).toEqual([
      { id: "antigravity", name: "Antigravity", count: 2, billing: "Managed by provider", limit: null, limited: false },
    ]);
    expect(modelCatalog([agy]).map((m) => [m.ref, m.name, m.defaultEffort])).toEqual([
      ["antigravity/gemini-4-carbon", "Gemini 4 Carbon", "high"],
      ["antigravity/gemini-4-neon", "Gemini 4 Neon", "high"],
    ]);
    for (const [label, list, expected] of [["multiple ready", PROVIDERS, true], ["single ready", PROVIDERS.slice(0, 1), true], ["none ready", [PROVIDERS[3]], false]] as [string, Provider[], boolean][]) {
      expect(showRail(providerEntries(list)), label).toBe(expected);
    }
  });

  it("selects default models and formats context windows", () => {
    const defaults: [string, Provider[], string | undefined, string | null][] = [
      ["preferred available", PROVIDERS, "orrery/flash-2", "orrery/flash-2"],
      ["gone preferred falls back", PROVIDERS, "gone/model", "kestrel/large-4"],
      ["skips limited provider", [PROVIDERS[2], PROVIDERS[1]], undefined, "orrery/flash-2"],
      ["empty list", [], undefined, null],
      ["prefers current generation", [{ ...GENERATIONS, models: ["gpt-4.1", "gpt-5.1"] }], undefined, "openai/gpt-5.1"],
    ];
    for (const [label, list, preferred, expected] of defaults) expect(defaultModel(list, preferred), label).toBe(expected);
    for (const [tokens, expected] of [[400_000, "400k"], [1_000_000, "1M"], [32_000, "32k"]] as const) expect(formatContext(tokens), String(tokens)).toBe(expected);
  });
});

describe("display names and generations", () => {
  it("formats model ids, short names, catalog fallbacks, and unknown threads", () => {
    const names: [string, string][] = [
      ["claude-opus-4-5-20251101", "Claude Opus 4.5"], ["claude-sonnet-4-latest", "Claude Sonnet 4"],
      ["gpt-5.1-codex", "GPT-5.1 Codex"], ["gemini-2.5-pro", "Gemini 2.5 Pro"],
      ["deepseek-v4.1-flash", "DeepSeek V4.1 Flash"], ["llama-3-70b", "Llama 3 70B"],
      ["o3-mini", "o3-mini"], ["openrouter/glm-4.6", "GLM-4.6"],
    ];
    for (const [id, expected] of names) expect(formatModelName(id), id).toBe(expected);

    const byRef = Object.fromEntries(twoGenerations.map((m) => [m.ref, m.name]));
    expect([byRef["openai/gpt-5.1"], byRef["openai/gpt-4o"], byRef["kestrel/large-4"]]).toEqual(["GPT-5.1", "GPT-4o", "Kestrel Large 4"]);
    for (const [full, short] of [["Claude Fable 5.2", "Fable 5.2"], ["GPT-5.1 Codex", "GPT-5.1 Codex"], ["Halcyon", "Halcyon"]] as const) expect(shortModelName(full), full).toBe(short);
    expect(unknownModel("anthropic/claude-opus-4-1")).toMatchObject({ name: "Claude Opus 4.1", short: "Opus 4.1", provider: "anthropic", providerName: "Anthropic", efforts: [], legacy: false });
  });

  it("detects earlier generations and honors explicit server legacy flags", () => {
    const legacyCases: [string, string[], string[]][] = [
      ["gpt versions", ["gpt-5.1", "gpt-5.1-codex", "gpt-4.1", "gpt-4o", "o3-mini"], ["gpt-4.1", "gpt-4o"]],
      ["claude versions", ["claude-opus-4-5-20251101", "claude-3-5-haiku-20241022", "claude-sonnet-4-5"], ["claude-3-5-haiku-20241022"]],
      ["unversioned", ["halcyon", "finch"], []], ["sizes only", ["llama-3-70b", "llama-3-8b"], []], ["dates only", ["kestrel-20250101", "kestrel-20260101"], []],
    ];
    for (const [label, ids, expected] of legacyCases) expect([...legacyModels(ids)].sort(), label).toEqual(expected);
    expect(twoGenerations.filter((m) => m.legacy).map((m) => m.ref)).toEqual(["openai/gpt-4.1", "openai/gpt-4o"]);

    const flagged = { ...GENERATIONS, model_info: { "gpt-4.1": { legacy: false }, "gpt-5.1": { legacy: true } } };
    const byRef = Object.fromEntries(modelCatalog([flagged]).map((m) => [m.ref, m.legacy]));
    expect([byRef["openai/gpt-4.1"], byRef["openai/gpt-5.1"], byRef["openai/gpt-4o"]]).toEqual([false, true, true]);
  });
});

describe("effort, favorites, search, and picker views", () => {
  it("resolves effort levels and effort notes", () => {
    const withDefault = { efforts: ["low", "medium", "high", "max"], defaultEffort: "medium" };
    const efforts: [string, Parameters<typeof effortFor>[0], string | null, string | null][] = [
      ["no efforts", catalog[1], "High", null], ["undefined model", undefined, "High", null],
      ["keeps supported level", catalog[0], "Medium", "Medium"], ["falls back to highest", catalog[2], "High", "Low"],
      ["null takes highest", catalog[0], null, "High"], ["null prefers defaultEffort", withDefault, null, "medium"],
      ["empty prefers defaultEffort", withDefault, "", "medium"], ["explicit beats defaultEffort", withDefault, "max", "max"],
    ];
    for (const [label, model, current, expected] of efforts) expect(effortFor(model, current), label).toBe(expected);
    for (const [level, expected] of [["High", "Thinks longer on the hard steps."], ["low", "Fast answers with the least thinking."], ["Turbo", null], [null, null]] as [string | null, string | null][]) {
      expect(effortNote(level), String(level)).toBe(expected);
    }
  });

  it("pins favorites immutably, filters missing refs, selects initial tabs, and searches models", () => {
    const one = togglePin(EMPTY_MODEL_MEMORY, "a/1");
    expect([one.pinned, togglePin(one, "b/2").pinned, togglePin(one, "a/1").pinned, EMPTY_MODEL_MEMORY.pinned]).toEqual([["a/1"], ["a/1", "b/2"], [], []]);
    expect(refs(favoriteModels(catalog, { pinned: ["orrery/flash-2", "gone/model", "kestrel/small-4"] }))).toEqual(["orrery/flash-2", "kestrel/small-4"]);

    const entries = providerEntries(PROVIDERS);
    const tabs: [string, (typeof catalog)[number] | null, { pinned: string[] }, typeof entries, string][] = [
      ["current is favorite", catalog[0], { pinned: ["kestrel/large-4"] }, entries, FAVORITES_TAB],
      ["current not favorite", catalog[2], { pinned: ["kestrel/large-4"] }, entries, "orrery"],
      ["null model with favorites", null, { pinned: ["kestrel/large-4"] }, entries, FAVORITES_TAB],
      ["null model no favorites", null, EMPTY_MODEL_MEMORY, entries, "kestrel"],
      ["no providers", null, EMPTY_MODEL_MEMORY, [], FAVORITES_TAB],
    ];
    for (const [label, current, mem, list, expected] of tabs) expect(initialTab(current, mem, list), label).toBe(expected);
    for (const [query, expected] of [["flash", ["orrery/flash-2"]], ["kestrel", ["kestrel/large-4", "kestrel/small-4"]], ["KESTREL small", ["kestrel/small-4"]], ["no such model", []]] as [string, string[]][]) {
      expect(refs(searchModels(catalog, query)), query).toEqual(expected);
    }
  });

  it("builds picker views for tabs, legacy-only providers, global search, and missing tabs", () => {
    const memory = { pinned: ["kestrel/small-4", "openai/gpt-5.1", "gone/model"] };
    const view = (tab: string, query = "") => pickerView({ catalog: twoGenerations, providers: twoProviders, memory, query, tab });

    const favorites = view(FAVORITES_TAB);
    expect(favorites).toMatchObject({ head: "Favorites", earlier: [], mixed: true });
    expect(refs(favorites.models)).toEqual(["kestrel/small-4", "openai/gpt-5.1"]);

    const openai = view("openai");
    expect([refs(openai.models), refs(openai.earlier)]).toEqual([["openai/gpt-5.1", "openai/gpt-5.1-codex", "openai/o3-mini"], ["openai/gpt-4.1", "openai/gpt-4o"]]);
    expect(openai).toMatchObject({ mixed: false, head: "OpenAI · Pay per token" });
    expect(view("kestrel")).toMatchObject({ head: "Kestrel · Subscription · 62% of weekly limit", earlier: [] });

    const legacyOnly = { ...GENERATIONS, models: ["gpt-4.1", "gpt-4o"], model_info: { "gpt-4.1": { legacy: true }, "gpt-4o": { legacy: true } } };
    const only = pickerView({ catalog: modelCatalog([legacyOnly]), providers: providerEntries([legacyOnly]), memory: EMPTY_MODEL_MEMORY, query: "", tab: "openai" });
    expect([refs(only.models), only.earlier]).toEqual([["openai/gpt-4.1", "openai/gpt-4o"], []]);

    const found = view("kestrel", " gpt ");
    expect([refs(found.models), view(FAVORITES_TAB, "large").head]).toEqual([["openai/gpt-5.1", "openai/gpt-5.1-codex", "openai/gpt-4.1", "openai/gpt-4o"], "1 model in all generations"]);
    expect(found).toMatchObject({ earlier: [], mixed: true, head: "4 models in all generations" });
    expect(view("gone")).toEqual({ head: "", models: [], earlier: [], mixed: false });
  });
});
