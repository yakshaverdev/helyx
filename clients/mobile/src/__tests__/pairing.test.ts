import { describe, expect, it } from "vitest";
import { formatRoute, formatRouteKinds, parsePairLink, routeBadge, routeKind, splitAddress } from "../lib/pairing";

const b64url = (s: string) => btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const PIN = "A".repeat(43);
const link = (fields: object) => `helyx-pair:1:${b64url(JSON.stringify(fields))}`;
const GOOD = link({ a: "192.168.1.20:7878", t: "tok", p: PIN, k: "client", n: "studio" });

describe("parsePairLink", () => {
  it("parses raw links, percent-encoded helyx:// URLs, extra routes, UTF-8 bodies, and IPv6 addresses", () => {
    expect(parsePairLink(GOOD)).toEqual({ ok: true, value: { link: GOOD, name: "studio", host: "192.168.1.20", port: 7878, routes: [] } });

    const url = parsePairLink(`helyx://pair?v=1&link=${encodeURIComponent(GOOD)}`);
    expect(url.ok && url.value.link).toBe(GOOD);
    expect(url.ok && url.value.name).toBe("studio");

    const routed = parsePairLink(
      link({
        a: "192.168.1.20:7878",
        t: "t",
        p: PIN,
        k: "client",
        n: "studio",
        r: [
          "100.101.7.3:7878",
          "[ff::1]:7878",
          "[::ffff:192.0.2.1]:7878",
          "0.0.0.0:7878",
          "0177.0.0.1:7878",
          "224.0.0.1:7878",
          "[::ffff:224.0.0.1]:7878",
          "[::ffff:e000:1]:7878",
          "[::ffff:0:0]:7878",
          "[1::2::3]:7878",
          "0x7f.0.0.1:7878",
          "999.999.0.1:7878",
          "bad host:7878",
          "100.101.7.3:7878",
          "bad",
        ],
      }),
    );
    expect(routed.ok && routed.value.routes).toEqual([
      { host: "100.101.7.3", port: 7878 },
      { host: "ff::1", port: 7878 },
      { host: "::ffff:192.0.2.1", port: 7878 },
    ]);

    const bytes = new TextEncoder().encode(JSON.stringify({ a: "192.168.1.20:7878", t: "tok-é", p: PIN, k: "client", n: "studio" }));
    const utf8 = parsePairLink(`helyx-pair:1:${b64url(Array.from(bytes, (b) => String.fromCharCode(b)).join(""))}`);
    expect(utf8.ok && utf8.value.name).toBe("studio");

    expect(splitAddress("[fd00::1]:7878")).toEqual({ host: "fd00::1", port: 7878 });
  });

  it("refuses malformed, oversized, non-client, or invalid-UTF-8 pairing links", () => {
    const invalid: [string, string][] = [
      ["an empty text", ""],
      ["another scheme", "https://example.com"],
      ["a URL with no link", "helyx://pair?v=1"],
      ["a URL whose link escape is broken", "helyx://pair?link=%E0%A4%A"],
      ["a body that is not base64url", "helyx-pair:1:***"],
      ["a body that is not JSON", `helyx-pair:1:${b64url("nope")}`],
      ["a link for a node", link({ a: "h:1", t: "t", p: PIN, k: "node", n: "studio" })],
      ["a bad name", link({ a: "h:1", t: "t", p: PIN, k: "client", n: "Studio!" })],
      ["a bad port", link({ a: "h:99999", t: "t", p: PIN, k: "client", n: "studio" })],
      ["a missing token", link({ a: "h:1", p: PIN, k: "client", n: "studio" })],
      ["a link over its size", `helyx-pair:1:${"A".repeat(3000)}`],
      ["a base64url body of length 4n+1", "helyx-pair:1:abcde"],
      ["a body with invalid UTF-8 bytes", `helyx-pair:1:${b64url('{"a":"\xff:443","t":"t","p":"' + PIN + '","k":"client","n":"studio"}')}`],
    ];
    for (const [label, text] of invalid) {
      expect(parsePairLink(text).ok, label).toBe(false);
    }
  });
});

describe("routes", () => {
  it("classifies host route kinds and formats route summaries and badges", () => {
    const cases: [string, string][] = [
      ["192.168.1.20", "LAN"], ["10.0.0.4", "LAN"], ["studio.local", "LAN"],
      ["100.101.7.3", "Tailscale"], ["studio.tail1234.ts.net", "Tailscale"],
      ["127.0.0.1", "Local"], ["8.8.8.8", "Internet"],
    ];
    for (const [host, want] of cases) {
      expect(routeKind(host), host).toBe(want);
    }
    const routes = [{ host: "192.168.1.20", port: 7878 }, { host: "100.101.7.3", port: 7878 }];
    expect(formatRouteKinds(routes)).toBe("LAN · Tailscale");
    expect(routeBadge("studio", routes[1], true)).toBe("studio · Tailscale");
    expect(routeBadge("studio", routes[0], false)).toBe("Connecting");
    expect(formatRoute({ host: "fd00::1", port: 1 })).toBe("[fd00::1]:1");
  });
});
