// Deep-link parsing and server resolution for Helyx Mobile:
// - `helyx://pair?link=...` -> pairing confirmation
// - `helyx://thread/<id>[?server=...]` -> open thread
// - `helyx://server/<name>[?screen=<screenId>]` -> switch directly to a paired app (iOS Shortcuts)

import { serverDisplayName, serverKeyOf, type ServerConfig } from "./store";

const MAX_URL_BYTES = 4_096;
const MAX_NAME_BYTES = 256;
const CONTROL_CHAR_RE = /[\u0000-\u001f\u007f]/;
const SCREEN_ID_RE = /^[A-Za-z0-9._-]{1,64}$/;

export type DeepLink =
  | { kind: "pair"; url: string }
  | { kind: "thread"; id: string; server?: string }
  | { kind: "server"; name: string; screen?: string };

/** Parses a `helyx://` deep link into a typed action, or `null` if unsupported/malformed. */
export function parseDeepLink(url: string): DeepLink | null {
  if (typeof url !== "string" || url.length === 0 || url.length > MAX_URL_BYTES) return null;
  if (url.startsWith("helyx://pair?")) {
    return { kind: "pair", url };
  }

  const threadMatch = /^helyx:\/\/thread\/([^/?#]+)(?:\?([^#]*))?(?:#.*)?$/.exec(url);
  if (threadMatch) {
    try {
      const id = decodeURIComponent(threadMatch[1]).trim();
      if (!id || CONTROL_CHAR_RE.test(id)) return null;
      const server = parseQueryParam(threadMatch[2] ?? "", "server");
      return server && server.length <= MAX_NAME_BYTES && !CONTROL_CHAR_RE.test(server)
        ? { kind: "thread", id, server }
        : { kind: "thread", id };
    } catch {
      return null;
    }
  }

  const serverMatch = /^helyx:\/\/server\/([^/?#]+)(?:\/)?(?:\?([^#]*))?(?:#.*)?$/.exec(url);
  if (serverMatch) {
    try {
      const name = decodeURIComponent(serverMatch[1]).trim();
      if (!name || name.length > MAX_NAME_BYTES || CONTROL_CHAR_RE.test(name)) return null;
      const rawScreen = parseQueryParam(serverMatch[2] ?? "", "screen");
      const screen = rawScreen && SCREEN_ID_RE.test(rawScreen) ? rawScreen : undefined;
      return screen ? { kind: "server", name, screen } : { kind: "server", name };
    } catch {
      return null;
    }
  }

  return null;
}

function parseQueryParam(query: string, targetKey: string): string | undefined {
  if (!query) return undefined;
  for (const part of query.split("&")) {
    const eq = part.indexOf("=");
    if (eq <= 0) continue;
    if (part.slice(0, eq) !== targetKey) continue;
    try {
      const value = decodeURIComponent(part.slice(eq + 1).replace(/\+/g, " ")).trim();
      if (value) return value;
    } catch {
      return undefined;
    }
  }
  return undefined;
}

/**
 * Resolves a `helyx://server/<name>` target against saved servers:
 * 1. Exact display name match (`label ?? name`)
 * 2. Case-insensitive display name match
 * 3. Exact peer `name` or `pin` match
 * 4. Exact `serverKeyOf(server)` match (disambiguates identically named entries)
 */
export function findServerByDeepLink(
  servers: readonly ServerConfig[],
  query: string,
): ServerConfig | null {
  const needle = query.trim();
  if (!needle) return null;
  const exactLabel = servers.find((s) => serverDisplayName(s) === needle);
  if (exactLabel) return exactLabel;
  const lower = needle.toLowerCase();
  const ciLabel = servers.find((s) => serverDisplayName(s).toLowerCase() === lower);
  if (ciLabel) return ciLabel;
  const byPeerOrPin = servers.find(
    (s) => s.name === needle || (s.kind === "paired" && s.pin === needle),
  );
  if (byPeerOrPin) return byPeerOrPin;
  return servers.find((s) => serverKeyOf(s) === needle) ?? null;
}

/** Builds a copyable `helyx://server/...` Shortcut URL for a saved server. */
export function serverShortcutUrl(
  server: ServerConfig,
  allServers?: readonly ServerConfig[],
): string {
  const display = serverDisplayName(server);
  const lower = display.toLowerCase();
  const ambiguous =
    Array.isArray(allServers) &&
    allServers.filter((s) => serverDisplayName(s).toLowerCase() === lower).length > 1;
  const target = ambiguous ? serverKeyOf(server) : display;
  return `helyx://server/${encodeURIComponent(target)}`;
}
