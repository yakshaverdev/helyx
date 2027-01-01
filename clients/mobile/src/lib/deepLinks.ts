// Deep-link parsing and server resolution for Helyx Mobile:
// - `helyx://pair?link=...` -> pairing confirmation
// - `helyx://thread/<id>` -> open thread
// - `helyx://server/<name>[?screen=<screenId>]` -> switch directly to a paired app (iOS Shortcuts)

import { serverKeyOf, type ServerConfig } from "./store";

const MAX_URL_BYTES = 4_096;
const MAX_NAME_BYTES = 256;
const CONTROL_CHAR_RE = /[\u0000-\u001f\u007f]/;
const SCREEN_ID_RE = /^[A-Za-z0-9._-]{1,64}$/;

export type DeepLink =
  | { kind: "pair"; url: string }
  | { kind: "thread"; id: string }
  | { kind: "server"; name: string; screen?: string };

/** Parses a `helyx://` deep link into a typed action, or `null` if unsupported/malformed. */
export function parseDeepLink(url: string): DeepLink | null {
  if (typeof url !== "string" || url.length === 0 || url.length > MAX_URL_BYTES) return null;
  if (url.startsWith("helyx://pair?")) {
    return { kind: "pair", url };
  }

  const threadMatch = /^helyx:\/\/thread\/([^/?#]+)/.exec(url);
  if (threadMatch) {
    try {
      const id = decodeURIComponent(threadMatch[1]).trim();
      if (!id || CONTROL_CHAR_RE.test(id)) return null;
      return { kind: "thread", id };
    } catch {
      return null;
    }
  }

  const serverMatch = /^helyx:\/\/server\/([^/?#]+)(?:\/)?(?:\?([^#]*))?(?:#.*)?$/.exec(url);
  if (serverMatch) {
    try {
      const name = decodeURIComponent(serverMatch[1]).trim();
      if (!name || name.length > MAX_NAME_BYTES || CONTROL_CHAR_RE.test(name)) return null;
      const query = serverMatch[2] ?? "";
      const screen = parseScreenParam(query);
      return screen ? { kind: "server", name, screen } : { kind: "server", name };
    } catch {
      return null;
    }
  }

  return null;
}

function parseScreenParam(query: string): string | undefined {
  if (!query) return undefined;
  for (const part of query.split("&")) {
    const eq = part.indexOf("=");
    if (eq <= 0) continue;
    const key = part.slice(0, eq);
    if (key !== "screen") continue;
    try {
      const value = decodeURIComponent(part.slice(eq + 1).replace(/\+/g, " ")).trim();
      if (SCREEN_ID_RE.test(value)) return value;
    } catch {
      return undefined;
    }
  }
  return undefined;
}

/**
 * Resolves a `helyx://server/<name>` target against saved servers:
 * 1. Exact `name` match
 * 2. Case-insensitive `name` match
 * 3. Exact `serverKeyOf(server)` match (disambiguates identically named entries)
 */
export function findServerByDeepLink(
  servers: readonly ServerConfig[],
  query: string,
): ServerConfig | null {
  const needle = query.trim();
  if (!needle) return null;
  const exact = servers.find((s) => s.name === needle);
  if (exact) return exact;
  const lower = needle.toLowerCase();
  const ci = servers.find((s) => s.name.toLowerCase() === lower);
  if (ci) return ci;
  return servers.find((s) => serverKeyOf(s) === needle) ?? null;
}

/** Builds a copyable `helyx://server/...` Shortcut URL for a saved server. */
export function serverShortcutUrl(
  server: ServerConfig,
  allServers?: readonly ServerConfig[],
): string {
  const lower = server.name.toLowerCase();
  const ambiguous =
    Array.isArray(allServers) &&
    allServers.filter((s) => s.name.toLowerCase() === lower).length > 1;
  const target = ambiguous ? serverKeyOf(server) : server.name;
  return `helyx://server/${encodeURIComponent(target)}`;
}
