// The model catalog of the Model sheet: the search over model and provider
// names, the `Recent and pinned` default, the provider row, and the effort
// levels of each model.

import {
  isInternalProvider,
  modelRef,
  providerBilling,
  providerIdName as providerName,
  providerReasonText,
  searchModels,
  type Billing,
} from "../../../shared/models";
import type { ModelInfo, Provider } from "./types";

export { formatContext, modelRef, providerIdName as providerName, searchModels, togglePin } from "../../../shared/models";

export const RECENT_TAB = "recent";
export const RECENT_LIMIT = 6;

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

const ready = (providers: Provider[]) => providers.filter((p) => !isInternalProvider(p.id) && p.available && p.models.length > 0);

function infoOf(provider: Provider, model: string): ModelInfo | undefined {
  return provider.modelInfo.find((m) => m.id === model);
}

/**
 * Resolves a model's billing from new `billing` or legacy `subscription` fields.
 * Legacy `subscription: true` on a harness came from older servers/binaries that
 * marked every CLI harness as a subscription, so treat it as `"unknown"`.
 */
export function modelBilling(info: ModelInfo | undefined, harness: boolean): Billing {
  if (info?.billing === "subscription" || info?.billing === "api" || info?.billing === "unknown") {
    return info.billing;
  }
  if (info?.subscription === false) return "api";
  if (info?.subscription === true) return harness ? "unknown" : "subscription";
  return harness ? "unknown" : "api";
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
        context: info?.contextWindow ?? null,
        efforts: info?.effortLevels ?? [],
        defaultEffort: info?.defaultEffort ?? null,
      };
    }),
  );
}

export function billingOf(provider: Provider): string {
  const byId = new Map(provider.modelInfo.map((m) => [m.id, m]));
  return providerBilling(
    provider.models,
    (m) => modelBilling(byId.get(m), provider.harness),
    provider.harness,
  );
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
    .filter((p) => !isInternalProvider(p.id))
    .map((p) => {
      const reasonText = providerReasonText(p.reason, p.harness);
      const state = p.available
        ? reasonText && p.models.length === 0
          ? `Ready · ${billingOf(p)} · ${reasonText}`
          : `Ready · ${billingOf(p)}`
        : (reasonText ?? (p.harness ? "Not installed on the server." : "No key. Add one on the server."));
      return { id: p.id, name: providerName(p.id), state };
    });
}

/** The provider row shows only with more than two providers. */
export function showRail(entries: ProviderEntry[]): boolean {
  return entries.length > 2;
}

export function findModel(catalog: ModelEntry[], ref: string | null | undefined): ModelEntry | undefined {
  if (!ref) return undefined;
  return catalog.find((m) => m.ref === ref) ?? catalog.find((m) => m.id === ref);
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
