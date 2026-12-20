// The pairing link of a server: `helyx-pair:1:<base64url JSON>`, as the text
// itself or inside a `helyx://pair?link=` URL. The Rust core parses the link
// again before it connects; this parse lets the gate show the server and its
// routes, and refuses a bad link before a native call.

import { readPairLink, unwrapPairLink, type PairLinkFault } from "../../../shared/pairing";
import type { Route } from "./types";

export interface PairLink {
  /** The raw link text, ready for `connectPair`. */
  link: string;
  name: string;
  host: string;
  port: number;
  /** More routes to the same server, when the link carries them. */
  routes: Route[];
}

export type ParseResult = { ok: true; value: PairLink } | { ok: false; reason: string };

const fail = (reason: string): ParseResult => ({ ok: false, reason });

/** `host:port`, `[v6]:port`, or `v6::addr:port`, split at the last colon. */
export function splitAddress(address: string): Route | null {
  const at = address.lastIndexOf(":");
  if (at <= 0) return null;
  const host = address.slice(0, at).replace(/^\[(.*)\]$/, "$1").trim();
  const port = Number(address.slice(at + 1));
  if (!host || !Number.isInteger(port) || port < 1 || port > 65535) return null;
  return { host, port };
}

/** The link text of a `helyx://pair?link=` URL, or the text itself. */
export function unwrapLink(text: string): string | null {
  const unwrapped = unwrapPairLink(text);
  return unwrapped.ok ? unwrapped.link : null;
}

const FAULTS: { [fault in PairLinkFault]: string } = {
  no_link: "The URL has no pairing link.",
  bad_escape: "The URL has no pairing link.",
  too_long: "The link is too long.",
  prefix: "This is not a Helyx pairing link.",
  base64: "The link is damaged.",
  json: "The link is damaged.",
  not_object: "The link is damaged.",
  field: "The link misses a field.",
  kind: "The link is not for a client app.",
  name: "The link has a bad name.",
};

export function parsePairLink(text: string): ParseResult {
  const read = readPairLink(text);
  if (!read.ok) return fail(FAULTS[read.fault]);
  const address = splitAddress(read.address);
  if (!address) return fail("The link has a bad address.");
  const routes = Array.isArray(read.routes)
    ? read.routes.flatMap((r) => (typeof r === "string" ? [splitAddress(r)].filter((x): x is Route => x !== null) : []))
    : [];
  return { ok: true, value: { link: read.link, name: read.name, host: address.host, port: address.port, routes } };
}

export type RouteKind = "LAN" | "Tailscale" | "Local" | "Internet";

function ipv4(host: string): number[] | null {
  const parts = host.split(".");
  if (parts.length !== 4) return null;
  const nums = parts.map(Number);
  return nums.every((x, i) => Number.isInteger(x) && x >= 0 && x <= 255 && parts[i] !== "") ? nums : null;
}

/** What kind of network a host is on, for the route badge. */
export function routeKind(host: string): RouteKind {
  const h = host.toLowerCase();
  if (h === "localhost" || h === "::1") return "Local";
  if (h.endsWith(".ts.net")) return "Tailscale";
  if (h.endsWith(".local") || h.endsWith(".lan") || h.startsWith("fe80:") || h.startsWith("fd")) return "LAN";
  const ip = ipv4(h);
  if (!ip) return "Internet";
  const [a, b] = ip;
  if (a === 127) return "Local";
  if (a === 100 && b >= 64 && b <= 127) return "Tailscale";
  if (a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168)) return "LAN";
  return "Internet";
}

/** `LAN · Tailscale`: the kinds of the routes, in order, each once. */
export function formatRouteKinds(routes: Route[]): string {
  return [...new Set(routes.map((r) => routeKind(r.host)))].join(" · ");
}

/** `studio · LAN`: the name of the server and the kind of the route in use. */
export function routeBadge(name: string, route: Route | null, connected: boolean): string {
  if (!connected || !route) return "Connecting";
  return `${name} · ${routeKind(route.host)}`;
}

/** `192.168.1.20:7878`, with brackets for an IPv6 host. */
export function formatRoute(route: Route): string {
  return route.host.includes(":") ? `[${route.host}]:${route.port}` : `${route.host}:${route.port}`;
}
