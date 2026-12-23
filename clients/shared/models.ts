// The parts of the model picker that do not depend on the shape of the
// provider list: model refs, names from ids, the search, and the pins. Each
// client builds its own catalog entries from the provider list of its wire.

/** The test provider of the server; a person never picks it. */
const INTERNAL = new Set(["fake"]);

export function isInternalProvider(id: string): boolean {
  return INTERNAL.has(id);
}

/** A model ref is `provider/model`. */
export function modelRef(provider: string, model: string): string {
  return `${provider}/${model}`;
}

/** The name of a provider id, in words: `open-router` is `Open Router`. */
export function providerIdName(id: string): string {
  return id
    .split(/[-_]/)
    .map((w) => (w ? w[0].toUpperCase() + w.slice(1) : w))
    .join(" ");
}

/** `400k`, `1M`, `32k`. */
export function formatContext(tokens: number): string {
  if (tokens >= 1_000_000) return `${+(tokens / 1_000_000).toFixed(1)}M`;
  return `${Math.round(tokens / 1000)}k`;
}

/** Adds a model to the pins, or removes it. */
export function togglePin<M extends { pinned: string[] }>(memory: M, ref: string): M {
  const pinned = memory.pinned.includes(ref) ? memory.pinned.filter((r) => r !== ref) : [...memory.pinned, ref];
  return { ...memory, pinned };
}

/** How a model or provider bills: confirmed plan, direct API key, or managed by the provider/CLI. */
export type Billing = "subscription" | "api" | "unknown";

export const BILLING_LABELS = {
  subscription: "Subscription",
  api: "Pay per token",
  unknown: "Managed by provider",
} as const;

/** Human label for a billing value; never guesses `"Subscription"` when billing is absent. */
export function billingLabel(billing: string | null | undefined, harness: boolean): string {
  const raw = billing?.trim();
  if (!raw) return harness ? BILLING_LABELS.unknown : BILLING_LABELS.api;
  switch (raw.toLowerCase()) {
    case "subscription":
      return BILLING_LABELS.subscription;
    case "api":
    case "pay per token":
      return BILLING_LABELS.api;
    case "unknown":
    case "managed by provider":
      return BILLING_LABELS.unknown;
    default:
      return raw;
  }
}

/**
 * Resolves one consistent billing label for a provider across every listed model.
 * Every listed model must agree on one label; missing per-model billing counts as
 * unknown on a harness, and mixed billing falls back to `"Managed by provider"`.
 */
export function providerBilling(
  models: readonly string[],
  billingFor: (model: string) => string | null | undefined,
  harness: boolean,
  explicitBilling?: string | null,
): string {
  if (explicitBilling?.trim()) return billingLabel(explicitBilling, harness);
  if (models.length === 0) return harness ? BILLING_LABELS.unknown : BILLING_LABELS.api;
  const labels = new Set<string>();
  for (const model of models) {
    labels.add(billingLabel(billingFor(model), harness));
  }
  return labels.size === 1 ? [...labels][0] : BILLING_LABELS.unknown;
}

/** Why a provider is unavailable or has no models (wire snake_case or UniFFI camelCase). */
export type ProviderReason = "not_found" | "unauthenticated" | "no_models" | "unavailable" | "notFound" | "noModels";

/** Normalizes a provider reason into a short user-facing status note, or null when none applies. */
export function providerReasonText(reason: string | null | undefined, harness: boolean): string | null {
  switch (reason) {
    case "not_found":
    case "notFound":
      return harness ? "Not installed on the server." : "No key. Add one on the server.";
    case "unauthenticated":
      return "Not signed in. Run the CLI login command on the server.";
    case "no_models":
    case "noModels":
      return "No models available for this account.";
    case "unavailable":
      return "Could not check models right now. Try again.";
    default:
      return null;
  }
}

/** Each word of the query must be in the model name, the provider name, or the ref. */
export function searchModels<M extends { name: string; providerName: string; ref: string }>(catalog: M[], query: string): M[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return catalog;
  return catalog.filter((m) => {
    const text = `${m.name} ${m.providerName} ${m.ref}`.toLowerCase();
    return words.every((w) => text.includes(w));
  });
}
