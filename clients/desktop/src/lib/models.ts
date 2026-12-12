// The model catalogue of the picker: providers and models, the names and the
// generations of the models, the favorites, and the search over all of them.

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

/** The words of a model id that have their own spelling. */
const SPELLING: Record<string, string> = { gpt: "GPT", glm: "GLM", oss: "OSS", ai: "AI", deepseek: "DeepSeek", openai: "OpenAI" };
/** A word that joins the version after it with a hyphen, as `GPT-5.1`. */
const JOINS = new Set(["GPT", "GLM"]);

/**
 * The name of a model for a person, from its id: `claude-opus-4-5-20251101`
 * is `Claude Opus 4.5`. The picker uses it when the server gives no display
 * name, or gives the id again.
 */
export function formatModelName(id: string): string {
  const base = (id.split("/").pop() ?? id).replace(/[-_](20\d{6}|\d{4}-\d{2}-\d{2}|latest)$/i, "");
  // `o3-mini` is the name as its vendor writes it.
  if (/^o\d/i.test(base)) return base;
  const parts = base.split(/[-_\s]+/).filter(Boolean);
  if (parts.length === 0) return id;
  const words: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    let part = parts[i];
    // Two short numbers in a row are one version: `4-5` is 4.5.
    if (/^\d{1,2}$/.test(part) && /^\d{1,2}$/.test(parts[i + 1] ?? "")) part = `${part}.${parts[++i]}`;
    const word = SPELLING[part.toLowerCase()] ?? (/^\d+b$/i.test(part) ? part.toUpperCase() : /^\d/.test(part) ? part : part[0].toUpperCase() + part.slice(1));
    const before = words[words.length - 1];
    if (before && JOINS.has(before) && /^\d/.test(word)) words[words.length - 1] = `${before}-${word}`;
    else words.push(word);
  }
  return words.join(" ");
}

/** The short name of a model, for a narrow head: `Claude Fable 5.2` is `Fable 5.2`. */
export function shortModelName(name: string): string {
  const words = name.split(" ");
  return words.length >= 3 ? words.slice(1).join(" ") : name;
}

/** The family and the major version of a model id: `claude-opus-4-1` is `claude`, 4. */
function generationOf(id: string): { family: string; major: number } | null {
  const base = (id.split("/").pop() ?? id).toLowerCase();
  const family = /^[a-z]+/.exec(base)?.[0];
  if (!family) return null;
  for (const hit of base.matchAll(/\d+/g)) {
    // A long number is a date. A number before `b` is a size, as `70b`.
    if (hit[0].length > 3 || base[hit.index + hit[0].length] === "b") continue;
    return { family, major: Number(hit[0]) };
  }
  return null;
}

/**
 * The models of an earlier generation, for a server that does not flag them.
 * A model is earlier when its provider has a model of the same family with a
 * higher major version: `gpt-4.1` next to `gpt-5.1`. A model with no version
 * is current.
 */
export function legacyModels(ids: string[]): Set<string> {
  const newest = new Map<string, number>();
  const known = ids.flatMap((id) => {
    const generation = generationOf(id);
    if (!generation) return [];
    newest.set(generation.family, Math.max(newest.get(generation.family) ?? 0, generation.major));
    return [{ id, ...generation }];
  });
  return new Set(known.filter((m) => m.major < newest.get(m.family)!).map((m) => m.id));
}

