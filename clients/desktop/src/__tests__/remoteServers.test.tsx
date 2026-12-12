// Remote servers: the pairing link that a person pastes, the map of the
// active and paired servers from the snapshot, the switch of the mock bridge,
// and the first markup of the servers panel.

import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { createClientMemory, mapSnapshot, type RawAppSnapshot } from "../lib/bridge";
import { createMockBridge } from "../lib/mock";
import { parsePairLink, pairUrl } from "../lib/pairing";
import { PAIR_HINT, RemoteServers } from "../shell/RemoteServers";
import { state } from "./fixtures";

const PIN = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";

/** A link of the shape that `Link::parse` reads. */
function link(fields: Record<string, unknown> = {}): string {
  const json = JSON.stringify({ a: "100.64.0.2:4443", t: "tok", p: PIN, k: "client", n: "macbook", ...fields });
  return "helyx-pair:1:" + btoa(json).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

describe("a pasted pairing link", () => {
  it("is read raw or from a helyx://pair URL", () => {
    expect(parsePairLink(`  ${link()}\n`)).toEqual({ ok: true, link: link(), name: "macbook", address: "100.64.0.2:4443" });
    expect(parsePairLink(pairUrl(link()))).toEqual(parsePairLink(link()));
    expect(parsePairLink(`helyx://pair?v=1&link=${encodeURIComponent(link())}`)).toMatchObject({ ok: true, name: "macbook" });
  });

  it("gives the fault of a link that does not work", () => {
    const fault = (text: string) => {
      const parsed = parsePairLink(text);
      return parsed.ok ? null : parsed.error;
    };
    expect(fault("helyx://pair?x=1")).toBe("the URL has no link");
    expect(fault("helyx://pair?link=%E0%A4%A")).toBe("the link is not valid");
    expect(fault("helyx-pair:2:abc")).toBe("the link does not start with helyx-pair:1:");
    expect(fault("helyx-pair:1:@@")).toBe("the link body is not base64url");
    expect(fault("helyx-pair:1:bm90IGpzb24")).toBe("the link body is not JSON");
    expect(fault(link({ k: "hands" }))).toBe("the link is not for a client");
    expect(fault(link({ n: "Mac Book" }))).toMatch(/link name/);
    expect(fault(link({ p: "short" }))).toMatch(/link pin/);
    expect(fault(link({ a: "100.64.0.2" }))).toMatch(/link port/);
    expect(fault(link({ t: 7 }))).toMatch(/missing a field/);
  });
});

describe("the snapshot", () => {
  const raw = (partial: Partial<RawAppSnapshot> = {}): RawAppSnapshot => ({
    revision: 1,
    dataDir: "/tmp/helyx",
    initialCwd: null,
    connection: "connection refused",
    hasRecords: false,
    followed: null,
    providers: [],
    records: [],
    live: [],
    saved: [],
    worktrees: [],
    outcomes: [],
    replies: [],
    session: null,
    ...partial,
  });

  it("defaults to the local server when the bridge names none", () => {
    const mapped = mapSnapshot(raw(), createClientMemory());
    expect(mapped.active_server).toEqual({ kind: "local" });
    expect(mapped.paired_servers).toEqual([]);
    expect(mapped.server).toMatchObject({ kind: "error", log_path: "/tmp/helyx/server.log" });
  });

  it("carries the paired servers, and no local log for a remote one", () => {
    const vps = { name: "vps", address: "100.64.0.2:4443" };
    const mapped = mapSnapshot(raw({ activeServer: { kind: "paired", ...vps }, pairedServers: [vps] }), createClientMemory());
    expect(mapped.active_server).toEqual({ kind: "paired", ...vps });
    expect(mapped.paired_servers).toEqual([vps]);
    expect(mapped.server).toMatchObject({ kind: "error", log_path: null });
  });
});

describe("the mock bridge", () => {
  it("pairs, switches between local and paired, and removes a paired server", async () => {
    const bridge = createMockBridge();
    const seen: string[] = [];
    await bridge.onState((s) => seen.push(s.active_server.kind === "local" ? "local" : s.active_server.name));

    await expect(bridge.connectPair("helyx-pair:2:x")).rejects.toThrow("helyx-pair:1:");
    expect(await bridge.connectPair(pairUrl(link()))).toEqual({ name: "macbook", address: "100.64.0.2:4443" });
    await bridge.connectPair(link({ n: "vps", a: "vps.tail.net:4443" }));
    await expect(bridge.connectPair(link({ a: "10.0.0.9:4443" }))).rejects.toThrow(/paired with 100.64.0.2:4443/);
    let snap = await bridge.getSnapshot();
    expect(snap.active_server).toEqual({ kind: "paired", name: "vps", address: "vps.tail.net:4443" });
    expect(snap.paired_servers.map((s) => s.name)).toEqual(["macbook", "vps"]);

    await bridge.selectServer({ kind: "local" });
    expect((await bridge.getSnapshot()).active_server).toEqual({ kind: "local" });
    await bridge.selectServer({ kind: "paired", name: "macbook" });
    expect((await bridge.getSnapshot()).active_server).toMatchObject({ kind: "paired", name: "macbook" });
    await expect(bridge.selectServer({ kind: "paired", name: "gone" })).rejects.toThrow("no paired server is named gone");

    await bridge.removePairedServer("vps");
    expect((await bridge.getSnapshot()).active_server).toMatchObject({ name: "macbook" });
    await bridge.removePairedServer("macbook");
    snap = await bridge.getSnapshot();
    expect(snap.active_server).toEqual({ kind: "local" });
    expect(snap.paired_servers).toEqual([]);
    await expect(bridge.removePairedServer("macbook")).rejects.toThrow();
    const changes = seen.filter((name, i) => name !== seen[i - 1]);
    expect(changes).toEqual(["local", "macbook", "vps", "local", "macbook", "local"]);
  });
});

describe("the servers panel", () => {
  const noop = async () => {};
  const bridge = { connectPair: async () => ({ name: "", address: "" }), selectServer: noop, removePairedServer: noop };

  it("shows the local server as active and offers a masked pairing field", () => {
    const html = renderToStaticMarkup(<RemoteServers state={state()} bridge={bridge} />);
    expect(html).toContain("Local server");
    expect(html).toContain("This computer.");
    expect(html).toContain("Connected");
    expect(html).toContain('type="password"');
    expect(html).toContain("Pair and connect");
    expect(html).toContain("helyx pair --client macbook");
    expect(PAIR_HINT).toMatch(/paste the link here\.$/);
  });

  it("lists each paired server with Connect and Remove, and marks the active one", () => {
    const servers = [
      { name: "box", address: "box.tail.net:4443" },
      { name: "vps", address: "100.64.0.2:4443" },
    ];
    const html = renderToStaticMarkup(
      <RemoteServers state={state({ active_server: { kind: "paired", ...servers[1] }, paired_servers: servers })} bridge={bridge} />,
    );
    expect(html).toContain("box.tail.net:4443");
    expect(html).toContain("100.64.0.2:4443");
    expect(html.match(/>Connect</g)).toHaveLength(2);
    expect(html.match(/>Remove</g)).toHaveLength(2);
    expect(html.match(/data-active="true"/g)).toHaveLength(1);
  });

  it("shows a pairing whose state is not saved yet", () => {
    const html = renderToStaticMarkup(
      <RemoteServers state={state({ server: { kind: "starting" }, active_server: { kind: "paired", name: "macbook", address: "100.64.0.2:4443" } })} bridge={bridge} />,
    );
    expect(html).toContain("macbook");
    expect(html).toContain("Pairing");
    expect(html).toContain("Connecting");
  });
});
