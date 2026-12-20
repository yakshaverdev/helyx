// The text of a pairing link: `helyx-pair:1:<base64url JSON>`, as the text
// itself or inside a `helyx://pair?link=` URL. The Rust core parses the link
// again before it connects (`Link::parse` of `clients/rust/core`); this read
// lets a client refuse a bad link, and show what a good one holds, before a
// native call. Each client gives its own line for each fault and makes its
// own checks of the address.

export const PAIR_LINK_PREFIX = "helyx-pair:1:";
/** The URL of an app that carries a pairing link in its query. */
const PAIR_URL = "helyx://pair?";
const MAX_LINK_BYTES = 2048;

/** A peer name, as `Pairing.name?/1` checks it: 1 to 64 bytes of a-z, 0-9, and `_`. */
const PEER_NAME = /^[a-z0-9_]{1,64}$/;

export function validPeerName(name: string): boolean {
  return PEER_NAME.test(name);
}

/**
 * Why a text is not a pairing link, in the order of the checks: the URL has
 * no `link` field, its escape is broken, the link is over its size, it has
 * another prefix, its body is not base64url, the body is not JSON, the JSON
 * is not an object, a field is missing, the link is not for a client, or its
 * name is not a peer name.
 */
export type PairLinkFault = "no_link" | "bad_escape" | "too_long" | "prefix" | "base64" | "json" | "not_object" | "field" | "kind" | "name";

export type PairLinkRead =
  | {
      ok: true;
      link: string;
      name: string;
      address: string;
      pin: string;
      /** The `r` field as it is: more routes, when the link carries them. */
      routes: unknown;
    }
  | { ok: false; fault: PairLinkFault };

/** The link text of a `helyx://pair?link=` URL, or the trimmed text itself. */
export function unwrapPairLink(text: string): { ok: true; link: string } | { ok: false; fault: "no_link" | "bad_escape" } {
  const trimmed = text.trim();
  if (!trimmed.startsWith(PAIR_URL)) return { ok: true, link: trimmed };
  const field = trimmed
    .slice(PAIR_URL.length)
    .split("&")
    .find((pair) => pair.startsWith("link="));
  if (field === undefined) return { ok: false, fault: "no_link" };
  try {
    return { ok: true, link: decodeURIComponent(field.slice("link=".length)) };
  } catch {
    return { ok: false, fault: "bad_escape" };
  }
}

/** The text of a base64url body, read as UTF-8; null when `atob` refuses it. */
function decodeBody(body: string): string | null {
  let bytes: string;
  try {
    bytes = atob(body.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((body.length + 3) % 4));
  } catch {
    return null;
  }
  try {
    return decodeURIComponent(Array.from(bytes, (c) => `%${c.charCodeAt(0).toString(16).padStart(2, "0")}`).join(""));
  } catch {
    // Not UTF-8: the bytes as they are. The fields that a client reads are ASCII.
    return bytes;
  }
}

/** Reads a pasted or scanned pairing link, up to the checks that all clients share. */
export function readPairLink(text: string): PairLinkRead {
  const unwrapped = unwrapPairLink(text);
  if (!unwrapped.ok) return unwrapped;
  const { link } = unwrapped;
  if (link.length > MAX_LINK_BYTES) return { ok: false, fault: "too_long" };
  if (!link.startsWith(PAIR_LINK_PREFIX)) return { ok: false, fault: "prefix" };
  const body = link.slice(PAIR_LINK_PREFIX.length);
  if (!/^[A-Za-z0-9_-]*$/.test(body)) return { ok: false, fault: "base64" };
  const json = decodeBody(body);
  if (json === null) return { ok: false, fault: "json" };
  let value: unknown;
  try {
    value = JSON.parse(json);
  } catch {
    return { ok: false, fault: "json" };
  }
  if (typeof value !== "object" || value === null) return { ok: false, fault: "not_object" };
  const { a, t, p, k, n, r } = value as { [key: string]: unknown };
  if (typeof a !== "string" || typeof t !== "string" || typeof p !== "string" || typeof k !== "string" || typeof n !== "string") {
    return { ok: false, fault: "field" };
  }
  if (k !== "client") return { ok: false, fault: "kind" };
  if (!validPeerName(n)) return { ok: false, fault: "name" };
  return { ok: true, link, name: n, address: a, pin: p, routes: r };
}