export interface ModelEntry {
  ref: string;
  name: string;
  /** The name with no vendor word, for a narrow head. */
  short: string;
  provider: string;
  providerName: string;
  /** The context window in tokens, when known. */
  context: number | null;
  /** The thinking levels, lowest first. Empty: the model has no level. */
  efforts: string[];
  /** The model's default thinking level, when reported by the server. */
  defaultEffort: string | null;
  /** The provider is at its limit. */
  limited: boolean;
  /** An earlier generation: the picker shows it behind `Show more`. */
  legacy: boolean;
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

/** An entry for a model ref that no ready provider lists, as the model of an old thread. */
export function unknownModel(ref: string): ModelEntry {
  const [provider, ...rest] = ref.split("/");
  const name = formatModelName(rest.join("/") || ref);
  return { ref, name, short: shortModelName(name), provider, providerName: providerName({ id: provider }), context: null, efforts: [], defaultEffort: null, limited: false, legacy: false };
}

export function modelCatalog(providers: Provider[]): ModelEntry[] {
  return ready(providers).flatMap((p) => {
    const guessed = legacyModels(p.models);
    return p.models.map((model): ModelEntry => {
      const info = p.model_info?.[model];
      // A server that does not format names yet gives the id as the name.
      const name = info?.name && info.name !== model ? info.name : formatModelName(model);
      return {
        ref: modelRef(p.id, model),
        name,
        short: shortModelName(name),
        provider: p.id,
        providerName: providerName(p),
        context: info?.context_window ?? null,
        efforts: info?.efforts ?? [],
        defaultEffort: info?.default_effort ?? null,
        limited: p.limit?.reached ?? false,
        legacy: info?.legacy ?? guessed.has(model),
      };
    });
  });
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

/** The rail shows as soon as one provider is ready, so Favorites and the provider tabs work from the start. */
export function showRail(entries: ProviderEntry[]): boolean {
  return entries.length >= 1;
}

/** The preferred model when it is ready and not at its limit, else the first current model that is not at its limit. */
export function defaultModel(providers: Provider[], preferred?: string | null): string | null {
  const catalog = modelCatalog(providers);
  if (preferred && catalog.some((m) => m.ref === preferred)) return preferred;
  const open = catalog.filter((m) => !m.limited);
  return (open.find((m) => !m.legacy) ?? open[0] ?? catalog[0])?.ref ?? null;
}

/** `400k`, `1M`, `32k`. */
export function formatContext(tokens: number): string {
  if (tokens >= 1_000_000) return `${+(tokens / 1_000_000).toFixed(1)}M`;
  return `${Math.round(tokens / 1000)}k`;
}

/** The thinking level to use with a model: the wanted level, else its default, else its highest level, else none. */
export function effortFor(model: Pick<ModelEntry, "efforts" | "defaultEffort"> | undefined, wanted: string | null | undefined): string | null {
  if (!model || model.efforts.length === 0) return null;
  if (wanted && model.efforts.includes(wanted)) return wanted;
  if (model.defaultEffort && model.efforts.includes(model.defaultEffort)) return model.defaultEffort;
  return model.efforts[model.efforts.length - 1];
}

const EFFORT_NOTES: Record<string, string> = {
  off: "No thinking. The fastest answers.",
  minimal: "Almost no thinking. Very fast answers.",
  low: "Fast answers with the least thinking.",
  medium: "A balance for daily work.",
  high: "Thinks longer on the hard steps.",
  extra: "The most thinking. The slowest level.",
  xhigh: "The most thinking. The slowest level.",
  max: "The most thinking. The slowest level.",
};

/** One sentence on a thinking level, when its name is a known one. */
export function effortNote(level: string | null): string | null {
  return level ? EFFORT_NOTES[level.toLowerCase()] ?? null : null;
}

/** The favorite models of a person, in the order of ⌘1 to ⌘9. Kept in local storage until the server stores it. */
export interface ModelMemory {
  pinned: string[];
}

export const EMPTY_MODEL_MEMORY: ModelMemory = { pinned: [] };

/** Adds a model to the favorites, or removes it. */
export function togglePin(memory: ModelMemory, ref: string): ModelMemory {
  const pinned = memory.pinned.includes(ref) ? memory.pinned.filter((r) => r !== ref) : [...memory.pinned, ref];
  return { ...memory, pinned };
}

/** The favorites that a ready provider still lists, in their order. */
export function favoriteModels(catalog: ModelEntry[], memory: ModelMemory): ModelEntry[] {
  const byRef = new Map(catalog.map((m) => [m.ref, m]));
  return memory.pinned.flatMap((ref) => byRef.get(ref) ?? []);
}

/** Each word of the query must be in the model name, the provider name, or the ref. */
export function searchModels(catalog: ModelEntry[], query: string): ModelEntry[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return catalog;
  return catalog.filter((m) => {
    const text = `${m.name} ${m.providerName} ${m.ref}`.toLowerCase();
    return words.every((w) => text.includes(w));
  });
}

export const FAVORITES_TAB = "favorites";

/** The tab that the popover opens on: Favorites when the current model is a favorite, else the provider of the model. */
export function initialTab(current: ModelEntry | null, memory: ModelMemory, providers: ProviderEntry[]): string {
  if (current && memory.pinned.includes(current.ref)) return FAVORITES_TAB;
  if (current && providers.some((p) => p.id === current.provider)) return current.provider;
  return memory.pinned.length > 0 ? FAVORITES_TAB : providers[0]?.id ?? FAVORITES_TAB;
}

export interface PickerView {
  /** The line above the list. */
  head: string;
  /** The rows that show at once. */
  models: ModelEntry[];
  /** The earlier generations of the open provider. They show after `Show more`. */
  earlier: ModelEntry[];
  /** The list holds more than one provider: each row says where it is from. */
  mixed: boolean;
}

/**
 * The middle pane of the model popover. A query searches all models of all
 * providers and all generations. With no query, Favorites shows the favorite
 * models, and a provider tab shows the current models of one provider, with
 * its earlier generations apart.
 */
export function pickerView(input: { catalog: ModelEntry[]; providers: ProviderEntry[]; memory: ModelMemory; query: string; tab: string }): PickerView {
  const { catalog, providers, memory, tab } = input;
  const query = input.query.trim();
  if (query) {
    const models = searchModels(catalog, query);
    return { head: `${models.length} ${models.length === 1 ? "model" : "models"} in all generations`, models, earlier: [], mixed: true };
  }
  if (tab === FAVORITES_TAB) return { head: "Favorites", models: favoriteModels(catalog, memory), earlier: [], mixed: true };
  const provider = providers.find((p) => p.id === tab);
  const all = catalog.filter((m) => m.provider === tab);
  const current = all.filter((m) => !m.legacy);
  const head = provider ? [provider.name, provider.billing, provider.limit].filter(Boolean).join(" · ") : "";
  // A provider with earlier generations only shows them at once.
  return current.length > 0 ? { head, models: current, earlier: all.filter((m) => m.legacy), mixed: false } : { head, models: all, earlier: [], mixed: false };
}

const KEY = "helyx:models";

export function loadModelMemory(): ModelMemory {
  try {
    const raw = JSON.parse(localStorage.getItem(KEY) ?? "null") as Partial<ModelMemory> | null;
    return { pinned: Array.isArray(raw?.pinned) ? raw.pinned.filter((r): r is string => typeof r === "string") : [] };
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
