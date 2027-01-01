// Forward-compatible schema version & unknown-node fallback helpers for
// declarative `Helyx.UI` trees and `"ui"` chat `UIBlock`s.

export const UI_SCHEMA_VERSION = 1;
export const DEFAULT_UI_FALLBACK_TEXT = "Unsupported content (update Helyx to view)";

export function isSupportedUiVersion(version: unknown): boolean {
  return typeof version === "number" && Number.isInteger(version) && version >= 1 && version <= UI_SCHEMA_VERSION;
}

/**
 * Resolves a human-readable fallback string for an unknown/future `Helyx.UI`
 * node or unsupported schema version. Never throws on malformed data.
 */
export function resolveUiFallbackText(node: unknown, fallbackText?: string | null): string {
  const fromBlock = nonEmpty(fallbackText);
  if (fromBlock) return fromBlock;
  if (node && typeof node === "object" && !Array.isArray(node)) {
    const rec = node as Record<string, unknown>;
    const candidate =
      nonEmpty(rec.fallback) ??
      nonEmpty(rec.text) ??
      nonEmpty(rec.title) ??
      nonEmpty(rec.label);
    if (candidate) return candidate;
  }
  return DEFAULT_UI_FALLBACK_TEXT;
}

function nonEmpty(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}
