// The pairing of a device: the URL of the QR code, the device name, the
// lines of the errors of the pair ops, the expiry, the mock bridge, and the
// first markup of the Devices panel.

import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { createMockBridge } from "../lib/mock";
import {
  NO_PUBLIC_LISTENER,
  PAIR_URL_PREFIX,
  defaultPeerName,
  expiryLabel,
  needsPublicListener,
  pairUrl,
  pairingError,
  validPeerName,
} from "../lib/pairing";
import { Devices } from "../shell/Devices";

describe("the pairing URL", () => {
  it("carries the link percent-encoded in the query that the mobile app reads", () => {
    const link = "helyx-pair:1:eyJhIjoiaDo0In0_-";
    const url = pairUrl(link);
    expect(url).toBe("helyx://pair?link=helyx-pair%3A1%3AeyJhIjoiaDo0In0_-");
    expect(url.startsWith(PAIR_URL_PREFIX)).toBe(true);
    expect(decodeURIComponent(url.slice(PAIR_URL_PREFIX.length))).toBe(link);
  });
});

describe("the device name", () => {
  it("is 1 to 64 bytes of a-z, 0-9, and _", () => {
    expect(validPeerName("iphone")).toBe(true);
    expect(validPeerName("mobile_0a1f")).toBe(true);
    expect(validPeerName("a".repeat(64))).toBe(true);
    for (const bad of ["", "a".repeat(65), "iPhone", "my-phone", "my phone", "télé"]) expect(validPeerName(bad)).toBe(false);
  });

  it("defaults to iphone, then to a mobile_ name that no peer has", () => {
    expect(defaultPeerName([])).toBe("iphone");
    expect(defaultPeerName(["ipad"])).toBe("iphone");
    const rolls = [0, 0, 0.5];
    const random = () => rolls.shift()!;
    expect(defaultPeerName(["iphone", "mobile_0000"], random)).toBe("mobile_8000");
    expect(validPeerName(defaultPeerName(["iphone"]))).toBe(true);
  });
});

describe("the error lines", () => {
  it("tell a person to start the server with --public when it has no public listener", () => {
    for (const code of ["no_public_listener", "unauthorized", "not_paired"]) {
      const error = new Error(`${code}: the server has no public listener`);
      expect(pairingError(error)).toBe(NO_PUBLIC_LISTENER);
      expect(needsPublicListener(error)).toBe(true);
    }
    expect(NO_PUBLIC_LISTENER).toBe("Start the server with --public host:port to pair remote devices.");
  });

  it("explain the other codes and keep a line of no code as it is", () => {
    expect(pairingError(new Error("too_many_links: too many links"))).toMatch(/Too many pairing codes/);
    expect(pairingError(new Error("forbidden: no"))).toMatch(/owner of this server/);
    expect(pairingError(new Error("bad_params: a param is missing"))).toMatch(/1 to 64 characters/);
    expect(pairingError("timeout")).toMatch(/did not answer/);
    expect(pairingError(new Error("Timed out waiting for server reply"))).toBe("Timed out waiting for server reply");
    expect(needsPublicListener(new Error("forbidden: no"))).toBe(false);
  });
});

describe("the expiry", () => {
  it("counts down in minutes and seconds, then says Expired", () => {
    expect(expiryLabel(600_000, 0)).toBe("Expires in 10:00");
    expect(expiryLabel(600_000, 18_500)).toBe("Expires in 9:42");
    expect(expiryLabel(600_000, 599_999)).toBe("Expires in 0:01");
    expect(expiryLabel(600_000, 600_000)).toBe("Expired");
  });
});

describe("the mock bridge", () => {
  it("creates a link of the server shape, lists the peers, and revokes one", async () => {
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
  });

  it("refuses a name that the server refuses", async () => {
    await expect(createMockBridge().pairCreate("My Phone")).rejects.toThrow(/^bad_params/);
  });
});

describe("the Devices panel", () => {
  it("first shows the create action and waits for the peers", () => {
    const bridge = { pairCreate: () => new Promise<never>(() => {}), pairList: () => new Promise<never>(() => {}), pairRevoke: () => new Promise<never>(() => {}) };
    const html = renderToStaticMarkup(<Devices bridge={bridge} copy={() => {}} />);
    expect(html).toContain("Create pairing QR");
    expect(html).toContain('aria-label="Device name"');
    expect(html).toContain("Loading the paired devices");
    expect(html).not.toContain("Pairing QR code");
  });
});
