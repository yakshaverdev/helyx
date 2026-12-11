// The model catalog of the Model sheet: the search over model and provider
// names, the `Recent and pinned` default, the provider row, and the effort
// levels of each model.

import type { ModelInfo, Provider } from "./types";

/** The test provider of the server; a person never picks it. */
const INTERNAL = new Set(["fake"]);

export const RECENT_TAB = "recent";
export const RECENT_LIMIT = 6;

/** The name of a provider id, in words. */
export function providerName(id: string): string {
  return id
    .split(/[-_]/)
    .map((w) => (w ? w[0].toUpperCase() + w.slice(1) : w))
    .join(" ");
}

/** A model ref is `provider/model`. */
export function modelRef(provider: string, model: string): string {
  return `${provider}/${model}`;
}

export function splitRef(ref: string): { provider: string; model: string } {
  const at = ref.indexOf("/");
  return at < 0 ? { provider: "", model: ref } : { provider: ref.slice(0, at), model: ref.slice(at + 1) };
}

export interface ModelEntry {
  ref: string;
  id: string;
  name: string;
  provider: string;
  providerName: string;
  subscription: boolean;
  context: number | null;
  /** The effort levels, as the server orders them. Empty: no Effort chip. */
  efforts: string[];
  defaultEffort: string | null;
}

export interface ProviderEntry {
  id: string;
  name: string;
  count: number;
  billing: string;
  available: boolean;
}

const ready = (providers: Provider[]) => providers.filter((p) => !INTERNAL.has(p.id) && p.available && p.models.length > 0);

function infoOf(provider: Provider, model: string): ModelInfo | undefined {
  return provider.modelInfo.find((m) => m.id === model);
}

export function modelCatalog(providers: Provider[]): ModelEntry[] {
  return ready(providers).flatMap((p) =>
    p.models.map((model): ModelEntry => {
      const info = infoOf(p, model);
      return {
        ref: modelRef(p.id, model),
        id: model,
        name: info?.displayName || model,
        provider: p.id,
        providerName: providerName(p.id),
        subscription: info?.subscription ?? p.harness,
        context: info?.contextWindow ?? null,
        efforts: info?.effortLevels ?? [],
        defaultEffort: info?.defaultEffort ?? null,
      };
    }),
  );
}

export function billingOf(provider: Provider): string {
  const sub = provider.modelInfo.some((m) => m.subscription) || provider.harness;
  return sub ? "Subscription" : "Pay per token";
}

export function providerEntries(providers: Provider[]): ProviderEntry[] {
  return ready(providers).map((p) => ({
    id: p.id,
    name: providerName(p.id),
    count: p.models.length,
    billing: billingOf(p),
    available: p.available,
  }));
}

/** Every provider of the server for Settings, with its state as one sentence. */
export function providerStates(providers: Provider[]): { id: string; name: string; state: string }[] {
  return providers
    .filter((p) => !INTERNAL.has(p.id))
    .map((p) => ({
      id: p.id,
      name: providerName(p.id),
      state: p.available ? `Ready · ${billingOf(p)}` : p.harness ? "Not installed on the server." : "No key. Add one on the server.",
    }));
}

/** The provider row shows only with more than two providers. */
export function showRail(entries: ProviderEntry[]): boolean {
  return entries.length > 2;
}

export function findModel(catalog: ModelEntry[], ref: string | null | undefined): ModelEntry | undefined {
  if (!ref) return undefined;
  return catalog.find((m) => m.ref === ref) ?? catalog.find((m) => m.id === ref);
}

/** `400k`, `1M`, `32k`. */
export function formatContext(tokens: number): string {
  if (tokens >= 1_000_000) return `${+(tokens / 1_000_000).toFixed(1)}M`;
  return `${Math.round(tokens / 1000)}k`;
}

/** The levels of a model, for the segmented bar. */
export function effortLevels(catalog: ModelEntry[], ref: string | null | undefined): string[] {
  return findModel(catalog, ref)?.efforts ?? [];
}

