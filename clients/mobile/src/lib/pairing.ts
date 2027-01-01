// The pairing link of a server: `helyx-pair:1:<base64url JSON>`, as the text
// itself or inside a `helyx://pair?link=` URL. The Rust core parses the link
// again before it connects; this parse lets the gate show the server and its
// routes, and refuses a bad link before a native call.

import { readPairLink, type PairLinkFault } from "../../../shared/pairing";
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

const MAX_ROUTES = 8;

function validHost(rawHost: string, bracketed: boolean): string | null {
  const host = rawHost.trim().toLowerCase();
  if (!host || host.length > 253 || /\s/.test(host)) return null;
  if (bracketed) {
    if (!/^[0-9a-f:.]+$/.test(host) || !host.includes(":")) return null;
    if (host === "::" || host === "::ffff:0.0.0.0" || host.startsWith("ff")) return null;
    const mapped = host.startsWith("::ffff:") ? ipv4(host.slice(7)) : null;
    if (mapped && (mapped.every((n) => n === 0) || (mapped[0] >= 224 && mapped[0] <= 239))) return null;
    return host;
  }
  if (host.includes(":") || host.includes("[") || host.includes("]")) return null;
  if (!/^[a-z0-9.-]+$/.test(host)) return null;
  const v4 = ipv4(host);
  if (v4) {
    if (v4.every((n) => n === 0) || (v4[0] >= 224 && v4[0] <= 239)) return null;
    return host;
  }
  const labels = host.split(".");
  if (labels.some((l) => !l || l.startsWith("-") || l.endsWith("-"))) return null;
  const lastDigits = /^\d+$/.test(labels[labels.length - 1]);
  const allNumOrHex = labels.every((l) => /^(?:\d+|0x[0-9a-f]+)$/.test(l));
  if (lastDigits || allNumOrHex) return null;
  return host;
}

/** `host:port` or `[v6]:port`, split at the last colon. */
export function splitAddress(address: string): Route | null {
  const trimmed = address.trim();
  const at = trimmed.lastIndexOf(":");
  if (at <= 0) return null;
  const rawHost = trimmed.slice(0, at);
  const bracketed = rawHost.startsWith("[") && rawHost.endsWith("]");
  const host = validHost(bracketed ? rawHost.slice(1, -1) : rawHost, bracketed);
  const portText = trimmed.slice(at + 1);
  if (!/^\d+$/.test(portText)) return null;
  const port = Number(portText);
  if (!host || !Number.isInteger(port) || port < 1 || port > 65535) return null;
  return { host, port };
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
  const seen = new Set<string>([`${address.host}:${address.port}`]);
  const routes: Route[] = [];
  if (Array.isArray(read.routes)) {
    for (const r of read.routes) {
      if (routes.length >= MAX_ROUTES) break;
      if (typeof r !== "string") continue;
      const parsed = splitAddress(r);
      if (!parsed) continue;
      const key = `${parsed.host}:${parsed.port}`;
      if (seen.has(key)) continue;
      seen.add(key);
      routes.push(parsed);
    }
  }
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
