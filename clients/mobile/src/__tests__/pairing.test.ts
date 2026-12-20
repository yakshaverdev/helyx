import { describe, expect, it } from "vitest";
import { formatRoute, formatRouteKinds, parsePairLink, routeBadge, routeKind, splitAddress, unwrapLink } from "../lib/pairing";

const b64url = (s: string) => btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const PIN = "A".repeat(43);
const link = (fields: object) => `helyx-pair:1:${b64url(JSON.stringify(fields))}`;
const GOOD = link({ a: "192.168.1.20:7878", t: "tok", p: PIN, k: "client", n: "studio" });

describe("parsePairLink", () => {
  it("reads a raw link", () => {
    const r = parsePairLink(GOOD);
    expect(r).toEqual({ ok: true, value: { link: GOOD, name: "studio", host: "192.168.1.20", port: 7878, routes: [] } });
  });

  it("reads a helyx://pair?link= URL with a percent-encoded link", () => {
    const r = parsePairLink(`helyx://pair?v=1&link=${encodeURIComponent(GOOD)}`);
    expect(r.ok && r.value.link).toBe(GOOD);
    expect(r.ok && r.value.name).toBe("studio");
  });

  it("reads more routes when the link carries them", () => {
    const r = parsePairLink(link({ a: "192.168.1.20:7878", t: "t", p: PIN, k: "client", n: "studio", r: ["100.101.7.3:7878", "bad"] }));
    expect(r.ok && r.value.routes).toEqual([{ host: "100.101.7.3", port: 7878 }]);
  });

  it("reads an IPv6 address in brackets", () => {
    expect(splitAddress("[fd00::1]:7878")).toEqual({ host: "fd00::1", port: 7878 });
  });

  it.each([
    ["an empty text", ""],
    ["another scheme", "https://example.com"],
    ["a URL with no link", "helyx://pair?v=1"],
    ["a body that is not base64url", "helyx-pair:1:***"],
    ["a body that is not JSON", `helyx-pair:1:${b64url("nope")}`],
    ["a link for a node", link({ a: "h:1", t: "t", p: PIN, k: "node", n: "studio" })],
    ["a bad name", link({ a: "h:1", t: "t", p: PIN, k: "client", n: "Studio!" })],
    ["a bad port", link({ a: "h:99999", t: "t", p: PIN, k: "client", n: "studio" })],
    ["a missing token", link({ a: "h:1", p: PIN, k: "client", n: "studio" })],
    ["a link over its size", `helyx-pair:1:${"A".repeat(3000)}`],
    ["a base64url body of length 4n+1", "helyx-pair:1:abcde"],
    ["a body with invalid UTF-8 bytes", `helyx-pair:1:${b64url('{"a":"\xff:443","t":"t","p":"' + PIN + '","k":"client","n":"studio"}')}`],
  ])("refuses %s", (_, text) => {
    expect(parsePairLink(text).ok).toBe(false);
  });

  it("decodes multi-byte UTF-8 JSON bodies cleanly", () => {
    const bytes = new TextEncoder().encode(JSON.stringify({ a: "192.168.1.20:7878", t: "tok-é", p: PIN, k: "client", n: "studio" }));
    const body = b64url(Array.from(bytes, (b) => String.fromCharCode(b)).join(""));
    const r = parsePairLink(`helyx-pair:1:${body}`);
    expect(r.ok && r.value.name).toBe("studio");
  });

  it("refuses a URL whose link escape is broken", () => {
    expect(unwrapLink("helyx://pair?link=%E0%A4%A")).toBeNull();
  });
});

describe("routes", () => {
  it("names the network of a host", () => {
    expect(routeKind("192.168.1.20")).toBe("LAN");
    expect(routeKind("10.0.0.4")).toBe("LAN");
    expect(routeKind("studio.local")).toBe("LAN");
    expect(routeKind("100.101.7.3")).toBe("Tailscale");
    expect(routeKind("studio.tail1234.ts.net")).toBe("Tailscale");
    expect(routeKind("127.0.0.1")).toBe("Local");
    expect(routeKind("8.8.8.8")).toBe("Internet");
  });

  it("formats the routes of a link and the badge", () => {
    const routes = [
      { host: "192.168.1.20", port: 7878 },
      { host: "100.101.7.3", port: 7878 },
    ];
    expect(formatRouteKinds(routes)).toBe("LAN · Tailscale");
    expect(routeBadge("studio", routes[1], true)).toBe("studio · Tailscale");
    expect(routeBadge("studio", routes[0], false)).toBe("Connecting");
    expect(formatRoute({ host: "fd00::1", port: 1 })).toBe("[fd00::1]:1");
  });
});
