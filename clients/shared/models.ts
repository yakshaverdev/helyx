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

/** Each word of the query must be in the model name, the provider name, or the ref. */
export function searchModels<M extends { name: string; providerName: string; ref: string }>(catalog: M[], query: string): M[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return catalog;
  return catalog.filter((m) => {
    const text = `${m.name} ${m.providerName} ${m.ref}`.toLowerCase();
    return words.every((w) => text.includes(w));
  });
}
