import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { createMockBridge } from "../lib/mock";
import {
  NO_PUBLIC_LISTENER,
  PAIR_URL_PREFIX,
  defaultPeerName,
  expiryLabel,
  pairUrl,
  pairingError,
  validPeerName,
} from "../lib/pairing";
import { Devices } from "../shell/Devices";

describe("pairing helpers", () => {
  it("encodes pairing URLs and formats expiry countdowns", () => {
    const link = "helyx-pair:1:eyJhIjoiaDo0In0_-";
    const url = pairUrl(link);
    expect(url).toBe("helyx://pair?link=helyx-pair%3A1%3AeyJhIjoiaDo0In0_-");
    expect(url.startsWith(PAIR_URL_PREFIX)).toBe(true);
    expect(decodeURIComponent(url.slice(PAIR_URL_PREFIX.length))).toBe(link);

    for (const [elapsed, want] of [[0, "Expires in 10:00"], [18_500, "Expires in 9:42"], [599_999, "Expires in 0:01"], [600_000, "Expired"]] as const) {
      expect(expiryLabel(600_000, elapsed), `elapsed=${elapsed}`).toBe(want);
    }
  });

  it("validates device names and picks non-colliding defaults", () => {
    for (const ok of ["iphone", "mobile_0a1f", "a".repeat(64)]) expect(validPeerName(ok), `valid:${ok}`).toBe(true);
    for (const bad of ["", "a".repeat(65), "iPhone", "my-phone", "my phone", "télé"]) expect(validPeerName(bad), `invalid:${bad}`).toBe(false);

    expect(defaultPeerName([])).toBe("iphone");
    expect(defaultPeerName(["ipad"])).toBe("iphone");
    const rolls = [0, 0, 0.5];
    expect(defaultPeerName(["iphone", "mobile_0000"], () => rolls.shift()!)).toBe("mobile_8000");
    expect(validPeerName(defaultPeerName(["iphone"]))).toBe(true);
  });

  it("maps pairing error codes and preserves uncoded messages", () => {
    expect(NO_PUBLIC_LISTENER).toBe(
      'Run "helyx dev --public" (or start the server with --public host:port) to pair remote devices.',
    );
    for (const code of ["no_public_listener", "unauthorized", "not_paired"]) {
      expect(pairingError(new Error(`${code}: the server has no public listener`)), code).toBe(NO_PUBLIC_LISTENER);
    }
    const cases: [string, unknown, string | RegExp][] = [
      ["too_many_links", new Error("too_many_links: too many links"), /Too many pairing codes/],
      ["forbidden", new Error("forbidden: no"), /owner of this server/],
      ["bad_params", new Error("bad_params: a param is missing"), /1 to 64 characters/],
      ["timeout", "timeout", /did not answer/],
      ["passthrough", new Error("Timed out waiting for server reply"), "Timed out waiting for server reply"],
    ];
    for (const [label, input, want] of cases) {
      if (want instanceof RegExp) expect(pairingError(input), label).toMatch(want);
      else expect(pairingError(input), label).toBe(want);
    }
  });
});

describe("pairing bridge and panel", () => {
  it("mock bridge creates a server-shaped link, lists/revokes peers, and rejects bad names", async () => {
    const bridge = createMockBridge();
    const made = await bridge.pairCreate("iphone_2");
    expect(made.expires_ms).toBe(600_000);
    expect(made.link).toMatch(/^helyx-pair:1:[A-Za-z0-9_-]+$/);
    const body = made.link.slice("helyx-pair:1:".length).replace(/-/g, "+").replace(/_/g, "/");
    expect(JSON.parse(atob(body))).toMatchObject({ k: "client", n: "iphone_2" });

    const before = await bridge.pairList();
    expect(before.map((p) => `${p.kind}:${p.name}`)).toContain("client:iphone");
    await bridge.pairRevoke("client", "iphone");
    const after = await bridge.pairList();
    expect(after.map((p) => `${p.kind}:${p.name}`)).not.toContain("client:iphone");
    expect(after).toHaveLength(before.length - 1);

    await expect(bridge.pairCreate("My Phone")).rejects.toThrow(/^bad_params/);
  });

  it("Devices panel first shows the create action and loading state", () => {
    const pending = () => new Promise<never>(() => {});
    const html = renderToStaticMarkup(<Devices bridge={{ pairCreate: pending, pairList: pending, pairRevoke: pending }} copy={() => {}} />);
    for (const part of ["Create pairing QR", 'aria-label="Device name"', "Loading the paired devices"]) expect(html, part).toContain(part);
    expect(html).not.toContain("Pairing QR code");
  });
});
