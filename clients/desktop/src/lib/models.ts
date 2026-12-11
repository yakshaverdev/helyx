// The model catalogue of the picker: providers and models as text, the
// recent and pinned list, and the search over model and provider names.

import type { Provider } from "./types";

/** The test provider of the server; a person never picks it. */
const INTERNAL = new Set(["fake"]);

export function visibleProviders(providers: Provider[]): Provider[] {
  return providers.filter((p) => !INTERNAL.has(p.id));
}

/** A model ref is `provider/model`. */
export function modelRef(provider: string, model: string): string {
  return `${provider}/${model}`;
}

/** The name of a provider: the name that the server gives, else its id in words. */
export function providerName(provider: Pick<Provider, "id" | "name">): string {
  if (provider.name) return provider.name;
  return provider.id
    .split(/[-_]/)
    .map((w) => (w ? w[0].toUpperCase() + w.slice(1) : w))
    .join(" ");
}

export interface ModelEntry {
  ref: string;
  name: string;
  provider: string;
  providerName: string;
  /** The context window in tokens, when known. */
  context: number | null;
  /** The effort levels, lowest first. Empty: the model has no effort chip. */
  efforts: string[];
  /** The provider is at its limit. */
  limited: boolean;
}

export interface ProviderEntry {
  id: string;
  name: string;
  count: number;
  billing: string;
  limit: string | null;
  limited: boolean;
}

const ready = (providers: Provider[]) => visibleProviders(providers).filter((p) => p.available && p.models.length > 0);

export function modelCatalog(providers: Provider[]): ModelEntry[] {
  return ready(providers).flatMap((p) =>
    p.models.map((model): ModelEntry => {
      const info = p.model_info?.[model];
      return {
        ref: modelRef(p.id, model),
        name: info?.name ?? model,
        provider: p.id,
        providerName: providerName(p),
        context: info?.context_window ?? null,
        efforts: info?.efforts ?? [],
        limited: p.limit?.reached ?? false,
      };
    }),
  );
}

export function providerEntries(providers: Provider[]): ProviderEntry[] {
  return ready(providers).map((p) => ({
    id: p.id,
    name: providerName(p),
    count: p.models.length,
    billing: p.billing ?? (p.harness ? "Subscription" : "Pay per token"),
    limit: p.limit?.text ?? null,
    limited: p.limit?.reached ?? false,
  }));
}

/** The rail shows only with more than two providers. */
export function showRail(entries: ProviderEntry[]): boolean {
  return entries.length > 2;
}

/** The preferred model when it is ready and not at its limit, else the first such model. */
export function defaultModel(providers: Provider[], preferred?: string | null): string | null {
  const catalog = modelCatalog(providers);
  if (preferred && catalog.some((m) => m.ref === preferred)) return preferred;
  return (catalog.find((m) => !m.limited) ?? catalog[0])?.ref ?? null;
}

/** `400k`, `1M`, `32k`. */
export function formatContext(tokens: number): string {
  if (tokens >= 1_000_000) return `${+(tokens / 1_000_000).toFixed(1)}M`;
  return `${Math.round(tokens / 1000)}k`;
}

/** The effort to use with a model: the wanted level when the model has it, else its highest level, else none. */
export function effortFor(model: Pick<ModelEntry, "efforts"> | undefined, wanted: string | null | undefined): string | null {
  if (!model || model.efforts.length === 0) return null;
  if (wanted && model.efforts.includes(wanted)) return wanted;
  return model.efforts[model.efforts.length - 1];
}

/** The pinned and recent model refs of a person. Kept in local storage until the server stores it. */
export interface ModelMemory {
  pinned: string[];
  recent: string[];
}

export const EMPTY_MODEL_MEMORY: ModelMemory = { pinned: [], recent: [] };
export const RECENT_LIMIT = 6;

export function touchRecent(memory: ModelMemory, ref: string): ModelMemory {
  return { ...memory, recent: [ref, ...memory.recent.filter((r) => r !== ref)].slice(0, RECENT_LIMIT) };
}

export function togglePin(memory: ModelMemory, ref: string): ModelMemory {
  const pinned = memory.pinned.includes(ref) ? memory.pinned.filter((r) => r !== ref) : [...memory.pinned, ref];
  return { ...memory, pinned };
}

/** Each word of the query must be in the model name or in the provider name. */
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
  /** Rows show the provider name: the list holds more than one provider. */
  showProvider: boolean;
}

export const RECENT_TAB = "recent";

/**
 * The rows of the model popover. A query searches all models. With no query,
 * the `recent` tab shows pinned models, then recent models; with no rail it
 * also shows all other models. A provider tab shows the models of one provider.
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

/**
 * Fills the recent list by itself: after the stored refs come the models of
 * the threads, newest thread first. So the picker has a recent list from the
 * first day.
 */
export function withThreadModels(memory: ModelMemory, threads: { model: string; active_at: number }[]): ModelMemory {
  const used = [...threads].sort((a, b) => b.active_at - a.active_at).map((t) => t.model);
  return { ...memory, recent: [...new Set([...memory.recent, ...used])].slice(0, RECENT_LIMIT) };
}

const KEY = "helyx:models";

export function loadModelMemory(): ModelMemory {
  try {
    const raw = JSON.parse(localStorage.getItem(KEY) ?? "null") as Partial<ModelMemory> | null;
    const refs = (v: unknown) => (Array.isArray(v) ? v.filter((r): r is string => typeof r === "string") : []);
    return { pinned: refs(raw?.pinned), recent: refs(raw?.recent) };
  } catch {
    return EMPTY_MODEL_MEMORY;
  }
}

export function saveModelMemory(memory: ModelMemory): void {
  try {
    localStorage.setItem(KEY, JSON.stringify(memory));
  } catch {
    // Storage is a convenience; the picker works without it.
  }
}