/** The effort to use: the wanted level when the model has it, else its default, else none. */
export function effortFor(model: Pick<ModelEntry, "efforts" | "defaultEffort"> | undefined, wanted: string | null | undefined): string | null {
  if (!model || model.efforts.length === 0) return null;
  if (wanted && model.efforts.includes(wanted)) return wanted;
  if (model.defaultEffort && model.efforts.includes(model.defaultEffort)) return model.defaultEffort;
  return model.efforts[Math.floor((model.efforts.length - 1) / 2)];
}

/** The pinned and recent refs of a person. */
export interface ModelMemory {
  pinned: string[];
  recent: string[];
}

export const EMPTY_MODEL_MEMORY: ModelMemory = { pinned: [], recent: [] };

export function touchRecent(memory: ModelMemory, ref: string): ModelMemory {
  return { ...memory, recent: [ref, ...memory.recent.filter((r) => r !== ref)].slice(0, RECENT_LIMIT) };
}

export function togglePin(memory: ModelMemory, ref: string): ModelMemory {
  const pinned = memory.pinned.includes(ref) ? memory.pinned.filter((r) => r !== ref) : [...memory.pinned, ref];
  return { ...memory, pinned };
}

/** The memory read back from storage; anything that is not a list of refs is dropped. */
export function parseModelMemory(text: string | null): ModelMemory {
  try {
    const raw = JSON.parse(text ?? "null") as { pinned?: unknown; recent?: unknown } | null;
    const refs = (v: unknown) => (Array.isArray(v) ? v.filter((r): r is string => typeof r === "string") : []);
    return { pinned: refs(raw?.pinned), recent: refs(raw?.recent) };
  } catch {
    return EMPTY_MODEL_MEMORY;
  }
}

/** Each word of the query must be in the model name, its id, or the provider name. */
export function searchModels(catalog: ModelEntry[], query: string): ModelEntry[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return catalog;
  return catalog.filter((m) => {
    const text = `${m.name} ${m.providerName} ${m.ref}`.toLowerCase();
    return words.every((w) => text.includes(w));
  });
}

export interface PickerSection {
  label: string | null;
  models: ModelEntry[];
  /** The rows show the provider name: the list mixes providers. */
  showProvider: boolean;
}

/**
 * The rows of the Model sheet. A query searches every model. With no query,
 * the `recent` tab shows pinned models first, then recent ones (and, with no
 * provider row, all other models). A provider tab shows the models of one provider.
 */
export function pickerSections(input: { catalog: ModelEntry[]; memory: ModelMemory; query: string; tab: string; rail: boolean }): PickerSection[] {
  const { catalog, memory, tab, rail } = input;
  const query = input.query.trim();
  if (query) return [{ label: null, models: searchModels(catalog, query), showProvider: true }];
  if (rail && tab !== RECENT_TAB) return [{ label: null, models: catalog.filter((m) => m.provider === tab), showProvider: false }];
  const byRef = new Map(catalog.map((m) => [m.ref, m]));
  const pick = (refs: string[]) => refs.map((r) => byRef.get(r)).filter((m): m is ModelEntry => !!m);
  const pinned = pick(memory.pinned);
  const recent = pick(memory.recent.filter((r) => !memory.pinned.includes(r)));
  const shown = new Set([...pinned, ...recent].map((m) => m.ref));
  const others = rail ? [] : catalog.filter((m) => !shown.has(m.ref));
  return [
    { label: "Pinned", models: pinned, showProvider: true },
    { label: "Recent", models: recent, showProvider: true },
    { label: "All models", models: others, showProvider: true },
  ].filter((s) => s.models.length > 0);
}

/** Fills the recent list from the threads, newest first, so it is not empty on the first day. */
export function withThreadModels(memory: ModelMemory, threads: { model: string; activeAt: number }[]): ModelMemory {
  const used = [...threads]
    .sort((a, b) => b.activeAt - a.activeAt)
    .map((t) => t.model)
    .filter(Boolean);
  return { ...memory, recent: [...new Set([...memory.recent, ...used])].slice(0, RECENT_LIMIT) };
}
